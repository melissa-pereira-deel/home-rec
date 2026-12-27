import Foundation
import Darwin

/// Identity of the file the encoder created. A path alone can
/// point to a different recording by the time someone starts a drag.
nonisolated struct RecordingDrag: Codable, Equatable, Sendable {
    let url: URL
    private let device: dev_t
    private let inode: ino_t
    private let birthSeconds: time_t
    private let birthNanoseconds: Int

    init?(url: URL) {
        guard url.isFileURL else { return nil }
        var info = stat()
        // lstat rejects a symlink even if its destination is the original file.
        let found = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }
        guard found else { return nil }
        self.init(url: url, info: info)
    }

    /// Bind a WAV take to the open file even if its path has already changed.
    init?(url: URL, descriptor: Int32) {
        var info = stat()
        guard url.isFileURL, fstat(descriptor, &info) == 0 else { return nil }
        self.init(url: url, info: info)
    }

    private init?(url: URL, info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.url = url
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }

    var isAtOriginalPath: Bool { RecordingDrag(url: url) == self }

    /// Whether `identity`, read by someone else, is this file. No disk access.
    func isSameFile(as identity: FileIdentity) -> Bool {
        if let number = identity.fileNumber, number != UInt64(inode) { return false }
        // To the second: the two types keep the rest at different precision.
        if let created = identity.creationDate,
           time_t(created.timeIntervalSince1970.rounded(.down)) != birthSeconds { return false }
        return true
    }

    /// Only clean up our own unfinished file. Never recursively remove a directory.
    func discardUnfinishedFile() {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path, isAtOriginalPath else { return }
            _ = unlink(path)
        }
    }

    /// Never called from SwiftUI body or hover handling.
    func canStartDrag() -> Bool {
        isAtOriginalPath && FileManager.default.isReadableFile(atPath: url.path)
    }
}

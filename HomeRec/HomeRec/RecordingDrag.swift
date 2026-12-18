import Foundation
import Darwin

/// Session-only identity of the file the encoder created. A path alone can
/// point to a different recording by the time someone starts a drag.
nonisolated struct RecordingDrag: Equatable, Sendable {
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
        guard found, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.url = url
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }

    /// Never called from SwiftUI body or hover handling.
    func canStartDrag() -> Bool {
        RecordingDrag(url: url) == self && FileManager.default.isReadableFile(atPath: url.path)
    }
}

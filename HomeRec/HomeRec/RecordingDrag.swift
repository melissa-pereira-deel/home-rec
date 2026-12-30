import Foundation
import Darwin
import os

/// Identity of the file the encoder created. A path alone can
/// point to a different recording by the time someone starts a drag.
///
/// The identity is the file number and creation time, read when the encoder
/// creates the file. exFAT and FAT32 have no lasting file numbers: theirs is
/// the file's position on the disk, so an empty file has a stand-in that
/// changes when the first bytes arrive. Takes on those volumes are identified
/// by keeping the file itself open until it closes; see `OpenTake`.
nonisolated struct RecordingDrag: Codable, Equatable, Sendable {
    let url: URL
    private let device: dev_t
    private let inode: ino_t
    private let birthSeconds: time_t
    private let birthNanoseconds: Int
    private let fatStamp: FATFileStamp?
    /// Present only while file numbers on this volume cannot be relied on.
    private var openTake: OpenTake?

    private enum CodingKeys: String, CodingKey {
        case url, device, inode, birthSeconds, birthNanoseconds, fatStamp
    }

    init?(url: URL) {
        guard url.isFileURL else { return nil }
        var info = stat()
        // lstat rejects a symlink even if its destination is the original file.
        let found = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }
        guard found, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.init(url: url, info: info, volumeID: FATFileStamp.volumeID(at: url.path))
    }

    /// The file an encoder has just created at `url`.
    ///
    /// - Parameters:
    ///   - descriptor: the encoder's own open file, if it has one. It binds the
    ///     take even if its path has already changed.
    ///   - keepsFileNumbers: whether a file on this volume has one number for
    ///     life. Asks the volume unless a test says otherwise.
    ///   - lock: `flock`, unless a test stands in for a volume without it.
    init?(
        createdAt url: URL, descriptor: Int32? = nil, keepsFileNumbers: Bool? = nil,
        lock: @escaping FileLock = { flock($0, $1) }
    ) {
        guard url.isFileURL else { return nil }
        if let descriptor {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return nil }
            self.init(url: url, info: info, volumeID: FATFileStamp.volumeID(at: url.path))
        } else {
            self.init(url: url)
        }
        if !(keepsFileNumbers ?? Self.volumeKeepsFileNumbers(at: url)) {
            openTake = OpenTake(at: url, matching: descriptor, lock: lock)
        }
    }

    init?(url: URL, info: stat, volumeID: String? = nil) {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.url = url
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
        fatStamp = volumeID.map {
            FATFileStamp(volumeID: $0, bytes: info.st_size,
                         modifiedAfterCreation: info.st_mtimespec.tv_sec &- info.st_birthtimespec.tv_sec)
        }
    }

    /// This identity as it stands now, or `nil` if the open file is gone.
    ///
    /// Values only. Give this, not the original, to anything that outlives the
    /// take: it never keeps the file open, and it can always be saved.
    var current: RecordingDrag? {
        guard let openTake else { return self }
        // Use the volume we opened, even if another is now at this path.
        return openTake.info.flatMap { RecordingDrag(url: url, info: $0, volumeID: fatStamp?.volumeID) }
    }

    /// The device number is left out: macOS assigns it when a drive is
    /// attached, so the same file can have another after it is reconnected.
    static func == (lhs: Self, rhs: Self) -> Bool {
        let (left, right) = (lhs.current, rhs.current)
        return lhs.url == rhs.url && left?.inode == right?.inode
            && left?.birthSeconds == right?.birthSeconds && left?.birthNanoseconds == right?.birthNanoseconds
    }

    func encode(to encoder: any Encoder) throws {
        guard let current else { throw CocoaError(.fileNoSuchFile) }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(current.device, forKey: .device)
        try container.encode(current.inode, forKey: .inode)
        try container.encode(current.birthSeconds, forKey: .birthSeconds)
        try container.encode(current.birthNanoseconds, forKey: .birthNanoseconds)
        try container.encodeIfPresent(current.fatStamp, forKey: .fatStamp)
    }

    /// Whether this, just read, is the file remembered as `saved`. Looser than
    /// `==`: a FAT32 drive's creation times move with the time zone, which must
    /// not make its takes look replaced.
    ///
    /// For showing a take, never for deleting one. The saved identity can stay
    /// as it is: every zone is within reach of it, not only of the last one.
    ///
    /// A legacy record without volume evidence needs the original timestamp.
    func isSavedFile(_ saved: RecordingDrag) -> Bool {
        guard url == saved.url, let now = current, let then = saved.current,
              now.inode == then.inode, now.birthNanoseconds == then.birthNanoseconds else { return false }
        guard let stamp = then.fatStamp else { return now.birthSeconds == then.birthSeconds }
        guard now.fatStamp == stamp else { return false }
        return now.birthSeconds == then.birthSeconds ||
            SavedFileCheck.isZoneChange(now.birthSeconds &- then.birthSeconds)
    }

    var isAtOriginalPath: Bool { RecordingDrag(url: url)?.isSavedFile(self) ?? false }

    /// Whether `identity`, read by someone else, is this file.
    func isSameFile(as identity: FileIdentity) -> Bool {
        guard let current else { return false }
        if let number = identity.fileNumber, number != UInt64(current.inode) { return false }
        guard let created = identity.creationDate else { return true }
        let timestamp = created.timeIntervalSince1970
        guard let second = time_t(exactly: timestamp.rounded(.down)),
              (0..<1_000_000_000).contains(current.birthNanoseconds) else { return false }
        if second == current.birthSeconds { return true }
        // The last nanoseconds can round into the next second, on being counted
        // from 2001 as `FileManager` does, or from 1970 as above. Accept only
        // that exact conversion, with the matching file number above.
        guard identity.fileNumber != nil, second > current.birthSeconds,
              second - 1 == current.birthSeconds else { return false }
        let own = Date(timeIntervalSinceReferenceDate: Double(current.birthSeconds) - Date.timeIntervalBetween1970AndReferenceDate
            + Double(current.birthNanoseconds) / 1_000_000_000)
        return timestamp == own.timeIntervalSince1970
    }

    /// Call once the encoder has closed the file, away from the main actor.
    func fileDidClose() { openTake?.settle() }

    /// Only clean up our own unfinished file. Never recursively remove a directory.
    func discardUnfinishedFile() {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path, isCertainlyOurs(at: path) else { return }
            _ = unlink(path)
        }
    }

    /// Deleting asks more than showing does: the same volume as well, and on a
    /// volume without lasting file numbers, proof that it is the same file.
    private func isCertainlyOurs(at path: UnsafePointer<CChar>) -> Bool {
        if let proof = openTake?.isOpenFile(at: path) { return proof }
        guard let mine = current, let found = RecordingDrag(url: url) else { return false }
        return found == mine && found.device == mine.device
    }

    /// Never called from SwiftUI body or hover handling.
    ///
    /// An empty file is refused: an M4A stopped before any audio arrived closes
    /// as one. There is nothing to copy, and offering it would keep the file
    /// open, and the drive in use, for as long as the offer stood.
    func canStartDrag() -> Bool {
        guard isAtOriginalPath, FileManager.default.isReadableFile(atPath: url.path) else { return false }
        var info = stat()
        return url.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &info) == 0 && info.st_size > 0 } ?? false
        }
    }

    /// The kernel answers from what it learned when the volume was mounted, so
    /// this does not wait for the disk. No answer counts as no.
    private static func volumeKeepsFileNumbers(at url: URL) -> Bool {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var reply = (length: UInt32(0), capabilities: vol_capabilities_attr_t())
        let answered = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return getattrlist(path, &request, &reply, MemoryLayout.size(ofValue: reply), 0) == 0
        }
        let flag = UInt32(VOL_CAP_FMT_PERSISTENTOBJECTIDS)
        return answered && reply.capabilities.valid.0 & reply.capabilities.capabilities.0 & flag != 0
    }
}

/// `flock`: 0 when it is granted, otherwise -1 with the reason in `errno`.
typealias FileLock = @Sendable (_ descriptor: Int32, _ operation: Int32) -> Int32

/// A take on a volume whose file numbers change, held open for reading while
/// the encoder writes it. An open file stays the same file whatever happens to
/// its number, its name or its path.
///
/// Released as soon as the take closes: an open file would stop the user from
/// ejecting the drive. By then the file has its final number, which it keeps.
private nonisolated final class OpenTake: Sendable {
    private enum State {
        case open(Int32)
        case closed(stat)
        /// Never identified, or lost with its drive. Matches nothing.
        case unknown
    }

    private let state: OSAllocatedUnfairLock<State>
    private let lock: FileLock

    /// - Parameter descriptor: the encoder's own open file, which the file
    ///   found at `url` must then be.
    init(at url: URL, matching descriptor: Int32?, lock: @escaping FileLock) {
        self.lock = lock
        let opened = url.withUnsafeFileSystemRepresentation { path in
            path.map(Self.open) ?? -1
        }
        if opened >= 0, let descriptor, !Self.isSameFile(opened, descriptor, lock),
           !(Self.haveSameNumbers(opened, descriptor) && !Self.locksWork(on: opened, at: url, lock)) {
            close(opened)
            state = OSAllocatedUnfairLock(initialState: .unknown)
        } else {
            state = OSAllocatedUnfairLock(initialState: opened >= 0 ? .open(opened) : .unknown)
        }
    }

    deinit {
        if case .open(let descriptor) = state.withLock({ $0 }) { close(descriptor) }
    }

    var info: stat? {
        state.withLock { state in
            switch state {
            case .open(let descriptor): Self.info(of: descriptor)
            case .closed(let info): info
            case .unknown: nil
            }
        }
    }

    func settle() {
        let finished: Int32? = state.withLock { state in
            guard case .open(let descriptor) = state else { return nil }
            let info = Self.info(of: descriptor)
            // Still empty, so still without a number of its own. This is a
            // start that failed: stay open to recognise the file to clean up.
            if info?.st_size == 0 { return nil }
            state = info.map(State.closed) ?? .unknown
            return descriptor
        }
        if let finished { close(finished) }
    }

    /// Whether the file at `path` is this very file, or `nil` once it has
    /// closed and only its number can tell.
    func isOpenFile(at path: UnsafePointer<CChar>) -> Bool? {
        let found = Self.open(path)
        defer { if found >= 0 { close(found) } }
        return state.withLock { state in
            switch state {
            case .open(let mine): found >= 0 && Self.isSameFile(mine, found, lock)
            case .closed: nil
            case .unknown: false
            }
        }
    }

    private static func open(_ path: UnsafePointer<CChar>) -> Int32 {
        Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }

    private static func info(of descriptor: Int32) -> stat? {
        var info = stat()
        return fstat(descriptor, &info) == 0 ? info : nil
    }

    /// Whether two descriptors, opened separately, are one file. Empty files
    /// can share a number and, on FAT32, a two-second creation time, so ask the
    /// system as well: a lock held through one refuses the other if they are the
    /// same file. Nobody else is affected, as the lock is advisory.
    ///
    /// A refusal alone proves nothing, because somebody else may hold a lock on
    /// a different file. So the refusal must also end when ours does.
    private static func isSameFile(_ first: Int32, _ second: Int32, _ lock: FileLock) -> Bool {
        guard haveSameNumbers(first, second), lock(first, LOCK_EX | LOCK_NB) == 0 else { return false }
        let refused = lock(second, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
        if !refused { _ = lock(second, LOCK_UN) }
        _ = lock(first, LOCK_UN)
        guard refused, lock(second, LOCK_EX | LOCK_NB) == 0 else { return false }
        _ = lock(second, LOCK_UN)
        return true
    }

    /// Necessary at any one moment, on every volume, and not sufficient.
    private static func haveSameNumbers(_ first: Int32, _ second: Int32) -> Bool {
        guard let a = info(of: first), let b = info(of: second) else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
            && a.st_birthtimespec.tv_sec == b.st_birthtimespec.tv_sec
            && a.st_birthtimespec.tv_nsec == b.st_birthtimespec.tv_nsec
    }

    /// False where a lock can prove nothing, so `isSameFile` can never say yes:
    /// a volume that grants every lock or none (network ones do either), or a
    /// file somebody else has locked. The numbers then decide which file to
    /// follow, but never which one to delete: that keeps asking for the lock.
    private static func locksWork(on descriptor: Int32, at url: URL, _ lock: FileLock) -> Bool {
        let other = url.withUnsafeFileSystemRepresentation { path in path.map(open) ?? -1 }
        guard other >= 0 else { return true }
        defer { close(other) }
        guard lock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return false }
        defer { _ = lock(descriptor, LOCK_UN) }
        guard lock(other, LOCK_EX | LOCK_NB) == 0 else { return true }
        _ = lock(other, LOCK_UN)
        return false
    }
}

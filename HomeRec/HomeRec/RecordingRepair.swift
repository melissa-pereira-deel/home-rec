//
//  RecordingRepair.swift
//  HomeRec
//
//  The slow part of recovering an interrupted recording, away from the main
//  actor. An hour of FLAC takes seconds to copy and count, and the window must
//  stay usable meanwhile.
//
//  The recording itself is only read here. All writing goes to one temporary
//  copy beside it, and `RepairJob.install`, on the main actor, is the only step
//  that changes the recording: it swaps the finished copy in, in one move.
//

import Darwin
import Foundation
import os

/// One file as it is now: the same file, and not written to since.
///
/// `FileIdentity` tells a file from another one at its path. That was enough
/// while a repair held the main actor from start to end. Now the file can also
/// be written to, or be finished, between the copy and the replacement.
nonisolated struct FileVersion: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let birthSeconds: time_t
    private let birthNanoseconds: Int
    private let modifiedSeconds: time_t
    private let modifiedNanoseconds: Int
    let byteCount: Int

    /// `nil` when there is no regular file at `path`. A symlink is not one.
    init?(atPath path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        self.init(info)
    }

    init?(descriptor: Int32) {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        self.init(info)
    }

    private init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        byteCount = Int(info.st_size)
    }
}

/// One recording being repaired, from the press of Recover to the replacement.
nonisolated final class RepairJob: Sendable {
    /// What has just happened, for tests that need to act at that moment.
    enum Step: Equatable, Sendable {
        case began
        /// The copy fits, and is created next unless the repair is given up.
        case hasRoom
        /// The copy is being created. Giving up waits until it is there.
        case creating
        /// Bytes in the temporary copy so far.
        case copied(Int)
        /// Frames decoded so far.
        case counted(UInt64)
        /// The copy is complete, and only the replacement is left.
        case ready
    }

    /// What `install` has to do.
    enum Outcome: Sendable {
        /// The temporary copy takes the recording's place.
        case replaceWithCopy
        /// The recording plays as it is.
        case keepAsItIs
    }

    /// How much of a recording is in memory at a time.
    static let pieceBytes = 1 << 20

    let url: URL
    /// In the recording's own folder, because only a move within one volume is
    /// a single step. Hidden, so neither Finder nor the scanner shows it.
    let temporaryURL: URL
    /// The file whose repair was asked for. Any other state of it is refused.
    private let source: FileVersion
    private let didReach: @Sendable (Step) -> Void
    private let removeFile: @Sendable (URL) -> Void
    private let freeSpace: @Sendable (URL) -> Int64?
    private let freeSpaceInterval: Duration
    private let onShortage: @Sendable (RepairJob) -> Void

    private struct State {
        var isCancelled = false
        var hasToMakeRoom = false
        /// Used only by the repair itself.
        var lastLookAtFreeSpace: ContinuousClock.Instant?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Held while the copy is created and while it is removed, so that none can
    /// appear after the removal. Not `state`, because `cancel` must return at
    /// once, and a drive that doesn't answer may keep this one.
    private let copyLock = OSAllocatedUnfairLock()

    init(
        url: URL, source: FileVersion,
        didReach: @escaping @Sendable (Step) -> Void = { _ in },
        removeFile: @escaping @Sendable (URL) -> Void = RepairJob.unlink,
        freeSpace: @escaping @Sendable (URL) -> Int64? = DiskSpace.availableBytes,
        freeSpaceInterval: Duration = .seconds(1),
        onShortage: @escaping @Sendable (RepairJob) -> Void = { _ in }
    ) {
        self.url = url
        self.onShortage = onShortage
        self.freeSpace = freeSpace
        self.freeSpaceInterval = freeSpaceInterval
        self.source = source
        self.didReach = didReach
        self.removeFile = removeFile
        temporaryURL = url.deletingLastPathComponent()
            .appendingPathComponent(".homerec-repair-\(UUID().uuidString)", isDirectory: false)
    }

    // MARK: - Giving up

    var isCancelled: Bool { state.withLock { $0.isCancelled } }

    /// Returns at once. The work stops at its next step and removes its copy.
    func cancel() { state.withLock { $0.isCancelled = true } }

    /// The same, because a recording needs the room. The person is told.
    func makeRoom() { state.withLock { $0.hasToMakeRoom = true } }

    /// Reports a step, and stops here if the repair was given up.
    func reach(_ step: Step) throws {
        switch step {
        case .copied, .counted: lookAtFreeSpace()
        default: break
        }
        didReach(step)
        try stopIfGivenUp()
    }

    private func stopIfGivenUp() throws {
        let state = state.withLock { $0 }
        if state.isCancelled { throw CancellationError() }
        if state.hasToMakeRoom { throw AudioFileRecoveryError.repairFailed }
    }

    /// Safe at any moment, also while the copy is being written: an open file
    /// can lose its name. Does nothing when there is no copy.
    func removeCopy() { copyLock.withLock { removeFile(temporaryURL) } }

    @Sendable static func unlink(_ url: URL) {
        url.withUnsafeFileSystemRepresentation { path in
            if let path { _ = Darwin.unlink(path) }
        }
    }

    // MARK: - Leaving room

    /// Whether a recording could still start with `bytes` more taken. Unknown
    /// free space counts as enough, as it does for a recording.
    private func leavesRoom(taking bytes: Int) -> Bool {
        guard let free = freeSpace(url) else { return true }
        return DiskSpace.hasEnoughSpace(availableBytes: free - Int64(bytes))
    }

    /// Says so when a recording could no longer start here. Whether one is
    /// running, and needs the room, is known only on the main actor; the copying
    /// goes on until the answer is there.
    private func lookAtFreeSpace() {
        let now = ContinuousClock.now
        let isDue = state.withLock { state in
            if let last = state.lastLookAtFreeSpace, now - last < freeSpaceInterval { return false }
            state.lastLookAtFreeSpace = now
            return true
        }
        if isDue, !leavesRoom(taking: 0) { onShortage(self) }
    }

    // MARK: - The slow part

    /// Makes the repaired copy. Never on the main actor: this reads the whole
    /// recording, from a drive that may be slow. Leaves no copy if it throws.
    func prepare(with recovery: any AudioFileRecovering.Type) throws -> Outcome {
        do {
            try reach(.began)
            let outcome = try recovery.prepareRepair(self)
            try reach(.ready)
            return outcome
        } catch {
            removeCopy()
            if isCancelled { throw CancellationError() }
            // Whatever failed, a recording that is no longer there is the reason.
            if FileVersion(atPath: url.standardizedFileURL.path) == nil { throw AudioFileRecoveryError.unreadable }
            throw error
        }
    }

    /// Copies the recording piece by piece, with its first `headerBytes` changed
    /// by `patch`. Returns the copy, open for writing.
    func copy(headerBytes: Int, _ patch: (inout Data) -> Void) throws -> FileHandle {
        guard let input = try? FileHandle(forReadingFrom: url) else { throw AudioFileRecoveryError.unreadable }
        defer { try? input.close() }
        guard FileVersion(descriptor: input.fileDescriptor) == source else {
            throw AudioFileRecoveryError.recordingChanged
        }
        var header = try Self.read(headerBytes, from: input)
        guard header.count == headerBytes else { throw AudioFileRecoveryError.unreadable }
        patch(&header)

        let output = try createCopy()
        do {
            try Self.append(header, to: output)
            var copied = header.count
            while copied < source.byteCount {
                // Each piece is released before the next one is read.
                copied += try autoreleasepool {
                    let piece = try Self.read(min(Self.pieceBytes, source.byteCount - copied), from: input)
                    // Shorter than it was a moment ago.
                    guard !piece.isEmpty else { throw AudioFileRecoveryError.recordingChanged }
                    try Self.append(piece, to: output)
                    return piece.count
                }
                try reach(.copied(copied))
            }
            return output
        } catch {
            try? output.close()
            throw error
        }
    }

    /// Finishes the copy, so that the replacement has nothing left to write.
    func finish(_ copy: FileHandle) throws {
        do { try copy.synchronize() } catch { throw AudioFileRecoveryError.repairFailed }
    }

    /// Creates the copy and takes all its space at once.
    ///
    /// Without that, a recording started during the copy would see the space
    /// the copy had not reached yet, begin, and then run out of it. It also
    /// means that a drive with too little room is found out before the copying.
    ///
    /// Recording comes first: a copy that would leave less than a recording
    /// needs to start is refused, because the person may want to record now.
    private func createCopy() throws -> FileHandle {
        guard leavesRoom(taking: source.byteCount) else { throw AudioFileRecoveryError.repairFailed }
        state.withLock { $0.lastLookAtFreeSpace = .now }
        didReach(.hasRoom)
        let descriptor = try copyLock.withLock {
            // Here and not before the lock: giving up may just have removed
            // the copy that wasn't there yet.
            try stopIfGivenUp()
            didReach(.creating)
            return temporaryURL.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
            }
        }
        guard descriptor >= 0 else { throw AudioFileRecoveryError.repairFailed }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        var space = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                             fst_offset: 0, fst_length: off_t(source.byteCount), fst_bytesalloc: 0)
        // Some volumes can't do this. There, the writes find out.
        if fcntl(descriptor, F_PREALLOCATE, &space) != 0, errno == ENOSPC {
            try? handle.close()
            throw AudioFileRecoveryError.repairFailed
        }
        return handle
    }

    private static func read(_ count: Int, from handle: FileHandle) throws -> Data {
        do { return try handle.read(upToCount: count) ?? Data() } catch { throw AudioFileRecoveryError.unreadable }
    }

    static func append(_ data: Data, to handle: FileHandle) throws {
        do { try handle.write(contentsOf: data) } catch { throw AudioFileRecoveryError.repairFailed }
    }

    // MARK: - The replacement

    /// Puts the copy in the recording's place, if that is still the very file
    /// that was copied. In the app this runs on the main actor, straight after
    /// checking that no recording is using the file, so none can begin between.
    /// Returns the identity to remember, if the file there now is the repaired one.
    func install(_ outcome: Outcome, expectedIdentity: FileIdentity) throws -> FileIdentity? {
        defer { removeCopy() }
        let path = url.standardizedFileURL.path
        switch outcome {
        case .keepAsItIs:
            guard FileVersion(atPath: path) == source, let identity = FileIdentity(atPath: path),
                  identity == expectedIdentity else { throw AudioFileRecoveryError.recordingChanged }
            return identity
        case .replaceWithCopy:
            return try RecoveryIO.replace(url, with: temporaryURL, source: source, expectedIdentity: expectedIdentity)
        }
    }
}

/// Where repairs do their slow part, one after another.
///
/// A queue of its own, because a drive that doesn't answer blocks the thread
/// that asked it. One at a time, because each needs room for a whole copy.
/// `.utility`, so a recording in progress has the disk and the processor first.
nonisolated final class RepairQueue: Sendable {
    private let queue = DispatchQueue(label: "com.mdebritto.homerec.repair", qos: .utility)
    private let didReach: @Sendable (RepairJob.Step) -> Void
    private let removeFile: @Sendable (URL) -> Void
    private let freeSpace: @Sendable (URL) -> Int64?
    private let freeSpaceInterval: Duration

    /// - Parameters:
    ///   - didReach: called on the queue at every step. Tests act or wait there.
    ///   - removeFile: `unlink`, unless a test stands in for a drive that hangs.
    ///   - freeSpace: how much a recording would find free, `nil` if unknown.
    ///   - freeSpaceInterval: the least time between two looks at it. On a slow
    ///     drive, or one that is busy, asking at every piece would cost time.
    init(
        didReach: @escaping @Sendable (RepairJob.Step) -> Void = { _ in },
        removeFile: @escaping @Sendable (URL) -> Void = RepairJob.unlink,
        freeSpace: @escaping @Sendable (URL) -> Int64? = DiskSpace.availableBytes,
        freeSpaceInterval: Duration = .seconds(1)
    ) {
        self.didReach = didReach
        self.removeFile = removeFile
        self.freeSpace = freeSpace
        self.freeSpaceInterval = freeSpaceInterval
    }

    /// - Parameter onShortage: called on the queue when a recording could no
    ///   longer start on this drive. `RepairJob.makeRoom` ends the repair.
    func job(
        for url: URL, source: FileVersion, onShortage: @escaping @Sendable (RepairJob) -> Void
    ) -> RepairJob {
        RepairJob(
            url: url, source: source, didReach: didReach, removeFile: removeFile,
            freeSpace: freeSpace, freeSpaceInterval: freeSpaceInterval, onShortage: onShortage
        )
    }

    func prepare(_ job: RepairJob, _ format: AudioFormat) async throws -> RepairJob.Outcome {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    guard let recovery = format.recovery else { throw AudioFileRecoveryError.notRepairable }
                    return try job.prepare(with: recovery)
                })
            }
        }
    }
}

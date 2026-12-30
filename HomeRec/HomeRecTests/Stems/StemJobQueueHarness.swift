//
//  StemJobQueueHarness.swift
//  HomeRecTests
//
//  A per-test sandbox for the stems job queue: a temporary save folder and
//  app data folder, take files that are real regular files (so `FileIdentity`
//  behaves as it does on a user's disk), every external fact the queue reads
//  as a plain variable, and a file-system probe that counts, can hold
//  (a hung volume), and notices any call made on the main thread.
//
//  Nothing here touches `UserDefaults.standard`, the real save folder or the
//  real Application Support.
//

import Testing
import Foundation
import OSLog
import AVFoundation
@testable import HomeRec

/// The queue's file-system seam, live underneath. Its calls arrive on GCD
/// threads, so its state is behind a lock. `hold()` makes identity reads
/// (and the sweep of listed folders) wait, as a hung network volume would, until `release()`; `holdHeaders()`
/// does the same to header reads alone, as a file iCloud has evicted would,
/// whose `stat` answers at once and whose contents don't, and `holdSweeps()` to
/// the listing of folders, as an unanswered request for access does. A call on the
/// main thread never waits; it is counted, so a test can fail on it instead
/// of hanging the test host.
nonisolated final class FileSystemProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private var held = false
    private var headersHeld = false
    private var sweepsHeld = false
    private var identityReads = 0
    private var headerReads = 0
    private var unfinalized: Set<String> = []
    private var mainThreadCalls = 0
    private var time: TimeInterval = 0
    private var unpluggedDrives: Set<String> = []
    private var isExternal = false
    private var sweepCalls: [(directories: [URL], excluding: Set<URL>)] = []
    private var listedSweepCalls: [[URL]] = []
    /// Run the real sweeper after recording the call.
    let usesLiveSweep: Bool
    /// Read the take's real header. Off by default: most tests' takes are
    /// files with a word in them.
    let usesLiveHeaders: Bool
    /// The timeout of a read that is being held. Every other read gets
    /// `unhurried`: with one short limit for all, a loaded machine decides
    /// which reads "the volume didn't answer".
    let identityTimeout: TimeInterval
    static let unhurried: TimeInterval = 60
    /// Whether a read held outside this probe (the mix's, the free space's) is
    /// the one that should expire.
    private let isHeldElsewhere: @Sendable () -> Bool

    init(usesLiveSweep: Bool = false, usesLiveHeaders: Bool = false,
         identityTimeout: TimeInterval = StemsPolicy.identityTimeout,
         isHeldElsewhere: @escaping @Sendable () -> Bool = { false }) {
        self.isHeldElsewhere = isHeldElsewhere
        self.usesLiveSweep = usesLiveSweep
        self.usesLiveHeaders = usesLiveHeaders
        self.identityTimeout = identityTimeout
    }

    func hold() { condition.withLock { held = true } }
    func holdHeaders() { condition.withLock { headersHeld = true } }
    func holdSweeps() { condition.withLock { sweepsHeld = true } }

    func release() {
        condition.withLock {
            held = false
            headersHeld = false
            sweepsHeld = false
            condition.broadcast()
        }
    }

    /// Moves on the clock the volume's answers are timed by, so a held read
    /// can have taken any time without a test waiting for it.
    func advance(by seconds: TimeInterval) { condition.withLock { time += seconds } }

    /// Takes a folder's drive away, or brings it back. Its files stay on disk,
    /// unseen.
    func setUnplugged(_ isUnplugged: Bool, drive: URL) {
        condition.withLock {
            if isUnplugged { unpluggedDrives.insert(drive.path) } else { unpluggedDrives.remove(drive.path) }
        }
    }

    func isUnplugged(_ path: String) -> Bool {
        condition.withLock { unpluggedDrives.contains { path.hasPrefix($0 + "/") } }
    }

    /// Everything is on a drive that could be unplugged.
    func setExternal() { condition.withLock { isExternal = true } }

    var identityReadCount: Int { condition.withLock { identityReads } }
    var headerReadCount: Int { condition.withLock { headerReads } }
    /// Takes whose header says they were never finalized.
    var unfinalizedPaths: Set<String> {
        get { condition.withLock { unfinalized } }
        set { condition.withLock { unfinalized = newValue } }
    }
    var listedSweeps: [[URL]] { condition.withLock { listedSweepCalls } }
    var mainThreadCallCount: Int { condition.withLock { mainThreadCalls } }
    var sweeps: [(directories: [URL], excluding: Set<URL>)] { condition.withLock { sweepCalls } }

    private func noteCall() -> Bool {
        let onMain = Thread.isMainThread
        if onMain { mainThreadCalls += 1 }
        return onMain
    }

    func seam() -> StemQueueFileSystem {
        StemQueueFileSystem(
            identity: { [self] path in
                condition.withLock {
                    identityReads += 1
                    if !noteCall() { while held { condition.wait() } }
                }
                return isUnplugged(path) ? nil : FileIdentity(atPath: path)
            },
            isUnfinalized: { [self] path, format in
                let isListed = condition.withLock {
                    headerReads += 1
                    if !noteCall() { while headersHeld { condition.wait() } }
                    return unfinalized.contains(path)
                }
                return usesLiveHeaders ? StemQueueFileSystem.live.isUnfinalized(path, format) : isListed
            },
            isRealDirectory: { [self] path in
                condition.withLock { _ = noteCall() }
                return StemQueueFileSystem.live.isRealDirectory(path)
            },
            directoryExists: { [self] path in
                condition.withLock { _ = noteCall() }
                return StemQueueFileSystem.live.directoryExists(path)
            },
            sweep: { [self] directories, excluding in
                condition.withLock {
                    let isOnMain = noteCall()
                    sweepCalls.append((directories, excluding))
                    if !isOnMain { while sweepsHeld { condition.wait() } }
                }
                if usesLiveSweep { StemQueueFileSystem.live.sweep(directories, excluding) }
            },
            sweepListed: { [self] folders, excluding in
                condition.withLock {
                    let isOnMain = noteCall()
                    listedSweepCalls.append(folders)
                    if !isOnMain { while held { condition.wait() } }
                }
                if usesLiveSweep { StemQueueFileSystem.live.sweepListed(folders, excluding) }
            },
            readTimeout: { [self] in
                let isHeld = condition.withLock { held || headersHeld } || isHeldElsewhere()
                return isHeld ? identityTimeout : Self.unhurried
            },
            uptime: { [self] in condition.withLock { time } },
            isUnplugged: { [self] in isUnplugged($0) },
            isOnExternalDrive: { [self] _ in condition.withLock { isExternal } }
        )
    }
}

@MainActor
final class StemJobQueueHarness {
    let root: URL
    let saveDirectory: URL
    let stemsDirectory: URL
    let probe: FileSystemProbe
    /// The queue's own: it waits only for a file that can't be read.
    let clock = ManualPollClock()
    private let started = Date()

    var modelInstalled = true
    var modelReady = true
    var sessionURL: URL?
    var recoveredPaths: Set<String> = []
    /// Later than any file a test creates, so a provisional job persisted by
    /// a test may adopt its take's identity at the next launch.
    var now = Date().addingTimeInterval(3600)

    init(probe: FileSystemProbe = FileSystemProbe()) throws {
        self.probe = probe
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stems-queue-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        saveDirectory = root.appendingPathComponent("Save", isDirectory: true)
        let appData = StemsComposition.appDataFolder(
            inApplicationSupport: root.appendingPathComponent("AppSupport", isDirectory: true),
            bundleIdentifier: "com.mdebritto.HomeRec.debug"
        )
        stemsDirectory = StemJobStore.directory(inAppDataFolder: appData)
        try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
    }

    func cleanUp() {
        probe.release()
        try? FileManager.default.removeItem(at: root)
    }

    var queueFileURL: URL { stemsDirectory.appendingPathComponent(StemJobStore.fileName) }

    /// Weak captures: a queue that outlives its test (a mutation that defers
    /// work, say) must fail an expectation, not crash the test host.
    func dependencies() -> StemJobQueue.Dependencies {
        StemJobQueue.Dependencies(
            isModelInstalledOrAskedFor: { [weak self] in self?.modelInstalled ?? false },
            isModelReady: { [weak self] in self?.modelReady ?? false },
            sessionURL: { [weak self] in self?.sessionURL },
            recoveredPaths: { [weak self] in self?.recoveredPaths ?? [] },
            saveDirectory: { [weak self, saveDirectory] in self?.saveDirectory ?? saveDirectory },
            fileSystem: probe.seam(),
            now: { [weak self] in self?.now ?? Date(timeIntervalSinceReferenceDate: 0) },
            clock: clock
        )
    }

    /// A queue that has not loaded yet: the state right after launch.
    func makeQueue(isEnabled: Bool = true) -> StemJobQueue {
        StemJobQueue(directory: stemsDirectory, isEnabled: isEnabled, dependencies: dependencies())
    }

    func makeLoadedQueue(isEnabled: Bool = true) async -> StemJobQueue {
        let queue = makeQueue(isEnabled: isEnabled)
        await queue.load()
        return queue
    }

    /// A regular file in the save folder, standing in for a closed take.
    @discardableResult
    func makeTakeFile(_ name: String = "recording_\(UUID().uuidString).wav", in directory: URL? = nil) throws -> URL {
        let url = (directory ?? saveDirectory).appendingPathComponent(name)
        try Data("take".utf8).write(to: url)
        return url.standardizedFileURL
    }

    /// The take whose file is at `url`, as the recorder hands it over: with
    /// the file it made, looked up now unless one is given.
    func take(
        at url: URL,
        format: AudioFormat = .wav,
        sourceKind: AudioSourceKind = .systemAll,
        duration: TimeInterval = 12,
        file: RecordingDrag? = nil
    ) -> FinalizedTake {
        FinalizedTake(url: url, file: file ?? RecordingDrag(url: url), format: format, sourceKind: sourceKind, duration: duration)
    }

    /// Creates a take file, hands it to `queue` as a clean stop would, and
    /// waits for its identity read and its write.
    @discardableResult
    func finalizeNewTake(into queue: StemJobQueue, duration: TimeInterval = 12, in directory: URL? = nil) async throws -> URL {
        let url = try makeTakeFile(in: directory)
        queue.takeDidFinalize(take(at: url, duration: duration))
        await queue.waitUntilSettled()
        return url
    }

    func readQueueFile() throws -> StemQueueFile {
        try JSONDecoder().decode(StemQueueFile.self, from: Data(contentsOf: queueFileURL))
    }

    func writeQueueFile(_ file: StemQueueFile) throws {
        try FileManager.default.createDirectory(at: stemsDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(file).write(to: queueFileURL)
    }

    func writeRawQueueFile(_ text: String) throws {
        try FileManager.default.createDirectory(at: stemsDirectory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: queueFileURL)
    }

    /// A temp folder with one file, both dated `age` seconds ago.
    func makeTempFolder(in directory: URL? = nil, age: TimeInterval = 0) throws -> URL {
        let url = (directory ?? saveDirectory)
            .appendingPathComponent(".homerec-stems-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let file = url.appendingPathComponent("recording_x - vocals.wav")
        try Data("partial".utf8).write(to: file)
        if age > 0 {
            let date = Date().addingTimeInterval(-age)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        return url.standardizedFileURL
    }

    /// The stems lines this process has logged about a job since the test began.
    func logLines(about job: UUID) throws -> [String] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        return try store.getEntries(at: store.position(date: started))
            .compactMap { ($0 as? OSLogEntryLog)?.composedMessage }
            .filter { $0.contains(StemsLogEvent.id(job)) }
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
}

/// Records what the queue tells its runner.
@MainActor
final class SpyStemJobRunner: StemJobRunning {
    private(set) var runnableCount = 0
    var onRunnable: (() -> Void)?
    private(set) var cancelled: [StemAttempt] = []

    func jobsDidBecomeRunnable() {
        runnableCount += 1
        onRunnable?()
    }
    func cancelAttempt(_ attempt: StemAttempt) { cancelled.append(attempt) }
}

/// Real WAV files from the real encoder: one closed cleanly, one copied aside
/// while still open, which is byte-for-byte what a crash leaves behind.
@MainActor
enum StemsWAVFixtures {
    static func makeFinalizedAndCrashed(in directory: URL) throws -> (finalized: URL, crashed: URL) {
        let finalized = directory.appendingPathComponent("recording_final.wav")
        let live = directory.appendingPathComponent("recording_live.wav")
        let crashed = directory.appendingPathComponent("recording_crashed.wav")
        let buffer = SampleBufferFixtures.makePCMBuffer(channels: 2, frames: 4_800, sampleRate: 48_000, interleaved: false) { channel, frame in
            Float(sin(Double(frame) * 0.05)) * (channel == 0 ? 0.4 : 0.2)
        }
        do {
            let encoder = WAVWriter()
            try encoder.createFile(at: finalized, sampleRate: 48_000, channels: 2)
            try encoder.writeBuffer(buffer)
            try encoder.finalize()
        }
        let open = WAVWriter()
        try open.createFile(at: live, sampleRate: 48_000, channels: 2)
        try open.writeBuffer(buffer)
        try FileManager.default.copyItem(at: live, to: crashed)
        try open.finalize()
        return (finalized, crashed)
    }
}

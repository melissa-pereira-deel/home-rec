//
//  StemJobQueue.swift
//  HomeRec
//
//  The persisted FIFO of takes waiting to be split into stems, and the single
//  owner of every fact about them: the jobs, the attempt in progress and its
//  progress, the pause reasons, and what `queue.json` says.
//
//  One owner on one actor is the point. A queue whose state is written from a
//  take callback, a runner task and the UI, each on its own path, is how
//  "four properties, three writers" bugs happen. Everything here is mutated on
//  the main actor, synchronously, so what the UI shows, what the runner starts
//  and what is written to disk are the same list.
//
//  No file-system call runs on the main actor. Takes can live on network
//  volumes, and a `stat` on a hung SMB or hard-mounted NFS share blocks until
//  the share answers: on the main actor that freezes the UI, holds the stop of
//  a take before its transition, and blows the quit deadline. So identity
//  reads, header reads, the launch scan and the sweep run on GCD utility
//  threads (never the Swift concurrency pool, which must not block), writes go
//  through the store's serial queue, and the main actor only applies what they
//  found. Nor does it build a URL or tidy a path in a way that asks the disk
//  (see `StemPath`).
//
//  One exception, in the runner: committing finished stems is a rename made
//  on the main actor, in the same turn as its last re-checks, so a take's
//  start can never interleave with it. It is made only right after an
//  off-main identity read of the same take answered within the runner's
//  `Policy.commitReadLimit` (250 ms); a slower volume holds the stems and is
//  asked again later instead.
//
//  What this type does not do: run anything. It never touches the engine and
//  opens a take only to read its header. The runner (`StemJobRunning`) asks it
//  for the next job, reports the attempt's progress and outcome back, and is told synchronously
//  when the job it is running goes away.
//

import Foundation
import Combine
import os

// MARK: - Runner seam

/// One attempt at separating one job. Reports from an attempt that is no
/// longer current (a late progress tick after a cancel, say) are ignored, so a
/// cancelled attempt can never move the status or finish the job.
nonisolated struct StemAttempt: Hashable, Sendable {
    let id: UUID
    let jobID: UUID
}

/// How an attempt ended.
///
/// The retry rule: an attempt counts against `StemsPolicy.maximumAttempts`
/// from the moment it starts. `.retryableFailure` leaves the job waiting at
/// the head of the queue while it has attempts left, and turns it into
/// `failed(.engine)` on the last one, and so does `.stoppedByMemoryPressure`.
/// `.interrupted` gives its attempt back.
nonisolated enum StemAttemptResult: Equatable, Sendable {
    /// Paused, quit, updated or recorded over before the end. The job waits
    /// at the head of the queue, restarts from zero, and the attempt does not
    /// count.
    case interrupted
    /// Paused because the Mac ran short of memory, and for nothing else. The
    /// job waits and restarts like an interrupted one, but the attempt counts.
    case stoppedByMemoryPressure
    case done(folder: URL)
    case failed(StemsFailure)
    /// A failure worth another try (the take changed under the engine, a
    /// prediction failed or produced non-finite output).
    case retryableFailure
    /// The take turned out to have nothing worth splitting, or nothing the
    /// engine can read.
    case skipped(StemSkipReason)

    /// What an attempt that ended with `error` reports, so the runner never
    /// decides this itself. The model errors (`.modelUnavailable`,
    /// `.modelContractMismatch`) end the attempt as `failed(.engine)`; the
    /// runner reports the model's state separately, through the model
    /// manager, which ends in `modelBecameUnavailable()` if it is gone.
    static func forEngineError(_ error: SeparationError) -> StemAttemptResult {
        // Exhaustive with no `default`: a new engine error must be classified.
        switch error {
        case .silentInput:
            return .skipped(.silent)
        case .inputUnreadable, .unsupportedInput, .resamplingFailed:
            return .skipped(.ineligible)
        case .inputChanged, .inferenceFailed, .nonFiniteOutput:
            return .retryableFailure
        case .modelUnavailable, .modelContractMismatch, .busy:
            return .failed(.engine)
        }
    }
}

/// Why a job was dropped without stems, as found by an attempt. The raw
/// values are `stems.skip` reason tokens.
nonisolated enum StemSkipReason: String, Sendable {
    case silent, short, ineligible
}

/// What runs the queue's jobs. Implemented by the runner; the queue holds it
/// weakly and calls it synchronously on the main actor.
@MainActor
protocol StemJobRunning: AnyObject {
    /// A job may have become runnable: the launch scan finished, a take's
    /// identity was confirmed, or a failed job was retried. Never called on a
    /// take's stop path. Must return at once.
    func jobsDidBecomeRunnable()

    /// The job behind `attempt` is gone (cancelled, Stems turned off, or the
    /// model went away). Stop the attempt now. By the time this is called the
    /// queue has already forgotten the attempt, so anything it reports later
    /// is ignored.
    func cancelAttempt(_ attempt: StemAttempt)
}

// MARK: - File-system seam

/// The result of reading a take's identity off the main actor.
nonisolated enum StemIdentityRead: Equatable, Sendable {
    case found(FileIdentity)
    /// Its drive is here, with no regular file at the path.
    case missing
    /// Its drive is unplugged, or could not say. The take may well be there
    /// next time, so nothing is dropped for it.
    case away
    /// The volume did not answer within `StemQueueFileSystem.identityTimeout`.
    case timedOut
}

/// Every blocking file-system call the queue makes, so tests can hold one
/// (a hung volume) or count them. All of them run off the main actor.
nonisolated struct StemQueueFileSystem: Sendable {
    /// One `stat`.
    var identity: @Sendable (String) -> FileIdentity?
    /// Opens a take and reads its header, to tell whether it was ever closed
    /// properly. The slowest of these: a file iCloud has evicted is downloaded
    /// first.
    var isUnfinalized: @Sendable (String, AudioFormat) -> Bool
    /// Whether a real directory (not a link to one) is at the path.
    var isRealDirectory: @Sendable (String) -> Bool
    var directoryExists: @Sendable (String) -> Bool
    /// Removes orphaned temporary folders in these directories, sparing the
    /// ones in use. `StemTempSweeper` owns the rules.
    var sweep: @Sendable (_ directories: [URL], _ excluding: Set<URL>) -> Void
    /// The same for temporary folders already known by name, without looking
    /// at anything beside them.
    var sweepListed: @Sendable (_ folders: [URL], _ excluding: Set<URL>) -> Void
    /// How long the read about to start may take. Asked at each read, so a
    /// test can let the one read it holds expire and give every other the time
    /// a busy machine needs.
    var readTimeout: @Sendable () -> TimeInterval = { StemsPolicy.identityTimeout }
    var identityTimeout: TimeInterval { readTimeout() }
    /// Seconds on a monotonic clock, read on the thread that makes a call, to
    /// tell how long the volume took to answer.
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Whether a path is on an external drive that is not connected.
    var isUnplugged: @Sendable (String) -> Bool = { SavedFileCheck.isOnUnpluggedDrive($0) }
    /// Whether a path is on a drive that can be unplugged, connected or not.
    var isOnExternalDrive: @Sendable (String) -> Bool = { $0.hasPrefix("/Volumes/") }

    /// What is at a take's path now. Blocking.
    func look(atPath path: String) -> StemIdentityRead {
        var current: FileIdentity?
        let answer = SavedFileCheck(isUnplugged: isUnplugged).find(path) {
            current = identity(path)
            return current == nil ? nil : true
        }
        switch answer {
        case .here: return current.map(StemIdentityRead.found) ?? .missing
        case .away: return .away
        case .gone: return .missing
        }
    }

    static let live = StemQueueFileSystem(
        identity: { FileIdentity(atPath: $0) },
        isUnfinalized: { StemTakeHeader.isUnfinalized(atPath: $0, format: $1) },
        isRealDirectory: { (try? FileManager.default.attributesOfItem(atPath: $0))?[.type] as? FileAttributeType == .typeDirectory },
        directoryExists: { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        },
        sweep: { StemTempSweeper.sweep(in: $0, excluding: $1) },
        sweepListed: { StemTempSweeper.sweep(listed: $0, excluding: $1) }
    )
}

/// Runs blocking file-system work on a GCD utility thread and suspends the
/// caller until it answers. Never the main actor, never the concurrency pool.
nonisolated enum StemsBackgroundIO {
    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }

    /// Reads a take's identity, giving up after the seam's timeout. A read
    /// that hangs keeps its GCD thread until the volume answers, but nothing
    /// waits for it past the timeout.
    static func readIdentity(atPath path: String, using fileSystem: StemQueueFileSystem) async -> StemIdentityRead {
        await timedReadIdentity(atPath: path, using: fileSystem).read
    }

    /// `readIdentity`, and how long the volume took over it.
    ///
    /// Timed on the reading thread, around the call alone. Timed by the
    /// caller, it would include the wait for a GCD thread and the way back to
    /// the caller's actor, which on a busy Mac say nothing about the volume.
    static func timedReadIdentity(atPath path: String, using fileSystem: StemQueueFileSystem)
        async -> (read: StemIdentityRead, took: TimeInterval) {
        let timeout = fileSystem.identityTimeout
        return await withCheckedContinuation { continuation in
            let answered = OSAllocatedUnfairLock(initialState: false)
            let answer: @Sendable (StemIdentityRead, TimeInterval) -> Void = { read, took in
                let isFirst = answered.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if isFirst { continuation.resume(returning: (read, took)) }
            }
            DispatchQueue.global(qos: .utility).async {
                let started = fileSystem.uptime()
                let read = fileSystem.look(atPath: path)
                answer(read, fileSystem.uptime() - started)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                answer(.timedOut, timeout)
            }
        }
    }
}

// MARK: - Queue

@MainActor
final class StemJobQueue: ObservableObject {

    /// Facts the queue reads but does not own. Injected so every rule can be
    /// driven from a test.
    struct Dependencies {
        /// A usable model is on this Mac, whether or not it can be loaded at
        /// this moment, or was asked for: being downloaded or set up, or that
        /// failed and the user can try again. An in-memory read. While false a
        /// finished take is refused for good; waiting jobs stay.
        ///
        /// Apart from `isModelReady` because a take recorded while a model is
        /// set up, or warmed after an OS update, must still get its stems.
        var isModelInstalledOrAskedFor: @MainActor () -> Bool
        /// An attempt may load the model now. An in-memory read. While false
        /// no attempt starts and jobs wait; whoever turns it true tells the
        /// runner, with `jobsDidBecomeRunnable()`.
        var isModelReady: @MainActor () -> Bool
        /// The file the recorder's open session owns, if any.
        var sessionURL: @MainActor () -> URL?
        /// Paths the user has recovered after a crash. Must not touch the
        /// file system: wire it to the stored list's keys, not to a read that
        /// checks each file.
        var recoveredPaths: @MainActor () -> Set<String>
        /// The current save folder, swept for orphaned temp folders at launch.
        var saveDirectory: @MainActor () -> URL
        var fileSystem: StemQueueFileSystem = .live
        var now: @MainActor () -> Date = { Date() }
        /// For the waits between tries to read `queue.json`.
        var clock: any PollClock = SystemPollClock()
    }

    /// In enqueue order. At most one failed or done entry, and only for the
    /// newest take.
    @Published private(set) var jobs: [StemJob] = []
    @Published private(set) var pauseReasons: Set<StemsPauseReason> = []
    @Published private(set) var currentAttempt: StemAttempt?
    /// The current attempt's progress. Never decreases within an attempt.
    @Published private(set) var currentFraction: Double = 0

    /// Whether Stems is on. Takes that finish while it is off never become
    /// jobs, and turning it on never looks back for them.
    private(set) var isEnabled: Bool {
        didSet { if !isEnabled, !hasReadFile { wasOffBeforeFile = true } }
    }
    /// Stems was off at any time with the file still unread. Its jobs go when it
    /// is read, even if Stems is on by then.
    private var wasOffBeforeFile: Bool
    /// Whether the jobs in `queue.json` are among `jobs`. Until then nothing is
    /// written. From then on they can be counted, cancelled and turned off.
    private(set) var hasReadFile = false
    /// Whether the user's folders and every job's take have been looked at too.
    /// Until then nothing is runnable. It may never come: a hung share, or a
    /// request for access to a folder that nobody answers, takes as long as it
    /// takes.
    private(set) var isLoaded = false
    /// The launch's look at all that is under way.
    var isCheckingJobs: Bool { loadStarted && !isLoaded }
    /// `queue.json` could not be read, and nothing has been written since. It
    /// may be readable at the next launch, with its jobs.
    private var hasUnreadJobs = false
    /// Jobs from the file whose takes are still to be looked at.
    private var uncheckedJobIDs: Set<UUID> = []
    /// `queue.json` came from a newer version. This process then behaves as
    /// if Stems were off: it enqueues nothing, runs nothing, writes nothing.
    private(set) var isLockedByNewerVersion = false
    /// For the support report: outcome, reason token and date, no path.
    private(set) var lastOutcome: StemLastOutcome?
    /// Temp folders an attempt may have created and not yet deleted, from
    /// this launch and earlier ones.
    private(set) var pendingCleanup: [String] = []
    /// The temp folders this process recorded and still owns: the running
    /// attempt's, and any finished one held to commit later. A sweep must
    /// spare them.
    private(set) var temporaryDirectoriesInUse: Set<URL> = []
    /// Volumes macOS is about to unmount. Nothing on them is opened.
    private var volumesBeingEjected: Set<String> = []
    /// Folders this process made and could not delete, because their drive was
    /// gone or going. Also in `pendingCleanup`.
    private var foldersLeftBehind: Set<String> = []
    /// Jobs whose drive was away when they were last looked at. For showing
    /// alone: whether one may run is asked again each time.
    @Published private(set) var awayJobIDs: Set<UUID> = []

    weak var runner: (any StemJobRunning)?

    let store: StemJobStore
    private let dependencies: Dependencies
    private var loadStarted = false
    /// What the file held, between `readFile()` and `checkJobs()`.
    private var launchFile: LaunchFile?
    private var identityReadsInFlight = 0
    private var settleWaiters: [CheckedContinuation<Void, Never>] = []

    /// Does no I/O. Call `readFile()` and then `checkJobs()`; until both have
    /// finished, takes can still be enqueued, but nothing runs.
    init(directory: URL, isEnabled: Bool, dependencies: Dependencies) {
        self.store = StemJobStore(directory: directory)
        self.isEnabled = isEnabled
        self.wasOffBeforeFile = !isEnabled
        self.dependencies = dependencies
    }

    /// Whether this queue may enqueue and run: Stems is on and the file is
    /// not a newer version's.
    var isActive: Bool { isEnabled && !isLockedByNewerVersion }

    // MARK: - The take-finalized hook

    /// Called by the recorder once per take whose file closed cleanly, before
    /// it reports the stop.
    ///
    /// No file-system call: the cheap checks (Stems on, a model here or asked for,
    /// not a microphone, long enough, made from a file the recorder knows) run
    /// on values alone, and an eligible take is added as a provisional job with no identity. Its write and its
    /// identity read both happen off the main actor afterwards; a take whose
    /// identity can't be read, or not in time, is dropped then. Never calls
    /// out to the runner.
    func takeDidFinalize(_ take: FinalizedTake) {
        let active = isActive
        let verdict = StemsEligibility.atEnqueue(
            take,
            isEnabled: active,
            isModelInstalled: active && dependencies.isModelInstalledOrAskedFor()
        )
        guard verdict == .eligible else {
            logRefusal(verdict)
            return
        }

        let path = StemPath.canonical(take.url)
        let runningJobID = currentAttempt?.jobID
        // A new take supersedes every finished entry (they exist only for the
        // newest take's row), and any older job at the same path, which can
        // only be a file since replaced under a reused name.
        for job in jobs where job.id != runningJobID && job.phase == .queued && job.takePath == path {
            logCancel(job, reason: "moved")
        }
        jobs.removeAll { $0.id != runningJobID && ($0.phase != .queued || $0.takePath == path) }

        let job = StemJob(
            id: UUID(),
            takePath: path,
            identity: nil,
            file: take.file,
            formatRawValue: take.format.rawValue,
            enqueuedAt: dependencies.now(),
            attempts: 0,
            phase: .queued,
            gain: nil
        )
        jobs.append(job)
        // The launch scan may still find jobs with nothing left to them. They
        // must not push out one that has its take, so `apply` counts then.
        if isLoaded { enforceCapacity() }
        persist()
        StemsLogEvent.enqueue.log(["job": StemsLogEvent.id(job.id), "dur_s": Self.wholeSeconds(take.duration)])
        resolveIdentity(of: job, ifTimedOut: .drop)
    }

    /// What a read that isn't answered in time does to its job.
    private enum TimeoutRule {
        /// For the first read, right after the take: its volume has just been
        /// written to.
        case drop
        /// For a drive that has come back and may still be waking up. It says
        /// nothing about the take, and the next `drivesDidChange` asks again.
        case keepWaiting
    }

    private func resolveIdentity(of job: StemJob, ifTimedOut timeoutRule: TimeoutRule) {
        let fileSystem = dependencies.fileSystem
        let path = job.takePath
        let jobID = job.id
        identityReadsInFlight += 1
        Task { [weak self] in
            let read = await StemsBackgroundIO.readIdentity(atPath: path, using: fileSystem)
            self?.applyIdentity(read, toJob: jobID, ifTimedOut: timeoutRule)
        }
    }

    /// A file at the take's path that isn't the one the recorder made is
    /// somebody else's, and is never opened.
    private func applyIdentity(_ read: StemIdentityRead, toJob jobID: UUID, ifTimedOut timeoutRule: TimeoutRule) {
        defer {
            identityReadsInFlight -= 1
            resumeSettleWaitersIfIdle()
        }
        guard let index = jobs.firstIndex(where: { $0.id == jobID }), jobs[index].identity == nil else { return }
        switch read {
        case .found(let identity) where !Self.isTake(identity, of: jobs[index]):
            drop(jobs[index], verdict: .moved)
        case .found(let identity):
            jobs[index].identity = identity
            persist()
            if isLoaded { runner?.jobsDidBecomeRunnable() }
        case .away:
            // Unplugged as the take closed. `drivesDidChange` asks again.
            break
        case .timedOut where timeoutRule == .keepWaiting:
            break
        case .missing, .timedOut:
            let job = jobs.remove(at: index)
            lastOutcome = StemLastOutcome(.skipped, reason: "ineligible", date: dependencies.now())
            persist()
            StemsLogEvent.skip.log(["job": StemsLogEvent.id(job.id), "reason": "ineligible"])
        }
    }

    // MARK: - Drives that come and go

    /// A volume was mounted or unmounted: jobs that waited for one may run.
    /// What an attempt left on it goes first, to make room for the next one.
    func drivesDidChange() async {
        await removeFoldersLeftBehind()
        for job in jobs where job.phase == .queued && job.identity == nil && !uncheckedJobIDs.contains(job.id) {
            resolveIdentity(of: job, ifTimedOut: .keepWaiting)
        }
        if isLoaded { runner?.jobsDidBecomeRunnable() }
    }

    /// This process's own folders are deleted at once. Listed ones from before
    /// it may be another running copy's, so they are swept under its rules.
    private func removeFoldersLeftBehind() async {
        guard isLoaded, !isLockedByNewerVersion else { return }
        let inUse = temporaryDirectoriesInUse
        let ours = foldersLeftBehind
        let listed = pendingCleanup.filter { !isBeingEjected($0) }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }.filter { !inUse.contains($0) }
        guard !listed.isEmpty else { return }
        let fileSystem = dependencies.fileSystem
        let removed: [URL] = await StemsBackgroundIO.run(timeout: fileSystem.identityTimeout, orElse: []) {
            let reachable = listed.filter { !fileSystem.isUnplugged($0.path) }
            for folder in reachable where ours.contains(folder.path) { StemLayout.discardTemporaryDirectory(at: folder) }
            fileSystem.sweepListed(reachable, inUse)
            return reachable.filter { StemLayout.isDeleted($0) && !fileSystem.isUnplugged($0.path) }
        }
        removed.forEach { clearPendingCleanup($0) }
    }

    /// Between macOS asking to unmount a volume and its being gone, or staying
    /// after all, no attempt opens anything on it.
    func setBeingEjected(_ isBeingEjected: Bool, volume: String) {
        if isBeingEjected { volumesBeingEjected.insert(volume) } else { volumesBeingEjected.remove(volume) }
    }

    func isBeingEjected(_ path: String) -> Bool {
        volumesBeingEjected.contains { StemPath.isPath(path, onVolume: $0) }
    }

    // MARK: - Launch

    /// In seconds, between two tries to read `queue.json`.
    private static let waitsForReadableFile: [TimeInterval] = [0.1, 0.3, 0.6, 1]

    /// `readFile()` and `checkJobs()`, one after the other.
    func load() async {
        await readFile()
        await checkJobs()
    }

    /// Reads `queue.json` off the main actor and takes its jobs over, ahead of
    /// any enqueued since launch. Call once, at launch; later calls return at
    /// once.
    ///
    /// Apart from `checkJobs()`, because this asks only the app's own folder:
    /// the user can be told what is waiting, and turn it off, while a share or
    /// a request for access to a folder keeps the rest of the launch waiting.
    ///
    /// With Stems off its unfinished jobs are forgotten here.
    ///
    /// A file that can't be read is tried again for about two seconds. After
    /// that the queue starts empty, and the file stays as it is until there is
    /// something to write.
    func readFile() async {
        guard !loadStarted else { return }
        loadStarted = true
        let store = store
        var result = await StemsBackgroundIO.run { store.load() }
        for wait in Self.waitsForReadableFile where result == .unreadable {
            try? await dependencies.clock.sleep(for: wait)
            result = await StemsBackgroundIO.run { store.load() }
        }
        adopt(LaunchFile(result: result, wasOff: wasOffBeforeFile))
    }

    /// Looks at what the jobs in the file are about, and cleans up after
    /// earlier launches, off the main actor, then applies the result here. Call
    /// once, after `readFile()`. Until it returns nothing runs.
    ///
    /// Off the main actor: have the sweeper remove orphaned temp folders in the
    /// save folder, beside every job, and beside every listed `pendingCleanup`
    /// entry (under its rules: exact name, a real directory, not in use, idle
    /// for 10 minutes); forget listed entries that are gone; and re-read every
    /// job's identity.
    ///
    /// With Stems off, at launch or since, none of the user's folders is looked
    /// into: listing one can make macOS ask for access to it, at a launch, for
    /// a feature that is off. Only the temp folders the file lists are removed,
    /// under the same rules.
    ///
    /// On the main actor: drop jobs whose take moved, unless they are gone
    /// already, write the result, and tell the runner.
    func checkJobs() async {
        guard let file = launchFile else { return }
        launchFile = nil
        let fileSystem = dependencies.fileSystem
        let saveDirectory = file.wasOff || !isEnabled ? nil : StemPath.folderURL(dependencies.saveDirectory())
        let inUse = temporaryDirectoriesInUse
        let scan = await StemsBackgroundIO.run {
            Self.scanAtLaunch(file: file, fileSystem: fileSystem, saveDirectory: saveDirectory, excluding: inUse)
        }
        apply(scan)
    }

    /// What `queue.json` said at launch.
    private nonisolated struct LaunchFile: Sendable {
        let result: StemJobStore.LoadResult
        /// Stems was off at any time until the read ended, so its takes are not
        /// looked at. All but finished jobs must be forgotten, even if it has
        /// been turned on since.
        let wasOff: Bool

        var contents: StemQueueFile? {
            if case .loaded(let file) = result { return file }
            return nil
        }
    }

    private nonisolated struct LaunchScan: Sendable {
        /// The identity of every take that is still its job's.
        var confirmed: [UUID: FileIdentity] = [:]
        /// Jobs whose drive is away. They wait as they are.
        var away: Set<UUID> = []
        /// Jobs with nothing left to them: the take moved, was deleted or was
        /// replaced, or the finished stems are gone.
        var gone: Set<UUID> = []
        /// Folders in the file's `pendingCleanup` that need no more cleaning up.
        var cleanedUp: Set<String> = []
        /// What the file recorded last, to tell whether anything came after it.
        var lastOutcome: StemLastOutcome?
    }

    /// - Parameter saveDirectory: the folder to sweep; nil while Stems is off.
    nonisolated private static func scanAtLaunch(
        file: LaunchFile,
        fileSystem: StemQueueFileSystem,
        saveDirectory: URL?,
        excluding: Set<URL>
    ) -> LaunchScan {
        guard let contents = file.contents else {
            if let saveDirectory { fileSystem.sweep([saveDirectory], excluding) }
            return LaunchScan()
        }

        // Only exact temp-folder names are ever acted on; anything else in the
        // list is forgotten, never followed.
        func folder(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }
        let listed = contents.pendingCleanup.filter {
            $0.hasPrefix("/") && StemLayout.isTemporaryDirectoryName(folder($0).lastPathComponent)
        }
        if let saveDirectory {
            var directories = [saveDirectory]
            for url in contents.jobs.map(\.takeURL) + listed.map(folder) {
                let parent = StemPath.folderURL(url.deletingLastPathComponent())
                if !directories.contains(parent) { directories.append(parent) }
            }
            fileSystem.sweep(directories, excluding)
        } else if !listed.isEmpty {
            fileSystem.sweepListed(listed.map(folder), excluding)
        }
        // A listed folder younger than the sweep's idle limit survives it and
        // stays listed for the next launch: another running copy may own it.
        // Anything else still there (a file, a link) is not the queue's to
        // delete, and is forgotten.
        // One on a drive that is away stays listed too, or it would be left on
        // that drive for good.
        let remaining = listed.filter { fileSystem.isRealDirectory($0) || fileSystem.isUnplugged($0) }

        var scan = LaunchScan(cleanedUp: Set(contents.pendingCleanup).subtracting(remaining),
                              lastOutcome: contents.lastOutcome)
        guard saveDirectory != nil else { return scan }
        for job in contents.jobs {
            switch confirm(job, using: fileSystem) {
            case .away:
                scan.away.insert(job.id)
            case .moved:
                scan.gone.insert(job.id)
            case .same(let identity):
                if case .done(let folderPath) = job.phase, !fileSystem.directoryExists(folderPath) {
                    scan.gone.insert(job.id)
                } else {
                    scan.confirmed[job.id] = identity
                }
            }
        }
        return scan
    }

    private nonisolated enum Confirmation {
        case same(FileIdentity), moved, away
    }

    /// The identity a persisted job may keep. A provisional job (persisted
    /// before its identity read answered) adopts the file's if it is its take's.
    nonisolated private static func confirm(_ job: StemJob, using fileSystem: StemQueueFileSystem) -> Confirmation {
        guard job.format != nil else { return .moved }
        let current: FileIdentity
        switch fileSystem.look(atPath: job.takePath) {
        case .away: return .away
        case .missing, .timedOut: return .moved
        case .found(let identity): current = identity
        }
        if let stored = job.identity { return current.isSavedFile(stored) ? .same(stored) : .moved }
        return isTake(current, of: job) ? .same(current) : .moved
    }

    /// Whether a job without an identity may adopt `identity`: only if that is
    /// the file the recorder made for the take.
    ///
    /// A job from a build that didn't say which file that was adopts whatever
    /// was created no later than the job: a file created after it can't be the
    /// take that was enqueued.
    nonisolated private static func isTake(_ identity: FileIdentity, of job: StemJob) -> Bool {
        if let file = job.file { return file.isSameFile(as: identity) }
        guard let created = identity.creationDate else { return false }
        return created <= job.enqueuedAt
    }

    private func adopt(_ file: LaunchFile) {
        hasReadFile = true
        launchFile = file
        if case .newerSchema = file.result {
            isLockedByNewerVersion = true
            jobs.removeAll()
            return
        }
        // Off, at any time until now, forgets the jobs of an unread file too.
        // Writing moves it aside.
        var dirty = file.result == .corrupt || (file.result == .unreadable && file.wasOff)
        hasUnreadJobs = file.result == .unreadable
        var restored = file.contents?.jobs ?? []
        // Anything recorded since launch is newer than the file.
        if lastOutcome == nil { lastOutcome = file.contents?.lastOutcome }
        if file.wasOff, forgetUnfinished(in: &restored, reason: "off") { dirty = true }

        // Takes enqueued since launch go after the restored ones and replace
        // any restored entry for the same path; the newest take is one of
        // them, so restored finished entries have no row left to show on.
        let early = jobs
        if !early.isEmpty {
            let earlyPaths = Set(early.map(\.takePath))
            restored.removeAll { $0.phase != .queued || earlyPaths.contains($0.takePath) }
            dirty = true
        }
        if !file.wasOff { uncheckedJobIDs = Set(restored.map(\.id)) }
        pendingCleanup = file.contents?.pendingCleanup ?? []
        // Assigned even if nothing changes: that is what tells Settings that
        // the file has been read.
        jobs = restored + early
        if dirty { persist() }
    }

    /// Changes only jobs that are still there: whatever the user cancelled or
    /// turned off while the disk was asked stays gone.
    private func apply(_ scan: LaunchScan) {
        isLoaded = true
        uncheckedJobIDs = []
        guard !isLockedByNewerVersion else { return }

        var checked = jobs
        var adoptedIdentity = false
        for index in checked.indices where checked[index].identity == nil {
            if let identity = scan.confirmed[checked[index].id] {
                checked[index].identity = identity
                adoptedIdentity = true
            }
        }
        let gone = checked.filter { scan.gone.contains($0.id) }
        checked.removeAll { scan.gone.contains($0.id) }
        for job in gone where job.phase == .queued {
            logCancel(job, reason: "moved")
            // What has been recorded since launch is newer.
            if lastOutcome == scan.lastOutcome {
                lastOutcome = StemLastOutcome(.cancelled, reason: "moved", date: dependencies.now())
            }
        }
        jobs = checked
        awayJobIDs = scan.away.intersection(checked.map(\.id))
        pendingCleanup.removeAll { scan.cleanedUp.contains($0) }

        let count = jobs.count
        enforceCapacity()
        if adoptedIdentity || !gone.isEmpty || !scan.cleanedUp.isEmpty || jobs.count != count { persist() }
        if jobs.contains(where: Self.isRunnable) { runner?.jobsDidBecomeRunnable() }
        // A drive that came back since the scan looked has had its event, and
        // `drivesDidChange` left these jobs to the scan.
        for job in jobs where scan.away.contains(job.id) && job.phase == .queued && job.identity == nil {
            resolveIdentity(of: job, ifTimedOut: .keepWaiting)
        }
    }

    /// False if there was nothing to forget. A finished job stays: Show in
    /// Finder finds the stems by it, and they are the user's with Stems on or off.
    private func forgetUnfinished(in list: inout [StemJob], reason: String) -> Bool {
        let dropped = Self.takeUnfinished(from: &list)
        guard !dropped.isEmpty else { return false }
        for job in dropped where job.phase == .queued { logCancel(job, reason: reason) }
        lastOutcome = StemLastOutcome(.cancelled, reason: reason, date: dependencies.now())
        return true
    }

    // MARK: - UI API

    /// The jobs that turning Stems off forgets: waiting, running or failed.
    /// The menu and progress updates only ask whether any exist or how many.
    var unfinishedJobs: LazyFilterSequence<[StemJob]> {
        jobs.lazy.filter(Self.isUnfinished)
    }

    /// The number shown before Off must match what Off removes.
    nonisolated private static func isUnfinished(_ job: StemJob) -> Bool { !job.isDone }

    private static func takeUnfinished(from list: inout [StemJob]) -> [StemJob] {
        let unfinished = list.filter(Self.isUnfinished)
        list.removeAll(where: Self.isUnfinished)
        return unfinished
    }

    /// What the UI shows for `mix`.
    func status(for mix: URL) -> StemJobStatus {
        let path = StemPath.canonical(mix)
        guard let job = jobs.last(where: { $0.takePath == path }) else { return .none }
        // Its folder may be gone; Show in Finder must not be sent there.
        if job.isDone, uncheckedJobIDs.contains(job.id) { return .none }
        return StemJobStatus.project(
            job,
            runningFraction: currentAttempt?.jobID == job.id ? currentFraction : nil,
            isHead: job.id == headJobID,
            pauseReasons: pauseReasons
        )
    }

    /// The ✕. Removes a waiting or running job and stops its attempt. On a
    /// failed entry it dismisses the failure. Finished stems are never touched.
    func cancel(mix: URL) {
        let path = StemPath.canonical(mix)
        guard let index = jobs.lastIndex(where: { $0.takePath == path }) else { return }
        let job = jobs[index]
        switch job.phase {
        case .done:
            return
        case .failed:
            jobs.remove(at: index)
            persist()
        case .queued:
            jobs.remove(at: index)
            let attempt = currentAttempt?.jobID == job.id ? takeCurrentAttempt() : nil
            lastOutcome = StemLastOutcome(.cancelled, reason: "user", date: dependencies.now())
            persist()
            logCancel(job, reason: "user")
            if let attempt { runner?.cancelAttempt(attempt) }
        }
    }

    /// "Try again" on a failed take: the job waits again, in its place, with
    /// a fresh set of attempts.
    func retry(mix: URL) {
        guard isActive else { return }
        let path = StemPath.canonical(mix)
        guard let index = jobs.lastIndex(where: { $0.takePath == path }),
              case .failed = jobs[index].phase else { return }
        jobs[index].phase = .queued
        jobs[index].attempts = 0
        persist()
        StemsLogEvent.enqueue.log(["job": StemsLogEvent.id(jobs[index].id)])
        if isLoaded { runner?.jobsDidBecomeRunnable() }
    }

    /// Turning Stems off stops the attempt and forgets every unfinished job, so
    /// turning it back on can never split a take recorded while it was off. The
    /// model stays installed, and finished stems can still be found.
    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled { removeUnfinishedJobs(reason: "off") }
    }

    /// The model became unavailable or was removed. Jobs are model-agnostic,
    /// but with no model to run them they would wait forever, so the queue
    /// turns off and clears, as the preference does.
    func modelBecameUnavailable() {
        isEnabled = false
        removeUnfinishedJobs(reason: "model")
    }

    // MARK: - Runner API

    /// Every reason that currently holds the head job back. The runner owns
    /// acting on them; here they are shown, and no take is opened for an
    /// attempt while there is one.
    func setPauseReasons(_ reasons: Set<StemsPauseReason>) {
        if reasons != pauseReasons { pauseReasons = reasons }
    }

    /// The job to attempt next, after re-checking it against the disk.
    ///
    /// **Call it from the runner's own task, never synchronously from a
    /// state-change sink**: it suspends while the take's identity is read off
    /// the main actor, and the queue may change meanwhile (it re-checks).
    ///
    /// Walks the waiting jobs in order. Drops, with a log line, each whose
    /// take has moved, belongs to the open session, was recovered after a
    /// crash, or was never finalized, and fails each that has used up its
    /// attempts. Returns nil before `load()` has finished, while an attempt
    /// is in progress, while Stems is off, while the model isn't ready or a
    /// pause holds (jobs keep waiting then), or when the take's volume doesn't
    /// answer in time (the job keeps waiting for a later call).
    ///
    /// Both reads of the take, its identity and then its header, run off the
    /// main actor and are given up on after the same timeout. A timeout says
    /// nothing about the take: the job waits, and is never dropped for it.
    ///
    /// A job whose drive is away waits as well, without holding up the ones
    /// behind it.
    func nextJobForAttempt() async -> StemJob? {
        var away: Set<UUID> = []
        while true {
            guard mayReadTakes else { return nil }
            guard let job = jobs.first(where: {
                Self.isRunnable($0) && !away.contains($0.id) && !isBeingEjected($0.takePath)
            }) else {
                if awayJobIDs != away { awayJobIDs = away }
                return nil
            }
            if job.attempts >= StemsPolicy.maximumAttempts {
                exhaust(job)
                continue
            }
            guard let format = job.format else {
                drop(job, verdict: .unfinalized)
                continue
            }

            let fileSystem = dependencies.fileSystem
            let path = job.takePath
            let read = await StemsBackgroundIO.readIdentity(atPath: path, using: fileSystem)

            // The queue may have changed, and a take may have started, while
            // the read was in flight.
            guard mayReadTakes else { return nil }
            guard jobs.first(where: { $0.id == job.id }) == job else { continue }
            let current: FileIdentity?
            switch read {
            case .timedOut: return nil
            case .away:
                away.insert(job.id)
                continue
            case .missing: current = nil
            case .found(let identity): current = identity
            }
            let refusal = attemptVerdict(for: job, currentIdentity: current, isUnfinalized: nil)
            guard refusal == .eligible else {
                drop(job, verdict: refusal)
                continue
            }

            guard !isBeingEjected(path) else { continue }
            let header: HeaderRead? = await StemsBackgroundIO.run(timeout: fileSystem.identityTimeout, orElse: nil) {
                guard fileSystem.isUnfinalized(path, format) else { return .finalized }
                // A header that can't be read counts as unfinalized.
                return fileSystem.isUnplugged(path) ? .away : .unfinalized
            }

            // As after the first read, and the take may have been claimed too.
            guard mayReadTakes else { return nil }
            guard jobs.first(where: { $0.id == job.id }) == job else { continue }
            guard let header else { return nil }
            guard header != .away else {
                away.insert(job.id)
                continue
            }
            let verdict = attemptVerdict(for: job, currentIdentity: current, isUnfinalized: header == .unfinalized)
            if verdict == .eligible, let current {
                if awayJobIDs != away { awayJobIDs = away }
                return adopt(current, for: job)
            }
            drop(job, verdict: verdict)
        }
    }

    private nonisolated enum HeaderRead { case finalized, unfinalized, away }

    /// The job, with its take's identity as it reads today. A FAT32 drive's
    /// file times move with the time zone it is mounted in; from here to the
    /// end of the attempt, any difference at all means another file.
    private func adopt(_ identity: FileIdentity, for job: StemJob) -> StemJob {
        guard identity != job.identity, let index = jobs.firstIndex(where: { $0.id == job.id }) else { return job }
        jobs[index].identity = identity
        persist()
        return jobs[index]
    }

    private func attemptVerdict(for job: StemJob, currentIdentity: FileIdentity?,
                                isUnfinalized: Bool?) -> StemsEligibility.AttemptVerdict {
        StemsEligibility.atAttemptStart(
            job,
            currentIdentity: currentIdentity,
            sessionURL: dependencies.sessionURL(),
            recoveredPaths: dependencies.recoveredPaths(),
            isUnfinalized: isUnfinalized
        )
    }

    /// Marks `jobID` as running. Returns nil if it can't start: not loaded,
    /// Stems is off, another attempt is in progress, or the job isn't waiting
    /// with a confirmed identity.
    func beginAttempt(jobID: UUID) -> StemAttempt? {
        guard canStartAttempt,
              let index = jobs.firstIndex(where: { $0.id == jobID }),
              Self.isRunnable(jobs[index]), !isBeingEjected(jobs[index].takePath) else { return nil }
        jobs[index].attempts += 1
        let attempt = StemAttempt(id: UUID(), jobID: jobID)
        currentAttempt = attempt
        currentFraction = 0
        persist()
        return attempt
    }

    /// Applies progress from the current attempt only, clamped to [0, 1] and
    /// never lower than what was already shown for it. Never persisted.
    func reportProgress(_ fraction: Double, for attempt: StemAttempt) {
        guard attempt == currentAttempt, fraction.isFinite else { return }
        let clamped = min(max(fraction, 0), 1)
        if clamped > currentFraction { currentFraction = clamped }
    }

    /// Ends the current attempt. A result from any other attempt is ignored.
    ///
    /// A failed or finished job is kept, for its row's "Try again" or Reveal,
    /// only if it is still the newest take; otherwise nothing would ever
    /// show it, and it is dropped. `lastOutcome` records it either way.
    func finishAttempt(_ attempt: StemAttempt, with result: StemAttemptResult) {
        guard attempt == currentAttempt else { return }
        currentAttempt = nil
        currentFraction = 0
        guard let index = jobs.firstIndex(where: { $0.id == attempt.jobID }) else { return }
        let now = dependencies.now()
        switch result {
        case .interrupted:
            jobs[index].attempts = max(0, jobs[index].attempts - 1)
        case .retryableFailure, .stoppedByMemoryPressure:
            if jobs[index].attempts >= StemsPolicy.maximumAttempts {
                // The same to the user. The support report tells them apart.
                let reason = result == .stoppedByMemoryPressure ? StemAttemptEnding.reason(for: result) : nil
                settle(index, as: .failed(.engine), reason: reason, now: now)
            }
        case .done(let folder):
            lastOutcome = StemLastOutcome(.done, date: now)
            if index == jobs.indices.last {
                jobs[index].phase = .done(folderPath: StemPath.canonical(folder))
            } else {
                jobs.remove(at: index)
            }
        case .failed(let failure):
            settle(index, as: .failed(failure), now: now)
        case .skipped(let reason):
            lastOutcome = StemLastOutcome(.skipped, reason: reason.rawValue, date: now)
            jobs.remove(at: index)
        }
        persist()
    }

    /// Remembers the writer's gain for a job, with the model it came from.
    func storeOutputGain(_ outputGain: Float, model: SeparationModelID, forJob jobID: UUID) {
        guard outputGain.isFinite, let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[index].gain = StemJobGain(model: model, outputGain: outputGain)
        persist()
    }

    /// The remembered gain, only if it came from `model`. A gain from another
    /// model is forgotten here, so it is never applied to that model's output.
    func outputGain(forJob jobID: UUID, model: SeparationModelID) -> Float? {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
              let gain = jobs[index].gain else { return nil }
        guard gain.model == model else {
            jobs[index].gain = nil
            persist()
            return nil
        }
        return gain.outputGain
    }

    /// Records a temp folder **before** it is created, and returns once the
    /// record is on disk. When it returns false the caller must not create
    /// the folder, because a crash could then leave it behind unlisted. Also
    /// marks the folder as in use, so no sweep in this process removes it.
    func recordPendingCleanup(_ folder: URL) async -> Bool {
        guard isLoaded, !isLockedByNewerVersion,
              StemLayout.isTemporaryDirectoryName(folder.lastPathComponent) else { return false }
        let url = StemPath.folderURL(folder)
        let path = url.path
        let isNew = !pendingCleanup.contains(path)
        if isNew { pendingCleanup.append(path) }
        temporaryDirectoriesInUse.insert(url)
        let saved = await store.save(snapshot)
        if !saved, isNew {
            pendingCleanup.removeAll { $0 == path }
            temporaryDirectoriesInUse.remove(url)
        }
        return saved
    }

    /// Forgets a temp folder once it has been deleted or committed. One left
    /// behind on a drive that was unplugged stays listed, for a later launch.
    func clearPendingCleanup(_ folder: URL, isLeftBehind: Bool = false) {
        let url = StemPath.folderURL(folder)
        temporaryDirectoriesInUse.remove(url)
        guard pendingCleanup.contains(url.path) else { return }
        guard !isLeftBehind else {
            foldersLeftBehind.insert(url.path)
            return
        }
        foldersLeftBehind.remove(url.path)
        pendingCleanup.removeAll { $0 == url.path }
        persist()
    }

    /// Returns once every identity read started so far has been applied and
    /// every write scheduled so far is on disk.
    func waitUntilSettled() async {
        if identityReadsInFlight > 0 {
            await withCheckedContinuation { settleWaiters.append($0) }
        }
        await store.flush()
    }

    // MARK: - Helpers

    private var canStartAttempt: Bool {
        isLoaded && isActive && currentAttempt == nil && dependencies.isModelReady()
    }

    /// An attempt could start, and nothing holds it back. The pause reasons
    /// are the runner's, set inside the transition that closes the recorder's
    /// gate, so once a take has started no job's file is opened.
    private var mayReadTakes: Bool { canStartAttempt && pauseReasons.isEmpty }

    /// Waiting, with its identity confirmed.
    private static func isRunnable(_ job: StemJob) -> Bool {
        job.phase == .queued && job.identity != nil
    }

    /// The job that runs next, or is running.
    private var headJobID: UUID? {
        currentAttempt?.jobID ?? jobs.first(where: { $0.phase == .queued && !awayJobIDs.contains($0.id) })?.id
    }

    private var snapshot: StemQueueFile {
        StemQueueFile(jobs: jobs, pendingCleanup: pendingCleanup, lastOutcome: lastOutcome)
    }

    /// Hands the current state to the store's writer. Nothing is written
    /// before the file has been read (it would be overwritten unread) or
    /// when the file belongs to a newer version.
    private func persist() {
        guard hasReadFile, !isLockedByNewerVersion else { return }
        hasUnreadJobs = false
        store.scheduleSave(snapshot)
    }

    /// Keeps what changes from now on out of `queue.json` until
    /// `releaseWrites()`. In memory, and on screen, it changes at once.
    func holdWrites() { store.holdWrites() }
    func releaseWrites() { store.releaseWrites() }

    /// Blocks until what has changed so far is in `queue.json`, for `limit` at
    /// most. For the end of the app, and nothing else.
    func waitForWrites(atMost limit: TimeInterval) { store.waitForWrites(atMost: limit) }

    private func resumeSettleWaitersIfIdle() {
        guard identityReadsInFlight == 0, !settleWaiters.isEmpty else { return }
        let waiters = settleWaiters
        settleWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Ends a job as failed: kept for the newest take's "Try again",
    /// otherwise dropped.
    ///
    /// - Parameter reason: for the support report, if the failure's own token
    ///   says too little.
    private func settle(_ index: Int, as phase: StemJob.Phase, reason: String? = nil, now: Date) {
        if case .failed(let failure) = phase {
            lastOutcome = StemLastOutcome(.failed, reason: reason ?? failure.logToken, date: now)
        }
        if index == jobs.indices.last {
            jobs[index].phase = phase
        } else {
            jobs.remove(at: index)
        }
    }

    /// A job that used up its attempts before this one could start (the
    /// earlier ones crashed the app, say).
    private func exhaust(_ job: StemJob) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        settle(index, as: .failed(.engine), now: dependencies.now())
        persist()
        StemsLogEvent.fail.log(["job": StemsLogEvent.id(job.id), "reason": StemsFailure.engine.logToken])
    }

    private func drop(_ job: StemJob, verdict: StemsEligibility.AttemptVerdict) {
        jobs.removeAll { $0.id == job.id }
        recordDrop(job, verdict: verdict)
        persist()
    }

    private func takeCurrentAttempt() -> StemAttempt? {
        defer {
            currentAttempt = nil
            currentFraction = 0
        }
        return currentAttempt
    }

    private func removeUnfinishedJobs(reason: String) {
        guard currentAttempt != nil || !unfinishedJobs.isEmpty || hasUnreadJobs else { return }
        let attempt = takeCurrentAttempt()
        let cancelled = Self.takeUnfinished(from: &jobs).filter { $0.phase == .queued }
        if !cancelled.isEmpty {
            lastOutcome = StemLastOutcome(.cancelled, reason: reason, date: dependencies.now())
        }
        persist()
        for job in cancelled { logCancel(job, reason: reason) }
        if let attempt { runner?.cancelAttempt(attempt) }
    }

    private func enforceCapacity() {
        while jobs.count > StemsPolicy.maximumJobs,
              let index = jobs.firstIndex(where: { $0.phase == .queued && $0.id != currentAttempt?.jobID }) {
            let job = jobs.remove(at: index)
            lastOutcome = StemLastOutcome(.cancelled, reason: "limit", date: dependencies.now())
            logCancel(job, reason: "limit")
        }
    }

    private func recordDrop(_ job: StemJob, verdict: StemsEligibility.AttemptVerdict) {
        let now = dependencies.now()
        switch verdict {
        case .eligible:
            return
        case .moved:
            lastOutcome = StemLastOutcome(.cancelled, reason: "moved", date: now)
            logCancel(job, reason: "moved")
        case .recovered:
            lastOutcome = StemLastOutcome(.skipped, reason: "recovered", date: now)
            StemsLogEvent.skip.log(["job": StemsLogEvent.id(job.id), "reason": "recovered"])
        case .ownedBySession, .unfinalized:
            lastOutcome = StemLastOutcome(.skipped, reason: "ineligible", date: now)
            StemsLogEvent.skip.log(["job": StemsLogEvent.id(job.id), "reason": "ineligible"])
        }
    }

    private func logRefusal(_ verdict: StemsEligibility.EnqueueVerdict) {
        switch verdict {
        case .eligible, .stemsOff:
            // Off is the user's choice, not news; nothing is logged per take.
            return
        case .tooShort:
            StemsLogEvent.skip.log(["reason": "short"])
        case .modelNotInstalled, .microphone:
            StemsLogEvent.skip.log(["reason": "ineligible"])
        case .unidentified:
            StemsLogEvent.skip.log(["reason": "unidentified"])
        }
    }

    private func logCancel(_ job: StemJob, reason: String) {
        StemsLogEvent.cancel.log(["job": StemsLogEvent.id(job.id), "reason": reason])
    }

    /// Whole seconds for the log, without trapping on a value `Int` can't hold.
    private static func wholeSeconds(_ duration: TimeInterval) -> String {
        guard duration.isFinite, duration >= 0 else { return "0" }
        return String(Int(min(duration, 1e9)))
    }
}

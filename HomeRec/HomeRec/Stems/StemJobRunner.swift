//
//  StemJobRunner.swift
//  HomeRec
//
//  Runs the stems queue's jobs, one attempt at a time, and gets out of the
//  way of everything that matters more: a take, a quit, an update.
//
//  The promise is "never risk the take". How it is kept:
//
//  · The gate is the recorder's own. An attempt may run only while
//    `RecorderViewModel.allowsProcessTermination` is true, the predicate quit
//    and the Sparkle gate already key off. Not `isRecording`, which would let
//    an attempt run through `.starting` and `.stopping`, the moments a take's
//    file is created and finalized.
//  · The pause is synchronous. The runner subscribes to
//    `allowsProcessTerminationPublisher` with no `receive(on:)`. `@Published`
//    emits on the main actor inside the transition, so the attempt's task is
//    cancelled before `.starting` has finished being applied, before the
//    controller is even asked to create the file. The take never awaits
//    anything here; the in-flight unit of work (at most one model prediction)
//    winds down on its own, its output is discarded, and the engine's memory
//    is released when the attempt's task returns.
//  · One attempt at a time. A single driver task starts attempts and awaits
//    each attempt's task to its return, not merely its cancellation, before
//    it looks for the next job. Two engines resident at once is what an 8 GB
//    Mac can't afford.
//  · Quit and updates never wait for stems. Termination and the update gate
//    read nothing from here. At `willTerminate` the runner cancels
//    synchronously, starts nothing more and deletes nothing; the job is still
//    in `queue.json` and its temporary folder is already listed for the next
//    launch's sweep. The one thing waited for, for `Policy.quitSaveLimit` at
//    most, is the write that says the quit wasn't the job's fault. Sparkle
//    ends the app through `NSApp.terminate`, so an update takes the same path.
//  · Commit is a main-actor decision. The performer only ever fills a hidden
//    temporary folder. The runner re-checks on the main actor (the attempt is
//    still the queue's, Stems is on, the take's identity is unchanged, the
//    gate is open) and renames in the same turn, so a cancel and a commit
//    cannot interleave. If the only failed check is the gate (a take started
//    after the stems were finished), the finished folder is kept and
//    committed when the gate reopens; any other failed check discards it.
//  · The rename is the one file-system call made on the main actor, so it
//    is made only when the volume has just proved fast: the identity read
//    that precedes it must have answered within
//    `Policy.commitReadLimit`. A slower answer, or none at all (a hung SMB
//    share), holds the finished folder exactly as a closed gate does and
//    asks again later. Only a missing or changed take discards it, so a slow
//    volume never sends the job back through the engine. The holding is
//    bounded: after `Policy.maximumSlowCommitReads` slow reads the job fails
//    with `writeFailed`, counted, and waits for the user's "Try again".
//  · The Mac stays awake for an attempt, on mains power and while it gets
//    anywhere (`StemsSleepBlock`): idle sleep would end it, and the next one
//    starts from zero. The block goes in the same turn in which an attempt is
//    asked to stop. Stems that are finished and wait for their name don't
//    keep the Mac awake.
//
//  Why the rename is not moved off the main actor behind a "committing"
//  latch: a rename in flight can't be called back, so a take starting during
//  it would either wait for it (forbidden) or record while it lands on the
//  take's own volume, after the gate closed. The fast-read rule keeps the
//  commit inside the gate.
//
//  When to resume is not decided here. `StemsRunPolicy` owns every duration:
//  the runner asks it what is owed at launch and after a take, and
//  `StemsMachineStatePolicy` reports machine reasons (heat, memory, power,
//  sleep) until their own holds have passed.
//
//  Pause cancels and resume restarts from zero: the same path as quit, Stems
//  off and the ✕, so one mechanism is tested many ways, and nothing stays
//  resident while a take records. A pause costs the job nothing, unless memory
//  pressure alone caused it (see `StemsPolicy.maximumAttempts`).
//
//  Threading: main actor, like the queue it drives. The only work done here is
//  bookkeeping; file reads and deletes run on GCD utility threads through
//  `StemsBackgroundIO`, separation and writing run in the performer. The
//  driver and every attempt run at `.utility`, the engine's own priority, and
//  nothing at a higher priority ever awaits them, so a take's main-thread
//  work never lends them its priority (awaiting a task's value escalates it,
//  and the engine's queue with it).
//

import AppKit
import Combine
import os

@MainActor
final class StemJobRunner: StemJobRunning {

    // MARK: - Configuration

    struct Policy {
        /// The wait after a take ends before an attempt may start, when
        /// `Dependencies.resumeDelay` supplies none. Zero: `StemsRunPolicy`
        /// owns every duration, and a second one here could only disagree
        /// with it.
        var resumeDelayAfterTake: TimeInterval = 0
        /// The same, for the wait after launch.
        var resumeDelayAtLaunch: TimeInterval = 0
        var progressInterval: TimeInterval = 0.25
        var progressStep: Double = 0.01
        /// The wait before retrying a job whose attempt failed in a way worth
        /// another try, so a failure that repeats at once (a model that keeps
        /// producing non-finite output) can't spin the engine back to back.
        /// Never shorter than the resume delay after a take.
        var retryBackoff: TimeInterval = 30
        /// How fast the identity read before a commit must answer for the
        /// rename to run on the main actor in the same turn. A volume that
        /// takes longer to answer a `stat` could take as long per rename.
        var commitReadLimit: TimeInterval = 0.25
        /// The wait before asking a slow volume again while finished stems
        /// are held for it.
        var slowCommitRetryDelay: TimeInterval = 30
        /// Slow or unanswered reads before held stems are given up as a
        /// counted `writeFailed`. With the identity timeout this holds them
        /// for a few minutes, longer than a network blip, never forever.
        var maximumSlowCommitReads = 5
        /// How long after a failure on an external drive to ask whether it has
        /// gone. When one is pulled out, its files stop answering before macOS
        /// takes it off the list.
        var unplugNoticeDelay: TimeInterval = 2
        /// How long `queue.json` may wait for committed stems to be on their
        /// disk. Everything in them was flushed before, so this is only for a
        /// volume that stops answering.
        var commitFlushLimit: TimeInterval = 10
        /// How long a quit may wait for `queue.json` to say that it gave the
        /// attempt back. Normally about 10 ms; this is only for a disk that is
        /// slow or stops answering.
        var quitSaveLimit: TimeInterval = 0.5
        /// How long an attempt may go without progress before the Mac may fall
        /// asleep again. The longest quiet stretch of a healthy one, loading
        /// the model or putting long stems on a slow drive, is far shorter.
        var sleepBlockPatience: TimeInterval = 600
    }

    /// When a resume delay is owed.
    nonisolated enum ResumeMoment: Sendable {
        case launch
        case takeEnded
    }

    /// Everything the runner touches outside the queue, injected so every
    /// rule can be driven from a test.
    struct Dependencies {
        /// The engine for the installed model, or nil while there is none.
        var engine: @MainActor () -> (any SeparationEngine)?
        var performer: any StemAttemptPerforming
        /// Reads the mix's length and format. Called on a GCD thread, and
        /// given up on after `fileSystem.identityTimeout`.
        var readMix: @Sendable (URL) -> StemMixInfo? = { StemMixInfo.read($0) }
        /// Free bytes on the volume holding the mix, or nil if unknown, for
        /// the check before every attempt. Called on a GCD thread, and given
        /// up on after `fileSystem.identityTimeout`.
        var availableBytes: @Sendable (URL) -> Int64? = { DiskSpace.availableBytes(at: $0) }
        /// For the identity re-read before a commit, and the timeout of every
        /// read of the take. Off the main actor.
        var fileSystem: StemQueueFileSystem = .live
        /// Called on a GCD thread.
        var createTemporaryDirectory: @Sendable (StemLayout) throws -> Void = { try $0.createTemporaryDirectory() }
        /// Called on a GCD thread. Must refuse anything that is not exactly a
        /// temporary folder name, as `StemLayout` does.
        var discardTemporaryDirectory: @Sendable (URL) -> Void = { StemLayout.discardTemporaryDirectory(at: $0) }
        /// The rename, on the main actor, in the same turn as the last
        /// re-checks. Only ever called right after an off-main identity read
        /// of the take answered within `Policy.commitReadLimit`, so the
        /// volume is known to respond quickly.
        var commit: @MainActor (PreparedStems) throws -> URL = { try StemLayout.commit($0) }
        /// Puts that rename on the disk, given the folder it was made in.
        /// Called on a GCD thread.
        var flushSaveFolder: @Sendable (URL) throws -> Void = { try StemWriter.flush($0, full: true) }
        var clock: any PollClock = SystemPollClock()
        /// Seconds on a monotonic clock, for latency and duration fields and
        /// for the resume delay's deadline. The machine-state policy must be
        /// given the same one.
        var uptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        /// Where `NSApplication.willTerminateNotification` is observed.
        var notificationCenter: NotificationCenter = .default
        /// Holds off App Nap while an attempt runs; returns the matching end.
        var beginActivity: @MainActor () -> (@MainActor () -> Void) = { StemJobRunner.beginAppNapActivity() }
        /// Blocks idle sleep; returns the matching end. When is for
        /// `StemsSleepBlock` to say.
        var blockIdleSleep: @MainActor () -> (@MainActor () -> Void) = { StemJobRunner.beginIdleSleepBlock() }
        var policy = Policy()
        /// The resume delay owed at each moment, read when it is owed:
        /// `StemsRunPolicy.resumeDelay(at:)` in the app. Nil uses `policy`'s.
        var resumeDelay: (@MainActor (ResumeMoment) -> TimeInterval)?
    }

    // MARK: - State

    private let queue: StemJobQueue
    private let dependencies: Dependencies
    private let signposter = OSSignposter(logger: Log.stems)

    private var gateCancellable: AnyCancellable?
    private var terminationObserver: (any NSObjectProtocol)?
    private var driver: Task<Void, Never>?

    /// Mirrors `allowsProcessTermination`. Closed until the gate's first value.
    private(set) var isRecordingGateOpen = false
    private var hasSeenGate = false
    /// Set by the machine-state policy; never contains `.recording`.
    private(set) var machinePauseReasons: Set<StemsPauseReason> = []
    private(set) var isTerminating = false
    /// Unknown until the machine-state policy has said.
    private(set) var powerSource = RuntimeConditions.PowerSource.unknown

    /// The uptime before which no attempt may start: the latest of every
    /// launch delay, resume delay and retry backoff owed so far.
    ///
    /// A deadline, not a duration to wait once everything else is clear. The
    /// time a machine hold or the previous attempt's wind-down takes counts
    /// towards it, so delays that overlap end with the longest of them and
    /// are never served one after the other.
    private var noAttemptBefore: TimeInterval = 0
    private var resumeDelayTask: Task<Void, any Error>?

    private var running: RunningAttempt?
    private var held: HeldStems?
    /// The attempt that returned last, until the next one starts: a gain it
    /// reported whose hop lands after it returned is still kept.
    private var lastEnded: EndedAttempt?
    /// The job whose attempt a pause interrupted, for the `stems.resume` line.
    private var interruptedJobID: UUID?
    /// The last attempt got no answer from the take's volume in time.
    private var waitsForWakeAfterAttempt = false

    private var wakeContinuations: [CheckedContinuation<Void, Never>] = []
    private var wakePending = false

    // Observation for tests and diagnostics.
    private(set) var attemptsStarted = 0
    private(set) var liveAttempts = 0
    private(set) var maxConcurrentAttempts = 0
    var discardsInFlight: Int { foldersBeingDiscarded.count }
    private var foldersBeingDiscarded: [String] = []
    /// Stems whose rename is still being flushed.
    private var foldersBeingFlushed: [String] = []
    private var ejectWaiters: [(volume: String, continuation: CheckedContinuation<Void, Never>)] = []
    /// From the last gate-close or machine pause to the interrupted
    /// attempt's return. What the `StemsPause` signpost measures.
    private(set) var lastPauseLatency: TimeInterval?

    /// The attempt in progress (engine work or waiting to commit).
    var currentAttempt: StemAttempt? { running?.attempt ?? held?.attempt }
    /// Whether the running attempt's task has been asked to stop. Nil when no
    /// attempt is running.
    var isCurrentAttemptCancelled: Bool? { running?.task?.isCancelled }
    /// The furthest the running attempt has come, and what counts as progress
    /// for keeping the Mac awake. Finer than what the queue is told.
    var furthestProgress: Double? { running?.sleepBlock.furthest }
    /// True while finished stems wait for the gate to reopen, or for a slow
    /// volume to answer.
    var isHoldingFinishedStems: Bool { held != nil }
    /// Waiters suspended in `waitForWake()`.
    var wakeWaiterCount: Int { wakeContinuations.count }

    init(queue: StemJobQueue, dependencies: Dependencies) {
        self.queue = queue
        self.dependencies = dependencies
        oweDelay(resumeDelay(at: .launch))
        queue.runner = self
        terminationObserver = dependencies.notificationCenter.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            // AppKit posts it on the main thread, synchronously, before exit.
            MainActor.assumeIsolated { self?.applicationWillTerminate() }
        }
    }

    // MARK: - Wiring

    /// Subscribes to the recorder's termination gate. Pass
    /// `RecorderViewModel.allowsProcessTerminationPublisher` as it is: no
    /// `receive(on:)`, which would move the cancel out of the transition and
    /// let it land after the take had started.
    func bind(recordingGate: AnyPublisher<Bool, Never>) {
        gateCancellable = recordingGate.sink { [weak self] isOpen in
            MainActor.assumeIsolated { self?.recordingGateChanged(isOpen) }
        }
    }

    /// Starts the driver. Call once, after `bind`.
    ///
    /// At `.utility`, never inherited: called from the main thread, a plain
    /// `Task` would run at `.userInitiated`, and so would every attempt it
    /// awaits, pulling the engine's utility queue up beside a live take.
    ///
    /// The driver holds the runner strongly until `willTerminate`, on
    /// purpose: the runner is an app-lifetime object, and a driver that could
    /// lose its runner mid-attempt would leave the engine's run and the
    /// queue's attempt with no one to end them. Quit (or a test's tear-down,
    /// which posts the same notification) is what ends it.
    func start() {
        guard driver == nil, !isTerminating else { return }
        driver = Task(priority: .utility) { await self.drive() }
    }

    /// Every machine condition that holds separation back right now (battery,
    /// thermal state, memory pressure, Low Power Mode, sleep).
    ///
    /// The seam for `StemsMachineStatePolicy`, which owns its own timing: it
    /// sets a reason when it trips and clears it only once its hold has
    /// passed, so the runner adds no delay of its own for these. Adding a
    /// reason pauses exactly like a take does. `.recording` is ignored here;
    /// it belongs to the recorder's gate.
    func setMachinePauseReasons(_ reasons: Set<StemsPauseReason>) {
        let reasons = reasons.subtracting([.recording])
        let added = reasons.subtracting(machinePauseReasons)
        machinePauseReasons = reasons
        publishPauseReasons()
        if added.isEmpty { wake() } else { pause(because: added) }
    }

    /// Where the Mac draws its power from, which may change during an attempt.
    /// For whether an attempt keeps the Mac awake, and nothing else: a battery
    /// pauses separation through `setMachinePauseReasons(_:)`.
    func setPowerSource(_ source: RuntimeConditions.PowerSource) {
        powerSource = source
        running?.sleepBlock.setMayBlock(StemsRunPolicy.keepsMacAwake(on: source))
    }

    // MARK: - StemJobRunning

    func jobsDidBecomeRunnable() {
        wake()
    }

    /// The queue dropped the job (✕, Stems off, model gone). It has already
    /// forgotten the attempt, so whatever the attempt produces is discarded.
    func cancelAttempt(_ attempt: StemAttempt) {
        if let running, running.attempt == attempt {
            if running.cancelReason != .terminate { running.cancelReason = .jobGone }
            running.sleepBlock.finish()
            running.task?.cancel()
        }
        wake()
    }

    // MARK: - Drives that go away

    /// Stops an attempt whose take is on `volume`, which macOS is about to
    /// unmount or has just lost. The job waits for the drive to come back.
    func stopUsing(volume: String) {
        if let running, StemPath.isPath(running.takePath, onVolume: volume) {
            cancel(running, because: .driveLeaving)
        }
        wake()
    }

    /// Returns once nothing of the runner's is open on `volume` and no
    /// temporary folder is still being deleted from it.
    func waitUntilUnused(volume: String) async {
        guard isUsing(volume: volume) else { return }
        await withCheckedContinuation { ejectWaiters.append((volume, $0)) }
    }

    private func isUsing(volume: String) -> Bool {
        let paths = foldersBeingDiscarded + foldersBeingFlushed + [running?.takePath, held?.takePath].compactMap { $0 }
        return paths.contains { StemPath.isPath($0, onVolume: volume) }
    }

    private func resumeEjectWaiters() {
        let ready = ejectWaiters.filter { !isUsing(volume: $0.volume) }
        ejectWaiters.removeAll { !isUsing(volume: $0.volume) }
        ready.forEach { $0.continuation.resume() }
    }

    // MARK: - Quit

    /// `NSApplication.willTerminateNotification`. Synchronous by design: the
    /// process ends as soon as this returns, and nothing here may hold it for
    /// long.
    ///
    /// Cancels the attempt and starts nothing more. Deletes nothing: the
    /// temporary folder is already listed, and the next launch sweeps it.
    ///
    /// Gives the attempt back to the queue, so that a quit never counts against
    /// the job, and waits until that is on disk. The process ends sooner than
    /// the write takes, and an attempt that `queue.json` still counts can't be
    /// told from one that crashed the app: three quits would fail the job. If
    /// the disk doesn't answer in time, this one quit counts.
    func applicationWillTerminate() {
        guard !isTerminating else { return }
        isTerminating = true
        resumeDelayTask?.cancel()
        if let running {
            running.cancelReason = .terminate
            running.sleepBlock.finish()
            running.task?.cancel()
            StemsLogEvent.cancel.log(["job": StemsLogEvent.id(running.attempt.jobID), "reason": "quit"])
            queue.finishAttempt(running.attempt, with: .interrupted)
        }
        if let held {
            StemsLogEvent.cancel.log(["job": StemsLogEvent.id(held.attempt.jobID), "reason": "quit"])
            queue.finishAttempt(held.attempt, with: .interrupted)
        }
        // Writes held for stems that are being flushed are released on the main
        // actor, so never during this. Nothing is lost: an attempt begun since
        // isn't on disk either, and the next launch looks for those stems.
        if foldersBeingFlushed.isEmpty { queue.waitForWrites(atMost: dependencies.policy.quitSaveLimit) }
        wake()
    }

    // MARK: - Pause

    private func recordingGateChanged(_ isOpen: Bool) {
        let wasOpen = isRecordingGateOpen
        isRecordingGateOpen = isOpen
        defer { hasSeenGate = true }
        guard isOpen != wasOpen || !hasSeenGate else { return }
        publishPauseReasons()
        if isOpen {
            // The first value is the launch state: the launch delay stands.
            if hasSeenGate { oweDelay(resumeDelay(at: .takeEnded)) }
            wake()
        } else {
            pause(because: [.recording])
        }
    }

    /// Runs inside the transition that closes the gate (or trips a machine
    /// reason): cancels synchronously, awaits nothing.
    private func pause(because reasons: Set<StemsPauseReason>) {
        guard let reason = StemsPauseReason.primary(of: reasons) else { return }
        resumeDelayTask?.cancel()
        guard let running else { return }
        if reasons != [.memoryPressure] { running.hasCauseBesidesMemory = true }
        cancel(running, because: .pause(reason))
    }

    /// The first reason stands. One that comes while the attempt is on its way
    /// out still counts for whether memory pressure was the only one.
    private func cancel(_ running: RunningAttempt, because reason: CancelReason) {
        if reason != .pause(.memoryPressure) { running.hasCauseBesidesMemory = true }
        guard running.cancelReason == nil else { return }
        running.cancelReason = reason
        running.pauseStartedAt = dependencies.uptime()
        running.pauseSignpost = signposter.beginInterval("StemsPause", id: running.signpostID)
        running.sleepBlock.finish()
        running.task?.cancel()
    }

    private func publishPauseReasons() {
        var reasons = machinePauseReasons
        if !isRecordingGateOpen { reasons.insert(.recording) }
        queue.setPauseReasons(reasons)
    }

    /// Everything but the resume delay and the job itself.
    private var mayRun: Bool {
        !isTerminating && isRecordingGateOpen && machinePauseReasons.isEmpty && queue.isActive
    }

    /// The supplied duration when there is one, else `policy`'s.
    private func resumeDelay(at moment: ResumeMoment) -> TimeInterval {
        if let supplied = dependencies.resumeDelay { return supplied(moment) }
        switch moment {
        case .launch: return dependencies.policy.resumeDelayAtLaunch
        case .takeEnded: return dependencies.policy.resumeDelayAfterTake
        }
    }

    /// The wait before a retry. Never shorter than the delay after a take.
    private var retryBackoff: TimeInterval {
        max(dependencies.policy.retryBackoff, resumeDelay(at: .takeEnded))
    }

    /// Holds the next attempt back for `delay` from now, or for as long as
    /// something else already does, whichever ends later: a take during a
    /// retry's backoff neither shortens nor restarts it.
    private func oweDelay(_ delay: TimeInterval) {
        noAttemptBefore = max(noAttemptBefore, dependencies.uptime() + delay)
    }

    /// What is left of the delay owed, or nil when none is. Less than a
    /// millisecond counts as none: it is rounding between two clocks.
    private var remainingDelay: TimeInterval? {
        let remaining = noAttemptBefore - dependencies.uptime()
        return remaining > 0.001 ? remaining : nil
    }

    // MARK: - Driver

    private func drive() async {
        while !isTerminating {
            guard await waitUntilMayStart() else { continue }
            guard let job = await queue.nextJobForAttempt() else {
                await waitForWake()
                continue
            }
            // The identity read suspended; the gate may have closed meanwhile.
            // Checked in the same turn as `beginAttempt` and the task's
            // creation, so no attempt can start after a close event.
            guard mayRun, remainingDelay == nil else { continue }
            guard let engine = dependencies.engine() else {
                await waitForWake()
                continue
            }
            guard let attempt = queue.beginAttempt(jobID: job.id) else { continue }
            await run(attempt, job: job, engine: engine)
            if waitsForWakeAfterAttempt {
                // The take's volume didn't answer: trying again at once would
                // only park another GCD thread on it. Any change of state
                // (a take, a retry, a pause clearing) tries again.
                waitsForWakeAfterAttempt = false
                await waitForWake()
            }
        }
        driver = nil
    }

    /// Waits for the run predicate and for any delay still owed.
    /// Returns false when the caller should re-check from the top.
    private func waitUntilMayStart() async -> Bool {
        guard !isTerminating else { return false }
        guard mayRun else {
            await waitForWake()
            return false
        }
        guard let delay = remainingDelay else { return true }
        let clock = dependencies.clock
        let sleep = Task { try await clock.sleep(for: delay) }
        resumeDelayTask = sleep
        // Whether it ran out or a pause cut it short, the deadline decides.
        _ = try? await sleep.value
        resumeDelayTask = nil
        return false
    }

    /// Suspends until the next `wake()`, or returns at once if one came
    /// while nobody waited. Every waiter is kept and woken: a second one can
    /// never replace, and so leak, the first. Only the driver waits in the
    /// app; internal so a test can add a second waiter.
    func waitForWake() async {
        if wakePending {
            wakePending = false
            return
        }
        await withCheckedContinuation { wakeContinuations.append($0) }
    }

    /// Waits for a wake, or for `delay` on the runner's clock, whichever
    /// comes first.
    private func waitForWake(orAfter delay: TimeInterval) async {
        let clock = dependencies.clock
        let timer = Task(priority: .utility) { [weak self] in
            guard (try? await clock.sleep(for: delay)) != nil, !Task.isCancelled else { return }
            self?.wake()
        }
        await waitForWake()
        timer.cancel()
    }

    private func wake() {
        guard !wakeContinuations.isEmpty else {
            wakePending = true
            return
        }
        let waiters = wakeContinuations
        wakeContinuations.removeAll()
        waiters.forEach { $0.resume() }
    }

    // MARK: - One attempt

    private enum CancelReason: Equatable {
        case pause(StemsPauseReason)
        /// The take's drive is being ejected, or has gone.
        case driveLeaving
        /// The queue no longer has the job.
        case jobGone
        case terminate

        /// How the log names it, for the reasons after which the job waits.
        var logToken: StemsLogEvent.PauseToken? {
            switch self {
            case .pause(let reason): reason.logToken
            case .driveLeaving: .eject
            case .jobGone, .terminate: nil
            }
        }
    }

    private final class RunningAttempt {
        let attempt: StemAttempt
        let takePath: String
        let model: SeparationModelID
        let startedAt: TimeInterval
        let signpostID: OSSignpostID
        var task: Task<AttemptEnd, Never>?
        var cancelReason: CancelReason?
        /// A take, a drive or another machine state asked it to stop too, or
        /// its drive has gone.
        var hasCauseBesidesMemory = false
        var stoppedByMemoryAlone: Bool {
            cancelReason == .pause(.memoryPressure) && !hasCauseBesidesMemory
        }
        var pauseStartedAt: TimeInterval?
        var pauseSignpost: OSSignpostIntervalState?
        var throttle: StemProgressThrottle
        let sleepBlock: StemsSleepBlock

        init(attempt: StemAttempt, takePath: String, model: SeparationModelID, startedAt: TimeInterval, signpostID: OSSignpostID, throttle: StemProgressThrottle, sleepBlock: StemsSleepBlock) {
            self.attempt = attempt
            self.takePath = takePath
            self.model = model
            self.startedAt = startedAt
            self.signpostID = signpostID
            self.throttle = throttle
            self.sleepBlock = sleepBlock
        }
    }

    private struct HeldStems {
        let attempt: StemAttempt
        let takePath: String
    }

    private struct EndedAttempt {
        let attempt: StemAttempt
        let model: SeparationModelID
        /// False when the job went away or the app is quitting.
        let keepsGain: Bool
    }

    private nonisolated enum EarlierStems: Sendable { case found(URL), none, timedOut }

    private nonisolated enum AttemptEnd: Sendable {
        case ended(StemAttemptResult, reason: String)
        case prepared(StemAttemptOutput, mixDuration: TimeInterval)
        /// The take's volume didn't answer a read (the mix's, or its free
        /// space) within the identity timeout. Nothing is known about the
        /// take or the disk, so the job is neither failed nor skipped.
        case volumeTimedOut
    }

    private func run(_ attempt: StemAttempt, job: StemJob, engine: any SeparationEngine) async {
        let policy = dependencies.policy
        let context = RunningAttempt(
            attempt: attempt,
            takePath: job.takePath,
            model: engine.model,
            startedAt: dependencies.uptime(),
            signpostID: signposter.makeSignpostID(),
            throttle: StemProgressThrottle(minimumInterval: policy.progressInterval, minimumStep: policy.progressStep),
            sleepBlock: StemsSleepBlock(
                mayBlock: StemsRunPolicy.keepsMacAwake(on: powerSource),
                patience: policy.sleepBlockPatience,
                clock: dependencies.clock,
                uptime: dependencies.uptime,
                begin: dependencies.blockIdleSleep
            )
        )
        let knownGain = queue.outputGain(forJob: job.id, model: engine.model)
        defer { resumeEjectWaiters() }
        running = context
        lastEnded = nil
        attemptsStarted += 1
        liveAttempts += 1
        maxConcurrentAttempts = max(maxConcurrentAttempts, liveAttempts)
        let endActivity = dependencies.beginActivity()
        let attemptSignpost = signposter.beginInterval("StemsAttempt", id: context.signpostID)
        if interruptedJobID == job.id {
            StemsLogEvent.resume.log(["job": StemsLogEvent.id(job.id)])
        }
        interruptedJobID = nil
        StemsLogEvent.start.log(["job": StemsLogEvent.id(job.id), "model": engine.model.description])

        // Created in the same turn as `running`, so a pause can always reach it.
        // `.utility` like the driver awaiting it, so the await escalates nothing.
        let task = Task(priority: .utility) { [weak self] () -> AttemptEnd in
            guard let self else { return .ended(.interrupted, reason: "") }
            let end = await self.perform(context, job: job, engine: engine, knownGain: knownGain)
            return await self.forgivingLostDrive(end, job: job, context: context)
        }
        context.task = task
        let end = await task.value

        // The task has returned: the engine is idle and its memory released.
        liveAttempts -= 1
        endActivity()
        context.sleepBlock.finish()
        signposter.endInterval("StemsAttempt", attemptSignpost)
        running = nil
        let gainDropped = context.cancelReason == .jobGone || context.cancelReason == .terminate
        lastEnded = EndedAttempt(attempt: attempt, model: context.model, keepsGain: !gainDropped)
        if let token = context.cancelReason?.logToken, let pausedAt = context.pauseStartedAt {
            let latency = dependencies.uptime() - pausedAt
            lastPauseLatency = latency
            if let state = context.pauseSignpost { signposter.endInterval("StemsPause", state) }
            interruptedJobID = job.id
            StemsLogEvent.pause.log([
                "job": StemsLogEvent.id(job.id),
                "reason": token.rawValue,
                "latency_ms": String(Int((max(latency, 0) * 1000).rounded()))
            ])
        }

        switch end {
        case .ended(.interrupted, _) where context.stoppedByMemoryAlone:
            let result = StemAttemptResult.stoppedByMemoryPressure
            finish(attempt, with: result, reason: StemAttemptEnding.reason(for: result))
        case .ended(let result, let reason):
            // Found from before the app ended, so perhaps never flushed.
            if case .done(let folder) = result { flushCommit(of: folder) }
            finish(attempt, with: result, reason: reason)
        case .volumeTimedOut:
            finish(attempt, with: .interrupted, reason: "")
            waitsForWakeAfterAttempt = context.cancelReason == nil
        case .prepared(let output, let mixDuration):
            switch context.cancelReason {
            case .some(.jobGone):
                discard(output.prepared.temporaryDirectory)
            case .some(.terminate):
                return
            case .some(.pause), .some(.driveLeaving), .none:
                // Finished work is never thrown away because a take started:
                // the commit holds it until the gate reopens. It does not
                // hold it on a drive that is leaving.
                await commitOrHold(output, attempt: attempt, job: job, context: context, mixDuration: mixDuration)
            }
        }
    }

    /// The attempt's own work. Runs in the attempt's task; every suspension
    /// is followed by a cancellation check, so a pause that lands during
    /// preparation starts no unit of work at all.
    private func perform(
        _ context: RunningAttempt,
        job: StemJob,
        engine: any SeparationEngine,
        knownGain: Float?
    ) async -> AttemptEnd {
        let interrupted = AttemptEnd.ended(.interrupted, reason: "")
        guard let format = job.format, let identity = job.identity else {
            return .ended(.skipped(.ineligible), reason: StemSkipReason.ineligible.rawValue)
        }
        let url = job.takeURL
        let mix = await StemMixInfo.read(url, timeout: dependencies.fileSystem.identityTimeout,
                                         using: dependencies.readMix)
        guard !Task.isCancelled else { return interrupted }
        let info: StemMixInfo
        switch mix {
        case .timedOut:
            // A slow volume says nothing about the take: never a skip, which
            // would drop the job for good.
            return .volumeTimedOut
        case .unreadable:
            return .ended(.skipped(.ineligible), reason: StemSkipReason.ineligible.rawValue)
        case .found(let found):
            info = found
        }
        guard info.frameCount > 0, info.sampleRate > 0, info.channelCount > 0 else {
            return .ended(.skipped(.ineligible), reason: StemSkipReason.ineligible.rawValue)
        }
        guard StemsPolicy.isLongEnough(info.duration) else {
            return .ended(.skipped(.short), reason: StemSkipReason.short.rawValue)
        }
        guard let layout = try? StemLayout.plan(forMix: url, stems: engine.stems, format: format) else {
            return .ended(.skipped(.ineligible), reason: StemSkipReason.ineligible.rawValue)
        }
        // Known from the mix's length alone, so decided before any I/O: a take
        // whose stems can't fit their format is skipped, not failed.
        guard !StemWriter.exceedsSizeLimit(frameCount: info.frameCount, channelCount: info.channelCount,
                                           format: layout.fileFormat) else {
            return .ended(.skipped(.ineligible), reason: StemSkipReason.ineligible.rawValue)
        }

        // An attempt was begun and never ended: the app may have gone after
        // its stems got their name and before `queue.json` said so. Before
        // the space check, because those stems may be what filled the disk.
        if job.attempts > 0 {
            let earlier: EarlierStems = await StemsBackgroundIO.run(
                timeout: dependencies.fileSystem.identityTimeout, orElse: .timedOut
            ) {
                layout.existingCommittedFolder(mixFrameCount: info.frameCount, sampleRate: info.sampleRate)
                    .map(EarlierStems.found) ?? .none
            }
            guard !Task.isCancelled else { return interrupted }
            switch earlier {
            case .found(let folder): return .ended(.done(folder: folder), reason: "")
            case .timedOut: return .volumeTimedOut
            case .none: break
            }
        }

        // Asked on every attempt, so a restart after a pause asks again.
        // Before the cleanup entry, the folder and the model: a take that
        // doesn't fit costs nothing. It ends the job as failed, and only the
        // user's "Try again" asks once more; retrying by itself would ask
        // and refuse forever on a full disk.
        let required = layout.estimatedBytes(frames: info.frameCount, channelCount: info.channelCount)
        let space = await StemsDiskPreflight.check(
            mix: url,
            requiredBytes: required,
            jobID: job.id,
            timeout: dependencies.fileSystem.identityTimeout,
            availableBytes: dependencies.availableBytes
        )
        guard !Task.isCancelled else { return interrupted }
        switch space {
        case .fits:
            break
        case .insufficientSpace:
            let failure = StemsFailure.insufficientSpace(requiredBytes: required)
            return .ended(.failed(failure), reason: failure.logToken)
        case .timedOut:
            return .volumeTimedOut
        }

        // Write-ahead: recorded on disk before the folder exists.
        guard await queue.recordPendingCleanup(layout.temporaryDirectory) else {
            return .ended(.failed(.writeFailed), reason: StemsFailure.writeFailed.logToken)
        }
        let folder = layout.temporaryDirectory
        guard !Task.isCancelled else {
            queue.clearPendingCleanup(folder)
            return interrupted
        }
        let create = dependencies.createTemporaryDirectory
        let created = await StemsBackgroundIO.run { (try? create(layout)) != nil }
        guard created else {
            discard(folder)
            return .ended(.failed(.writeFailed), reason: StemsFailure.writeFailed.logToken)
        }
        guard !Task.isCancelled else {
            discard(folder)
            return interrupted
        }

        var request = SeparationRequest(
            mixURL: url,
            frameCount: info.frameCount,
            sampleRate: info.sampleRate,
            channelCount: info.channelCount
        )
        request.outputGain = knownGain ?? 1
        request.mixIdentity = identity
        let work = StemAttemptWork(jobID: job.id, engine: engine, request: request, layout: layout, knownGain: knownGain)
        let attempt = context.attempt
        let report: @Sendable (StemAttemptReport) -> Void = { [weak self] report in
            Task(priority: .utility) { @MainActor in self?.apply(report, from: attempt) }
        }

        do {
            let output = try await dependencies.performer.perform(work, report: report)
            guard output.prepared.layout == layout else {
                discard(folder)
                return .ended(.failed(.writeFailed), reason: StemsFailure.writeFailed.logToken)
            }
            return .prepared(output, mixDuration: info.duration)
        } catch {
            discard(folder)
            // A paused job never looks like a failed one, whatever the
            // performer threw on its way out.
            if context.cancelReason != nil || Task.isCancelled { return interrupted }
            let (result, reason) = StemAttemptEnding.classify(error)
            return .ended(result, reason: reason)
        }
    }

    /// A failure on a drive that has gone says nothing about the take or its
    /// stems: the job waits, and the attempt doesn't count.
    ///
    /// Only for one that has really gone. A drive that is here and fails would
    /// otherwise be tried for ever.
    private func forgivingLostDrive(_ end: AttemptEnd, job: StemJob, context: RunningAttempt) async -> AttemptEnd {
        guard case .ended(let result, _) = end else { return end }
        if case .done = result { return end }
        let interrupted = AttemptEnd.ended(.interrupted, reason: "")
        let fileSystem = dependencies.fileSystem
        let path = job.takePath
        // The drive can be gone before its notification arrives. Only a
        // memory-only interruption could still cost the job an attempt.
        if result == .interrupted {
            if context.stoppedByMemoryAlone, fileSystem.isOnExternalDrive(path),
               await StemsBackgroundIO.run({ fileSystem.isUnplugged(path) }) {
                context.hasCauseBesidesMemory = true
            }
            return end
        }
        if await StemsBackgroundIO.run({ fileSystem.isUnplugged(path) }) {
            context.hasCauseBesidesMemory = true
            return interrupted
        }
        guard fileSystem.isOnExternalDrive(path) else { return end }
        let reasonBefore = context.cancelReason
        try? await dependencies.clock.sleep(for: dependencies.policy.unplugNoticeDelay)
        let hasGone = await StemsBackgroundIO.run { fileSystem.isUnplugged(path) }
        if hasGone { context.hasCauseBesidesMemory = true }
        // Stopped during the wait, by a take say: the wait was cut short, so
        // the drive may still be going.
        let wasStopped = context.cancelReason != reasonBefore || context.cancelReason == .driveLeaving
        return hasGone || wasStopped ? interrupted : end
    }

    /// Reports from an attempt that is no longer the running one, or that has
    /// been asked to stop, are dropped. A gain is kept even after a pause, so
    /// the restart can skip its measuring pass, and even when its hop lands
    /// after the attempt returned, as long as no other attempt has started
    /// since and the job still waits: otherwise the restart would measure
    /// again for want of a value that was on its way.
    private func apply(_ report: StemAttemptReport, from attempt: StemAttempt) {
        switch report {
        case .progress(let fraction):
            guard let running, running.attempt == attempt, running.cancelReason == nil else { return }
            // Before the throttle: one percent of a long recording can take a
            // slow Mac longer than the block's patience.
            running.sleepBlock.progressed(to: fraction)
            guard running.throttle.admit(fraction, at: dependencies.uptime()) else { return }
            queue.reportProgress(fraction, for: attempt)
        case .gainChosen(let gain):
            if let running {
                guard running.attempt == attempt,
                      running.cancelReason != .jobGone, running.cancelReason != .terminate else { return }
                queue.storeOutputGain(gain, model: running.model, forJob: attempt.jobID)
            } else if let ended = lastEnded, ended.attempt == attempt, ended.keepsGain, !isTerminating,
                      queue.jobs.contains(where: { $0.id == attempt.jobID && $0.phase == .queued }) {
                queue.storeOutputGain(gain, model: ended.model, forJob: attempt.jobID)
            }
        }
    }

    private func finish(_ attempt: StemAttempt, with result: StemAttemptResult, reason: String) {
        let job = StemsLogEvent.id(attempt.jobID)
        switch result {
        case .interrupted, .done, .stoppedByMemoryPressure:
            break
        case .skipped(let skip):
            StemsLogEvent.skip.log(["job": job, "reason": skip.rawValue])
        case .failed, .retryableFailure:
            StemsLogEvent.fail.log(["job": job, "reason": reason.isEmpty ? StemAttemptEnding.reason(for: result) : reason])
        }
        let wasCurrent = queue.currentAttempt == attempt
        queue.finishAttempt(attempt, with: result)
        guard wasCurrent else { return }
        let willBeRetried = queue.jobs.contains { $0.id == attempt.jobID && $0.phase == .queued }
        // Only a job that will be retried waits; one that just ran out of
        // attempts holds up nothing behind it.
        if result == .retryableFailure, willBeRetried { oweDelay(retryBackoff) }
        // The pause is logged each time. This is the one that ended the job.
        if result == .stoppedByMemoryPressure, !willBeRetried {
            StemsLogEvent.fail.log(["job": job, "reason": reason])
        }
    }

    // MARK: - Commit

    /// Re-checks on the main actor and renames in the same turn. Holds the
    /// finished folder while the gate is closed or the take's volume is slow;
    /// discards it on any other failed check.
    private func commitOrHold(
        _ output: StemAttemptOutput,
        attempt: StemAttempt,
        job: StemJob,
        context: RunningAttempt,
        mixDuration: TimeInterval
    ) async {
        let prepared = output.prepared
        held = HeldStems(attempt: attempt, takePath: job.takePath)
        defer { held = nil }
        let stillOurs = { [queue] in queue.currentAttempt == attempt && queue.isActive }
        let giveBack = { [self] in
            discard(prepared.temporaryDirectory)
            queue.finishAttempt(attempt, with: .interrupted)
        }
        let policy = dependencies.policy
        var slowReads = 0
        var askAgainAt: TimeInterval?

        while true {
            // At quit the folder stays listed; the next launch sweeps it.
            guard !isTerminating else { return }
            guard stillOurs() else {
                discard(prepared.temporaryDirectory)
                return
            }
            guard !queue.isBeingEjected(job.takePath) else {
                giveBack()
                return
            }
            guard isRecordingGateOpen else {
                await waitForWake()
                continue
            }
            if let due = askAgainAt {
                let remaining = due - dependencies.uptime()
                if remaining > 0 {
                    await waitForWake(orAfter: remaining)
                    continue
                }
                askAgainAt = nil
            }

            let (read, readTook) = await StemsBackgroundIO.timedReadIdentity(
                atPath: job.takePath, using: dependencies.fileSystem)

            guard !isTerminating else { return }
            guard stillOurs() else {
                discard(prepared.temporaryDirectory)
                return
            }
            // Closed, or asked to leave the drive, during the read.
            guard isRecordingGateOpen, !queue.isBeingEjected(job.takePath) else { continue }

            switch read {
            case .found(let identity) where identity == job.identity:
                if readTook <= policy.commitReadLimit { break }
                // Answered, but too slowly to rename on the main actor.
                fallthrough
            case .timedOut:
                // Says nothing about the take: hold the stems and ask again
                // later. Discarding here sent the job back through the engine,
                // forever, on a share that never answers in time.
                slowReads += 1
                guard slowReads < policy.maximumSlowCommitReads else {
                    discard(prepared.temporaryDirectory)
                    finish(attempt, with: .failed(.writeFailed), reason: StemsFailure.writeFailed.logToken)
                    return
                }
                askAgainAt = dependencies.uptime() + policy.slowCommitRetryDelay
                continue
            case .found, .missing, .away:
                // Moved, replaced or unplugged. The job goes back to the queue,
                // whose next look tells which.
                giveBack()
                return
            }

            // Same turn as the checks above: nothing can cancel in between.
            do {
                let folder = try dependencies.commit(prepared)
                flushCommit(of: folder)
                queue.clearPendingCleanup(prepared.temporaryDirectory)
                queue.finishAttempt(attempt, with: .done(folder: folder))
                let seconds = max(dependencies.uptime() - context.startedAt, 0)
                let job = StemsLogEvent.id(attempt.jobID)
                let secs = String(format: "%.1f", seconds)
                let rtf = String(format: "%.3f", mixDuration > 0 ? seconds / mixDuration : 0)
                let runs = String(output.engineRuns)
                if output.clampedSamples > 0 {
                    StemsLogEvent.done.log(["job": job, "secs": secs, "rtf": rtf, "runs": runs, "clamped": String(output.clampedSamples)])
                } else {
                    StemsLogEvent.done.log(["job": job, "secs": secs, "rtf": rtf, "runs": runs])
                }
            } catch {
                discard(prepared.temporaryDirectory)
                let failure = AttemptEnd.ended(.failed(.writeFailed), reason: StemsFailure.writeFailed.logToken)
                if case .ended(let result, let reason) = await forgivingLostDrive(failure, job: job, context: context) {
                    finish(attempt, with: result, reason: reason)
                }
            }
            return
        }
    }

    /// Puts the rename on the disk before `queue.json` says that it happened.
    /// The other way round, a power cut between the two would leave a job that
    /// is done with stems still under their temporary name, which nothing
    /// would look for again. This way round the next launch looks for them,
    /// and at worst splits the take again.
    private func flushCommit(of folder: URL) {
        let path = StemPath.canonical(folder)
        foldersBeingFlushed.append(path)
        queue.holdWrites()
        let flush = dependencies.flushSaveFolder
        let limit = dependencies.policy.commitFlushLimit
        // Strong, so that the queue's writes are always released.
        Task(priority: .utility) { [self, queue] in
            // Stems that can't be flushed are still there, and still done.
            await StemsBackgroundIO.run(timeout: limit, orElse: ()) {
                try? flush(folder.deletingLastPathComponent())
            }
            queue.releaseWrites()
            if let index = foldersBeingFlushed.firstIndex(of: path) { foldersBeingFlushed.remove(at: index) }
            resumeEjectWaiters()
        }
    }

    // MARK: - Cleanup

    /// Deletes a temporary folder off the main actor, then forgets it. Never
    /// awaited by an attempt: a slow volume must not hold the runner. Skipped
    /// at quit, when the next launch's sweep does it instead.
    private func discard(_ folder: URL) {
        guard !isTerminating else { return }
        let path = StemPath.canonical(folder)
        foldersBeingDiscarded.append(path)
        let remove = dependencies.discardTemporaryDirectory
        let isUnplugged = dependencies.fileSystem.isUnplugged
        Task(priority: .utility) { [weak self] in
            let isLeftBehind = await StemsBackgroundIO.run {
                remove(folder)
                return !StemLayout.isDeleted(folder) || isUnplugged(path)
            }
            guard let self else { return }
            queue.clearPendingCleanup(folder, isLeftBehind: isLeftBehind)
            if let index = foldersBeingDiscarded.firstIndex(of: path) { foldersBeingDiscarded.remove(at: index) }
            resumeEjectWaiters()
        }
    }

    // MARK: - What macOS is asked for

    /// Both activities' reason. macOS shows it to whoever asks what keeps the
    /// Mac awake (`pmset -g assertions`).
    nonisolated static let activityReason = "Splitting stems"

    /// Keeps App Nap from throttling an attempt, on any power. By itself it
    /// lets the Mac sleep.
    static func beginAppNapActivity(reason: String = activityReason) -> (@MainActor () -> Void) {
        beginActivity(.userInitiatedAllowingIdleSystemSleep, reason: reason)
    }

    /// Keeps the Mac from falling asleep by itself. Apart from the other one,
    /// because it comes and goes during an attempt. The display may still
    /// sleep, and so may the Mac when the user closes the lid.
    static func beginIdleSleepBlock(reason: String = activityReason) -> (@MainActor () -> Void) {
        beginActivity(.idleSystemSleepDisabled, reason: reason)
    }

    private static func beginActivity(_ options: ProcessInfo.ActivityOptions, reason: String) -> (@MainActor () -> Void) {
        // Never touched here, only handed back once.
        nonisolated(unsafe) let token = ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
        // Not on this thread: an attempt also ends inside the start of a take,
        // which waits for no other process.
        return { DispatchQueue.global(qos: .utility).async { ProcessInfo.processInfo.endActivity(token) } }
    }
}

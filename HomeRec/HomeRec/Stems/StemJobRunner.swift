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
//  · Quit and updates never wait. Termination and the update gate read
//    nothing from here. At `willTerminate` the runner cancels synchronously,
//    starts nothing more, deletes nothing and awaits nothing; the job is still
//    in `queue.json` and its temporary folder is already listed for the next
//    launch's sweep. Sparkle ends the app through `NSApp.terminate`, so an
//    update takes the same path.
//  · Commit is a main-actor decision. The performer only ever fills a hidden
//    temporary folder. The runner re-checks on the main actor (the attempt is
//    still the queue's, Stems is on, the take's identity is unchanged, the
//    gate is open) and renames in the same turn, so a cancel and a commit
//    cannot interleave. If the only failed check is the gate (a take started
//    after the stems were finished), the finished folder is kept and
//    committed when the gate reopens; any other failed check discards it.
//
//  Pause cancels and resume restarts from zero: the same path as quit, Stems
//  off and the ✕, so one mechanism is tested many ways, and nothing stays
//  resident while a take records.
//
//  Threading: main actor, like the queue it drives. The only work done here is
//  bookkeeping; file reads and deletes run on GCD utility threads through
//  `StemsBackgroundIO`, separation and writing run in the performer.
//

import AppKit
import Combine
import os

@MainActor
final class StemJobRunner: StemJobRunning {

    // MARK: - Configuration

    struct Policy {
        /// The wait after a take ends before an attempt may start, so a quick
        /// retake never lands on a model load that can't be interrupted.
        var resumeDelayAfterTake: TimeInterval = 5
        /// The wait after launch, while the app and the Mac settle.
        var resumeDelayAtLaunch: TimeInterval = 10
        var progressInterval: TimeInterval = 0.25
        var progressStep: Double = 0.01
    }

    /// Everything the runner touches outside the queue, injected so every
    /// rule can be driven from a test.
    struct Dependencies {
        /// The engine for the installed model, or nil while there is none.
        var engine: @MainActor () -> (any SeparationEngine)?
        var performer: any StemAttemptPerforming
        /// Reads the mix's length and format. Called on a GCD thread.
        var readMix: @Sendable (URL) -> StemMixInfo? = { StemMixInfo.read($0) }
        /// For the identity re-read before a commit. Off the main actor.
        var fileSystem: StemQueueFileSystem = .live
        /// Called on a GCD thread.
        var createTemporaryDirectory: @Sendable (StemLayout) throws -> Void = { try $0.createTemporaryDirectory() }
        /// Called on a GCD thread. Must refuse anything that is not exactly a
        /// temporary folder name, as `StemLayout` does.
        var discardTemporaryDirectory: @Sendable (URL) -> Void = { StemLayout.discardTemporaryDirectory(at: $0) }
        /// The rename, on the main actor, in the same turn as the last
        /// re-checks. Only ever called right after an off-main identity read
        /// of the take answered in time, so the volume is known to respond.
        var commit: @MainActor (PreparedStems) throws -> URL = { try StemLayout.commit($0) }
        var clock: any PollClock = SystemPollClock()
        /// Seconds on a monotonic clock, for latency and duration fields.
        var uptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        /// Where `NSApplication.willTerminateNotification` is observed.
        var notificationCenter: NotificationCenter = .default
        /// Holds off App Nap while an attempt runs; returns the matching end.
        var beginActivity: @MainActor () -> (@MainActor () -> Void) = { StemJobRunner.beginAppNapActivity() }
        var policy = Policy()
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

    /// The wait still owed before the next attempt may start, if any.
    private var pendingResumeDelay: TimeInterval?
    private var resumeDelayTask: Task<Void, any Error>?
    /// Bumped by every pause, so a resume delay that finished across a pause
    /// is never trusted.
    private var pauseGeneration = 0

    private var running: RunningAttempt?
    private var held: HeldStems?
    /// The job whose attempt a pause interrupted, for the `stems.resume` line.
    private var interruptedJobID: UUID?

    private var wakeContinuation: CheckedContinuation<Void, Never>?
    private var wakePending = false

    // Observation for tests and diagnostics.
    private(set) var attemptsStarted = 0
    private(set) var liveAttempts = 0
    private(set) var maxConcurrentAttempts = 0
    private(set) var discardsInFlight = 0
    /// From the last gate-close or machine pause to the interrupted
    /// attempt's return. What the `StemsPause` signpost measures.
    private(set) var lastPauseLatency: TimeInterval?

    /// The attempt in progress (engine work or waiting to commit).
    var currentAttempt: StemAttempt? { running?.attempt ?? held?.attempt }
    /// Whether the running attempt's task has been asked to stop. Nil when no
    /// attempt is running.
    var isCurrentAttemptCancelled: Bool? { running?.task?.isCancelled }
    /// True while finished stems wait for the gate to reopen.
    var isHoldingFinishedStems: Bool { held != nil }

    init(queue: StemJobQueue, dependencies: Dependencies) {
        self.queue = queue
        self.dependencies = dependencies
        let launchDelay = dependencies.policy.resumeDelayAtLaunch
        pendingResumeDelay = launchDelay > 0 ? launchDelay : nil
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
    func start() {
        guard driver == nil, !isTerminating else { return }
        driver = Task { [weak self] in await self?.drive() }
    }

    /// Every machine condition that holds separation back right now (battery,
    /// thermal state, memory pressure, Low Power Mode, sleep).
    ///
    /// The seam for the machine-state policy, which owns its own timing: it
    /// sets a reason when it trips and clears it only once its hold and
    /// resume delay have passed, so the runner adds no delay of its own for
    /// these. Adding a reason pauses exactly like a take does. `.recording`
    /// is ignored here; it belongs to the recorder's gate.
    func setMachinePauseReasons(_ reasons: Set<StemsPauseReason>) {
        let reasons = reasons.subtracting([.recording])
        let added = reasons.subtracting(machinePauseReasons)
        machinePauseReasons = reasons
        publishPauseReasons()
        if let reason = StemsPauseReason.primary(of: added) {
            pause(because: reason)
        } else {
            wake()
        }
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
            running.task?.cancel()
        }
        wake()
    }

    // MARK: - Quit

    /// `NSApplication.willTerminateNotification`. Synchronous by design: the
    /// process ends as soon as this returns, and nothing here may hold it.
    ///
    /// Cancels the attempt and starts nothing more. Gives the attempt back to
    /// the queue (its write is scheduled, never awaited) so a quit never
    /// counts against the job. Deletes nothing: the temporary folder is
    /// already listed, and the next launch sweeps it.
    func applicationWillTerminate() {
        guard !isTerminating else { return }
        isTerminating = true
        resumeDelayTask?.cancel()
        if let running {
            running.cancelReason = .terminate
            running.task?.cancel()
            StemsLogEvent.cancel.log(["job": StemsLogEvent.id(running.attempt.jobID), "reason": "quit"])
            queue.finishAttempt(running.attempt, with: .interrupted)
        }
        if let held {
            StemsLogEvent.cancel.log(["job": StemsLogEvent.id(held.attempt.jobID), "reason": "quit"])
            queue.finishAttempt(held.attempt, with: .interrupted)
        }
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
            if hasSeenGate {
                let delay = dependencies.policy.resumeDelayAfterTake
                pendingResumeDelay = delay > 0 ? delay : nil
            }
            wake()
        } else {
            pause(because: .recording)
        }
    }

    /// Runs inside the transition that closes the gate (or trips a machine
    /// reason): cancels synchronously, awaits nothing.
    private func pause(because reason: StemsPauseReason) {
        pauseGeneration += 1
        resumeDelayTask?.cancel()
        guard let running, running.cancelReason == nil else { return }
        running.cancelReason = .pause(reason)
        running.pauseStartedAt = dependencies.uptime()
        running.pauseSignpost = signposter.beginInterval("StemsPause", id: running.signpostID)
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
            guard mayRun, pendingResumeDelay == nil else { continue }
            guard let engine = dependencies.engine() else {
                await waitForWake()
                continue
            }
            guard let attempt = queue.beginAttempt(jobID: job.id) else { continue }
            await run(attempt, job: job, engine: engine)
        }
        driver = nil
    }

    /// Waits for the run predicate and then for any resume delay owed.
    /// Returns false when the caller should re-check from the top.
    private func waitUntilMayStart() async -> Bool {
        guard !isTerminating else { return false }
        guard mayRun else {
            await waitForWake()
            return false
        }
        guard let delay = pendingResumeDelay else { return true }
        let generation = pauseGeneration
        let clock = dependencies.clock
        let sleep = Task { try await clock.sleep(for: delay) }
        resumeDelayTask = sleep
        let slept = (try? await sleep.value) != nil
        resumeDelayTask = nil
        guard slept, generation == pauseGeneration, !isTerminating else { return false }
        // A pause and its reopening during the wait set a fresh delay.
        if pendingResumeDelay == delay { pendingResumeDelay = nil }
        return mayRun && pendingResumeDelay == nil
    }

    private func waitForWake() async {
        if wakePending {
            wakePending = false
            return
        }
        await withCheckedContinuation { wakeContinuation = $0 }
    }

    private func wake() {
        if let continuation = wakeContinuation {
            wakeContinuation = nil
            continuation.resume()
        } else {
            wakePending = true
        }
    }

    // MARK: - One attempt

    private enum CancelReason: Equatable {
        case pause(StemsPauseReason)
        /// The queue no longer has the job.
        case jobGone
        case terminate
    }

    private final class RunningAttempt {
        let attempt: StemAttempt
        let model: SeparationModelID
        let startedAt: TimeInterval
        let signpostID: OSSignpostID
        var task: Task<AttemptEnd, Never>?
        var cancelReason: CancelReason?
        var pauseStartedAt: TimeInterval?
        var pauseSignpost: OSSignpostIntervalState?
        var throttle: StemProgressThrottle

        init(attempt: StemAttempt, model: SeparationModelID, startedAt: TimeInterval, signpostID: OSSignpostID, throttle: StemProgressThrottle) {
            self.attempt = attempt
            self.model = model
            self.startedAt = startedAt
            self.signpostID = signpostID
            self.throttle = throttle
        }
    }

    private struct HeldStems {
        let attempt: StemAttempt
    }

    private nonisolated enum AttemptEnd: Sendable {
        case ended(StemAttemptResult, reason: String)
        case prepared(StemAttemptOutput, mixDuration: TimeInterval)
    }

    private func run(_ attempt: StemAttempt, job: StemJob, engine: any SeparationEngine) async {
        let policy = dependencies.policy
        let context = RunningAttempt(
            attempt: attempt,
            model: engine.model,
            startedAt: dependencies.uptime(),
            signpostID: signposter.makeSignpostID(),
            throttle: StemProgressThrottle(minimumInterval: policy.progressInterval, minimumStep: policy.progressStep)
        )
        let knownGain = queue.outputGain(forJob: job.id, model: engine.model)
        running = context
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
        let task = Task { [weak self] () -> AttemptEnd in
            guard let self else { return .ended(.interrupted, reason: "") }
            return await self.perform(context, job: job, engine: engine, knownGain: knownGain)
        }
        context.task = task
        let end = await task.value

        // The task has returned: the engine is idle and its memory released.
        liveAttempts -= 1
        endActivity()
        signposter.endInterval("StemsAttempt", attemptSignpost)
        running = nil
        if case .pause(let reason) = context.cancelReason, let pausedAt = context.pauseStartedAt {
            let latency = dependencies.uptime() - pausedAt
            lastPauseLatency = latency
            if let state = context.pauseSignpost { signposter.endInterval("StemsPause", state) }
            interruptedJobID = job.id
            StemsLogEvent.pause.log([
                "job": StemsLogEvent.id(job.id),
                "reason": reason.logToken.rawValue,
                "latency_ms": String(Int((max(latency, 0) * 1000).rounded()))
            ])
        }

        switch end {
        case .ended(let result, let reason):
            finish(attempt, with: result, reason: reason)
        case .prepared(let output, let mixDuration):
            switch context.cancelReason {
            case .some(.jobGone):
                discard(output.prepared.temporaryDirectory)
            case .some(.terminate):
                return
            case .some(.pause), .none:
                // Finished work is never thrown away because a take started:
                // the commit holds it until the gate reopens.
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
        let readMix = dependencies.readMix
        let info = await StemsBackgroundIO.run { readMix(url) }
        guard !Task.isCancelled else { return interrupted }
        guard let info, info.frameCount > 0, info.sampleRate > 0, info.channelCount > 0 else {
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
            Task { @MainActor in self?.apply(report, from: attempt) }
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

    /// Reports from an attempt that is no longer the running one, or that has
    /// been asked to stop, are dropped. A gain is kept even after a pause, so
    /// the restart can skip its measuring pass.
    private func apply(_ report: StemAttemptReport, from attempt: StemAttempt) {
        guard let running, running.attempt == attempt else { return }
        switch report {
        case .progress(let fraction):
            guard running.cancelReason == nil,
                  running.throttle.admit(fraction, at: dependencies.uptime()) else { return }
            queue.reportProgress(fraction, for: attempt)
        case .gainChosen(let gain):
            guard running.cancelReason != .jobGone, running.cancelReason != .terminate else { return }
            queue.storeOutputGain(gain, model: running.model, forJob: attempt.jobID)
        }
    }

    private func finish(_ attempt: StemAttempt, with result: StemAttemptResult, reason: String) {
        let job = StemsLogEvent.id(attempt.jobID)
        switch result {
        case .interrupted, .done:
            break
        case .skipped(let skip):
            StemsLogEvent.skip.log(["job": job, "reason": skip.rawValue])
        case .failed, .retryableFailure:
            StemsLogEvent.fail.log(["job": job, "reason": reason.isEmpty ? StemAttemptEnding.reason(for: result) : reason])
        }
        queue.finishAttempt(attempt, with: result)
    }

    // MARK: - Commit

    /// Re-checks on the main actor and renames in the same turn. Holds the
    /// finished folder while only the gate is closed; discards it on any
    /// other failed check.
    private func commitOrHold(
        _ output: StemAttemptOutput,
        attempt: StemAttempt,
        job: StemJob,
        context: RunningAttempt,
        mixDuration: TimeInterval
    ) async {
        let prepared = output.prepared
        held = HeldStems(attempt: attempt)
        defer { held = nil }
        let stillOurs = { [queue] in queue.currentAttempt == attempt && queue.isActive }

        while true {
            // At quit the folder stays listed; the next launch sweeps it.
            guard !isTerminating else { return }
            guard stillOurs() else {
                discard(prepared.temporaryDirectory)
                return
            }
            guard isRecordingGateOpen else {
                await waitForWake()
                continue
            }

            let read = await StemsBackgroundIO.readIdentity(atPath: job.takePath, using: dependencies.fileSystem)

            guard !isTerminating else { return }
            guard stillOurs() else {
                discard(prepared.temporaryDirectory)
                return
            }
            // Closed during the read: hold again.
            guard isRecordingGateOpen else { continue }
            guard case .found(let identity) = read, identity == job.identity else {
                // Moved, replaced, or a volume too slow to tell. The job goes
                // back to the queue, whose next look drops a moved take.
                discard(prepared.temporaryDirectory)
                queue.finishAttempt(attempt, with: .interrupted)
                return
            }

            // Same turn as the checks above: nothing can cancel in between.
            do {
                let folder = try dependencies.commit(prepared)
                queue.clearPendingCleanup(prepared.temporaryDirectory)
                queue.finishAttempt(attempt, with: .done(folder: folder))
                let seconds = max(dependencies.uptime() - context.startedAt, 0)
                let job = StemsLogEvent.id(attempt.jobID)
                let secs = String(format: "%.1f", seconds)
                let rtf = String(format: "%.3f", mixDuration > 0 ? seconds / mixDuration : 0)
                if output.clampedSamples > 0 {
                    StemsLogEvent.done.log(["job": job, "secs": secs, "rtf": rtf, "clamped": String(output.clampedSamples)])
                } else {
                    StemsLogEvent.done.log(["job": job, "secs": secs, "rtf": rtf])
                }
            } catch {
                discard(prepared.temporaryDirectory)
                finish(attempt, with: .failed(.writeFailed), reason: StemsFailure.writeFailed.logToken)
            }
            return
        }
    }

    // MARK: - Cleanup

    /// Deletes a temporary folder off the main actor, then forgets it. Never
    /// awaited by an attempt: a slow volume must not hold the runner. Skipped
    /// at quit, when the next launch's sweep does it instead.
    private func discard(_ folder: URL) {
        guard !isTerminating else { return }
        discardsInFlight += 1
        let remove = dependencies.discardTemporaryDirectory
        Task { [weak self] in
            await StemsBackgroundIO.run { remove(folder) }
            guard let self else { return }
            queue.clearPendingCleanup(folder)
            discardsInFlight -= 1
        }
    }

    // MARK: - App Nap

    /// Keeps App Nap from throttling an attempt without keeping the Mac awake:
    /// `.userInitiated` would include `.idleSystemSleepDisabled`.
    static func beginAppNapActivity() -> (@MainActor () -> Void) {
        let token = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Splitting stems"
        )
        return { ProcessInfo.processInfo.endActivity(token) }
    }
}

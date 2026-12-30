//
//  StemRunnerRig.swift
//  HomeRecTests
//
//  The whole interlock in one place, with nothing real but files: a real
//  `RecorderViewModel` over the mock controller (so the gate is the very
//  publisher quit and Sparkle read), a real `StemJobQueue` over a temporary
//  save folder, the fake engine, the fake performer, and a manual clock for
//  the resume delay and the pause latency.
//
//  The runner observes `allowsProcessTerminationPublisher` exactly as the app
//  will wire it, so a test that starts a take here starts it the way a click
//  on Record does.
//

import Testing
import Foundation
import AppKit
import os
@testable import HomeRec

/// A `PollClock` whose waits finish only when the test advances it. Doubles
/// as the runner's uptime, so latencies are exact.
@MainActor
final class ManualPollClock: PollClock {
    private(set) var now: TimeInterval = 0
    private var sleepers: [(id: UUID, deadline: TimeInterval, continuation: CheckedContinuation<Void, any Error>)] = []

    var sleeperCount: Int { sleepers.count }
    /// Waits begun so far, so a test can tell a wait from the one it replaced.
    private(set) var sleepsBegun = 0
    /// When the earliest wait is due, so a test can tell one wait from another.
    var nextDeadline: TimeInterval? { sleepers.map(\.deadline).min() }

    func sleep(for interval: TimeInterval) async throws {
        let id = UUID()
        let deadline = now + interval
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if deadline <= now {
                    continuation.resume()
                } else {
                    sleepers.append((id, deadline, continuation))
                    sleepsBegun += 1
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    /// Moves time on and wakes every wait that is due.
    func advance(by seconds: TimeInterval) {
        now += seconds
        let due = sleepers.filter { $0.deadline <= now + 1e-9 }
        sleepers.removeAll { $0.deadline <= now + 1e-9 }
        due.forEach { $0.continuation.resume() }
    }

    private func cancel(_ id: UUID) {
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

/// Stands in for a mix read on a volume that stops answering: while held,
/// every read blocks its GCD thread until released.
nonisolated final class MixReadGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var held = false
    private var reads = 0

    func hold() { condition.withLock { held = true } }
    var isHeld: Bool { condition.withLock { held } }

    func release() {
        condition.withLock {
            held = false
            condition.broadcast()
        }
    }

    var readCount: Int { condition.withLock { reads } }

    func pass() {
        condition.withLock {
            reads += 1
            while held { condition.wait() }
        }
    }
}

@MainActor
final class StemRunnerRig {
    /// 12 s at 48 kHz: long enough to split, in 8 blocks.
    static let mixFrames: Int64 = 48_000 * 12
    static let blockFrames = 72_000

    let files: StemJobQueueHarness
    private(set) var queue: StemJobQueue
    let engine: FakeSeparationEngine
    let performer: FakeStemAttemptPerformer
    let clock = ManualPollClock()
    let center = NotificationCenter()
    let controller = MockRecordingControlling()
    let durationClock = ManualClock()
    let viewModel: RecorderViewModel
    /// The runner's own file-system seam: the commit's identity re-read and
    /// the timeout of every read of the take. The queue keeps `files.probe`.
    let runnerProbe: FileSystemProbe
    let mixReads: MixReadGate
    private(set) var runner: StemJobRunner!
    private let runnerDependencies: StemJobRunner.Dependencies

    private(set) var activityBegins = 0
    private(set) var activityEnds = 0
    private(set) var sleepBlocksBegun = 0
    private(set) var sleepBlocksEnded = 0
    /// Nil if one was ended that had not begun, or twice.
    var isSleepBlocked: Bool? {
        switch sleepBlocksBegun - sleepBlocksEnded {
        case 0: false
        case 1: true
        default: nil
        }
    }
    private let mix = OSAllocatedUnfairLock<StemMixInfo?>(
        initialState: StemMixInfo(frameCount: StemRunnerRig.mixFrames, sampleRate: 48_000, channelCount: 2)
    )

    /// - Parameters:
    ///   - realPerformer: used in place of the fake one, which then does nothing.
    ///   - policy: the defaults start at once after launch and wait 5 s after
    ///     a take (the runner's own are zero).
    ///   - quitSaveLimit: long, so that a slow CI disk can't fail a test.
    ///   - availableBytes: free space for the check before each attempt.
    ///     Always enough by default, so a nearly full disk can't fail a test.
    ///   - blockIdleSleep: only counted by default.
    init(
        engineScript: FakeSeparationEngine.Script? = nil,
        performer: FakeStemAttemptPerformer = FakeStemAttemptPerformer(),
        realPerformer: StemRenderPerformer? = nil,
        policy: StemJobRunner.Policy = StemJobRunner.Policy(resumeDelayAfterTake: 5, resumeDelayAtLaunch: 0),
        quitSaveLimit: TimeInterval = 10,
        commit: (@MainActor (PreparedStems) throws -> URL)? = nil,
        flushSaveFolder: (@Sendable (URL) throws -> Void)? = nil,
        probe: FileSystemProbe = FileSystemProbe(),
        runnerProbe: FileSystemProbe? = nil,
        mixReads: MixReadGate = MixReadGate(),
        availableBytes: @escaping @Sendable (URL) -> Int64? = StemRenderFixtures.plentyOfSpace,
        blockIdleSleep: (@MainActor () -> (@MainActor () -> Void))? = nil,
        resumeDelay: (@MainActor (StemJobRunner.ResumeMoment) -> TimeInterval)? = nil
    ) async throws {
        files = try StemJobQueueHarness(probe: probe)
        self.runnerProbe = runnerProbe ?? probe
        self.mixReads = mixReads
        var script = engineScript ?? FakeSeparationEngine.Script()
        if engineScript == nil { script.blockFrames = Self.blockFrames }
        engine = FakeSeparationEngine(script: script)
        self.performer = performer
        viewModel = RecorderViewModel(
            controller: controller,
            permissions: MockPermissionProviding(.granted),
            clock: durationClock,
            audioSource: MockAudioSourceProviding()
        )
        queue = files.makeQueue()
        viewModel.onTakeFinalized = { [weak queue] in queue?.takeDidFinalize($0) }
        await queue.load()

        let engine = engine
        let mix = mix
        final class Activity { weak var rig: StemRunnerRig? }
        let activity = Activity()
        var policy = policy
        policy.quitSaveLimit = quitSaveLimit
        var dependencies = StemJobRunner.Dependencies(
            engine: { engine },
            performer: realPerformer ?? performer,
            readMix: { _ in
                mixReads.pass()
                return mix.withLock { $0 }
            },
            availableBytes: availableBytes,
            fileSystem: self.runnerProbe.seam(),
            clock: clock,
            uptime: { [clock] in clock.now },
            notificationCenter: center,
            beginActivity: {
                activity.rig?.activityBegins += 1
                return { activity.rig?.activityEnds += 1 }
            },
            blockIdleSleep: blockIdleSleep ?? {
                activity.rig?.sleepBlocksBegun += 1
                return { activity.rig?.sleepBlocksEnded += 1 }
            },
            policy: policy
        )
        if let commit { dependencies.commit = commit }
        if let flushSaveFolder { dependencies.flushSaveFolder = flushSaveFolder }
        dependencies.resumeDelay = resumeDelay
        runnerDependencies = dependencies
        activity.rig = self
        startRunner()
    }

    private func startRunner() {
        runner = StemJobRunner(queue: queue, dependencies: runnerDependencies)
        runner.bind(recordingGate: viewModel.allowsProcessTerminationPublisher)
        runner.start()
    }

    /// Quits and opens the app again, as far as stems go: a new queue reads
    /// what the last one wrote, and a new runner works it.
    ///
    /// The process ends as soon as `willTerminate` has been announced. Here it
    /// goes on, so whatever it writes after that is undone.
    ///
    /// - Parameter whileClosed: runs once the old runner has let go, before the
    ///   new one starts.
    func relaunch(whileClosed: () -> Void = {}) async {
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        let onDisk = try? Data(contentsOf: files.queueFileURL)
        await waitForRunnerIdle("the last launch's attempt to return")
        await queue.waitUntilSettled()
        #expect(throws: Never.self) { try onDisk?.write(to: files.queueFileURL) }
        whileClosed()
        queue = files.makeQueue()
        viewModel.onTakeFinalized = { [weak queue] in queue?.takeDidFinalize($0) }
        await queue.load()
        startRunner()
    }

    /// Ends the driver and removes the sandbox. Releases every gate first so
    /// no task is left suspended past the test.
    ///
    /// Runs from a `defer`'d task, possibly after the test has returned, so
    /// it records nothing: its wait is bounded and silent.
    func tearDown() async {
        engine.release()
        engine.releaseCleanup()
        performer.releaseHold()
        mixReads.release()
        runnerProbe.release()
        if !runner.isTerminating {
            center.post(name: NSApplication.willTerminateNotification, object: nil)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while runner.currentAttempt != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        files.cleanUp()
    }

    func setMix(_ info: StemMixInfo?) {
        mix.withLock { $0 = info }
    }

    // MARK: Takes

    /// Starts a take on a fresh real file. The gate closes inside this call.
    @discardableResult
    func startTake() async throws -> URL {
        let url = try files.makeTakeFile()
        controller.fileURL = url
        await viewModel.startRecording()
        #expect(viewModel.state == .recording)
        return url
    }

    /// Stops the take after 12 s; a clean stop enqueues it.
    func stopTake() async {
        durationClock.advance(by: 12)
        await viewModel.stopRecording()
        #expect(viewModel.state == .idle)
    }

    /// A whole take, enqueued, its identity confirmed and written.
    @discardableResult
    func recordTake() async throws -> URL {
        let url = try await startTake()
        await stopTake()
        await queue.waitUntilSettled()
        return url
    }

    /// Waits for the driver to start the resume delay, then lets it pass.
    func passResumeDelay(_ seconds: TimeInterval = 5) async {
        await waitUntil("the runner to start its resume delay") { clock.sleeperCount == 1 }
        clock.advance(by: seconds)
    }

    // MARK: Observation

    func waitForRunningAttempt(_ description: String = "an attempt to be running") async {
        await waitUntil(description) { runner.isCurrentAttemptCancelled == false }
    }

    func waitForRunnerIdle(_ description: String = "the attempt to return") async {
        await waitUntil(description) { runner.currentAttempt == nil && runner.discardsInFlight == 0 }
    }

    /// Hidden temporary folders left in the save folder.
    func temporaryFolders() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: files.saveDirectory.path)) ?? []
        return names.filter { StemLayout.isTemporaryDirectoryName($0) }
    }

    /// Visible stems folders in the save folder.
    func stemsFolders() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: files.saveDirectory.path)) ?? []
        return names.filter { $0.hasSuffix(" stems") }.map { files.saveDirectory.appendingPathComponent($0) }
    }
}

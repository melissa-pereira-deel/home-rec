//
//  StemPipelineRig.swift
//  HomeRecTests
//
//  The stems pipeline with nothing faked but time and the capture hardware:
//  a real `RecorderViewModel` over the mock controller (so the gate is the
//  publisher quit and Sparkle read), a real `StemJobQueue` over a temporary
//  save folder, the real `StemJobRunner` with its default file operations
//  and commit, the real `StemRenderPerformer`, and the real
//  `CoreMLSeparationEngine` on a committed stand-in model, `.cpuOnly`.
//
//  Takes are real audio files written by the app's own encoders. The only
//  seams used are the manual clock (resume delays), a free-space figure that
//  always passes (so a nearly full dev disk can't fail the suite), and, for
//  the tests that must catch an attempt mid-segment, a prediction call that
//  runs the same compiled model and can hold one call open.
//

import Testing
import Foundation
import AppKit
import CoreML
import os
@testable import HomeRec

@MainActor
final class StemPipelineRig {
    /// Real-engine waits: generous, because a Thread Sanitizer run of the DSP
    /// is many times slower than a plain one. A hang still fails, just later.
    static let engineTimeout: Duration = .seconds(300)

    let files: StemJobQueueHarness
    let queue: StemJobQueue
    let engine: CoreMLSeparationEngine
    let models = ModelProbe()
    let predictions: GatedPrediction?
    let performer: RecordingPerformer
    let clock = ManualPollClock()
    let center = NotificationCenter()
    let controller = MockRecordingControlling()
    let durationClock = ManualClock()
    let viewModel: RecorderViewModel
    private(set) var runner: StemJobRunner!

    /// - Parameters:
    ///   - standIn: the committed stand-in to separate with.
    ///   - gatedPredictions: route predictions through a `GatedPrediction`
    ///     on the same compiled model, so a test can hold one open.
    init(standIn: String = "gains", gatedPredictions: Bool = false) async throws {
        files = try StemJobQueueHarness()
        predictions = gatedPredictions ? try await GatedPrediction(standIn: standIn) : nil
        engine = try await EngineFixtures.engine(standIn, probe: models, predictionCall: predictions?.call)
        performer = RecordingPerformer(inner: StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace))
        viewModel = RecorderViewModel(
            controller: controller,
            permissions: MockPermissionProviding(.granted),
            clock: durationClock,
            audioSource: MockAudioSourceProviding()
        )
        // The mock controller's takes are not audio: they close the gate and
        // are never enqueued. Real takes are handed over with `enqueue`.
        queue = files.makeQueue()
        await queue.load()

        let engine = engine
        let dependencies = StemJobRunner.Dependencies(
            engine: { engine },
            performer: performer,
            availableBytes: StemRenderFixtures.plentyOfSpace,
            fileSystem: files.probe.seam(),
            clock: clock,
            uptime: { [clock] in clock.now },
            notificationCenter: center,
            beginActivity: { {} },
            policy: StemJobRunner.Policy(resumeDelayAfterTake: 5, resumeDelayAtLaunch: 0)
        )
        runner = StemJobRunner(queue: queue, dependencies: dependencies)
        runner.bind(recordingGate: viewModel.allowsProcessTerminationPublisher)
        runner.start()
    }

    /// Releases any held prediction, ends the driver and removes the sandbox.
    /// Bounded and silent: it may run after the test has returned.
    func tearDown() async {
        predictions?.release()
        if !runner.isTerminating {
            center.post(name: NSApplication.willTerminateNotification, object: nil)
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            let engineIdle = await engine.isIdle
            if engineIdle, runner.currentAttempt == nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        files.cleanUp()
    }

    // MARK: Takes

    /// Writes a take of `seconds` of `EngineFixtures.musicLike` (zero-mean, so
    /// the stems can sum back to it) into the save folder with the app's
    /// encoder for `format`, and hands it to the queue as a clean stop would.
    @discardableResult
    func enqueueTake(_ format: AudioFormat, seconds: Double = 10.5, sampleRate: Double = 48_000, level: Float = 1) async throws -> URL {
        let mixFormat: EngineFixtures.MixFormat
        switch format {
        case .wav: mixFormat = .wav
        case .flac: mixFormat = .flac
        case .m4a: mixFormat = .m4a
        case .mp3: preconditionFailure("MP3 takes are never split")
        }
        let frames = Int(sampleRate * seconds)
        let music = EngineFixtures.musicLike(sampleRate: sampleRate, frames: frames)
        let url = try await EngineFixtures.writeMix(
            mixFormat, sampleRate: sampleRate, frames: frames, in: files.saveDirectory, name: "recording",
            signal: { level * music($0, $1) }
        ).standardizedFileURL
        queue.takeDidFinalize(files.take(at: url, format: format, duration: seconds))
        await queue.waitUntilSettled()
        return url
    }

    /// Starts a (mock) take: the gate closes inside this call.
    func startTake() async throws {
        controller.fileURL = try files.makeTakeFile()
        await viewModel.startRecording()
        #expect(viewModel.state == .recording)
    }

    func stopTake() async {
        durationClock.advance(by: 12)
        await viewModel.stopRecording()
        #expect(viewModel.state == .idle)
    }

    /// Waits for the driver to start the resume delay, then lets it pass.
    func passResumeDelay(_ seconds: TimeInterval = 5) async {
        await waitUntil("the runner to start its resume delay") { clock.sleeperCount == 1 }
        clock.advance(by: seconds)
    }

    // MARK: Observation

    /// Waits for the job to end one way or another, then for the runner to
    /// have returned and discarded whatever it discards.
    func waitForOutcome(_ description: String = "the job to end") async {
        await waitUntil(description, timeout: Self.engineTimeout) { queue.lastOutcome != nil }
        await waitForRunnerIdle()
    }

    func waitForRunnerIdle(_ description: String = "the runner to be idle") async {
        await waitUntil(description, timeout: Self.engineTimeout) {
            runner.currentAttempt == nil && runner.discardsInFlight == 0
        }
    }

    /// Whether the engine became idle within the timeout. The engine is an
    /// actor, so this polls rather than using `waitUntil`.
    func engineBecomesIdle(within timeout: Duration = StemPipelineRig.engineTimeout) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await engine.isIdle { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await engine.isIdle
    }

    func temporaryFolders() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: files.saveDirectory.path)) ?? []
        return names.filter { StemLayout.isTemporaryDirectoryName($0) }
    }

    func stemsFolders() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: files.saveDirectory.path)) ?? []
        return names.filter { $0.hasSuffix(" stems") }.map { files.saveDirectory.appendingPathComponent($0) }
    }
}

// MARK: - The performer, observed

/// Forwards to the real performer untouched and keeps what passed through:
/// each attempt's work and reports, in order. The assertions that matter read
/// the queue and the disk, not this.
nonisolated final class RecordingPerformer: StemAttemptPerforming {
    private let inner: StemRenderPerformer
    private let state = OSAllocatedUnfairLock(initialState: (works: [StemAttemptWork](), reports: [[StemAttemptReport]]()))

    init(inner: StemRenderPerformer) {
        self.inner = inner
    }

    /// Runs as the stems are finished, before they get their name.
    let afterPerform = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    var works: [StemAttemptWork] { state.withLock { $0.works } }
    /// Per attempt, in order.
    var reports: [[StemAttemptReport]] { state.withLock { $0.reports } }

    func progress(ofAttempt index: Int) -> [Double] {
        reports[index].compactMap { if case .progress(let value) = $0 { value } else { nil } }
    }

    func gains(ofAttempt index: Int) -> [Float] {
        reports[index].compactMap { if case .gainChosen(let gain) = $0 { gain } else { nil } }
    }

    @concurrent
    func perform(
        _ work: StemAttemptWork,
        report: @escaping @Sendable (StemAttemptReport) -> Void
    ) async throws -> StemAttemptOutput {
        defer { afterPerform.withLock { $0 }?() }
        // The runner calls from the main actor; a performer must never run there.
        #expect(pthread_main_np() == 0, "the performer ran on the main thread")
        let index = state.withLock { state -> Int in
            state.works.append(work)
            state.reports.append([])
            return state.reports.count - 1
        }
        return try await inner.perform(work) { [state] value in
            state.withLock { $0.reports[index].append(value) }
            report(value)
        }
    }
}

// MARK: - A prediction a test can hold

/// Runs every prediction on its own copy of the same compiled stand-in
/// (`.cpuOnly`, the engine's own output backings), so the numbers are the
/// model's, and can hold one call open until `release()`, as a slow segment
/// would. Holding ignores cancellation, as Core ML does: the engine must wait
/// the call out.
nonisolated final class GatedPrediction: @unchecked Sendable {
    private let lock = NSLock()
    private let model: MLModel
    private var calls = 0
    private var trigger: (@Sendable (_ callIndex: Int) -> Bool)?
    private var waiter: CheckedContinuation<Void, Never>?
    private var holding = false
    private var released = false

    init(standIn: String) async throws {
        model = try await MLModel.load(contentsOf: StemFixtures.compiledStandIn(standIn),
                                       configuration: CoreMLSegmentRunner.configuration(.cpuOnly))
    }

    var callCount: Int { lock.withLock { calls } }
    var isHolding: Bool { lock.withLock { holding } }

    /// The first later call for which `trigger` is true holds. One-shot.
    func holdOnce(when trigger: @escaping @Sendable (_ callIndex: Int) -> Bool) {
        lock.withLock {
            self.trigger = trigger
            released = false
        }
    }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            trigger = nil
            defer { waiter = nil }
            return waiter
        }
        continuation?.resume()
    }

    var call: CoreMLSeparationEngine.PredictionCall {
        { input, options in try await self.predict(input, options) }
    }

    private func predict(_ input: any MLFeatureProvider, _ options: MLPredictionOptions) async throws -> any MLFeatureProvider {
        let holds = lock.withLock { () -> Bool in
            let index = calls
            calls += 1
            guard let trigger, trigger(index) else { return false }
            self.trigger = nil
            return true
        }
        if holds {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if released { return true }
                    waiter = continuation
                    holding = true
                    return false
                }
                if resumeNow { continuation.resume() }
            }
            lock.withLock { holding = false }
        }
        // The engine owns both and waits on this call, exactly as it waits on
        // Core ML's own; nothing else touches them meanwhile.
        nonisolated(unsafe) let input = input
        nonisolated(unsafe) let options = options
        return try await model.prediction(from: input, options: options)
    }
}

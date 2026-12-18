//
//  CoreMLSeparationEngineLifecycleTests.swift
//  HomeRecTests
//
//  How a run of the real engine starts, stops and cleans up: cancellation
//  before the first pull, between segments and during a prediction (R-PAUSE:
//  no unit starts after cancellation, the in-flight one is discarded), a
//  failed prediction, the busy rule, the executor (ruling #7), and the mix
//  left byte-for-byte untouched by every kind of ending.
//
//  "Cleaned up" is checked from outside, not from the engine's word: no
//  descriptor of this process is open on the mix, the loaded model has been
//  deallocated, and a new run starts at once.
//

import AVFoundation
import CoreML
import Foundation
import os
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
final class CoreMLSeparationEngineLifecycleTests {

    private let directory: URL

    init() throws {
        directory = try StemFixtures.makeTemporaryDirectory("engine-lifecycle")
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A 44.1 kHz WAV of exactly ten segments of the stand-in.
    private func tenSegmentMix() async throws -> URL {
        let frames = 9 * 16_537 + 10_000
        return try await EngineFixtures.writeMix(.wav, sampleRate: 44_100, frames: frames, in: directory,
                                                 signal: EngineFixtures.musicLike(sampleRate: 44_100, frames: frames))
    }

    /// The engine is free and works: a fresh run gets past its first pull.
    private func expectFree(_ engine: CoreMLSeparationEngine, mix: URL,
                            sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(await engine.isIdle, sourceLocation: sourceLocation)
        let run = engine.separate(try EngineFixtures.request(for: mix))
        var iterator = run.makeAsyncIterator()
        #expect(try await iterator.next() == .progress(.analysing, fraction: 0), sourceLocation: sourceLocation)
        await run.cancel()
    }

    // MARK: Cancellation

    @Test func cancellingBeforeTheFirstPullOpensNothingAndLoadsNothing() async throws {
        let mix = try await tenSegmentMix()
        let probe = ModelProbe()
        let engine = try await EngineFixtures.engine("gains", probe: probe)
        let run = engine.separate(try EngineFixtures.request(for: mix))

        await run.cancel()

        var iterator = run.makeAsyncIterator()
        await #expect(throws: CancellationError.self) { _ = try await iterator.next() }
        #expect(probe.loads == 0)
        #expect(EngineFixtures.openDescriptors(on: mix) == 0)
        #expect(await engine.lastRunReport == nil)   // it never became the active run
        try await expectFree(engine, mix: mix)
    }

    @Test func cancellingBetweenSegmentsStartsNoFurtherPredictionAndReleasesEverything() async throws {
        let mix = try await tenSegmentMix()
        let probe = ModelProbe()
        let engine = try await EngineFixtures.engine("gains", probe: probe)
        let request = try EngineFixtures.request(for: mix)
        let run = engine.separate(request)
        var iterator = run.makeAsyncIterator()

        var blocks = 0
        while blocks < 3, let event = try await iterator.next() {
            if case .block = event { blocks += 1 }
        }
        // Mid-run: pass 2's reader is open and the model is loaded.
        #expect(EngineFixtures.openDescriptors(on: mix) >= 1)
        #expect(probe.modelsAlive == 1)

        await run.cancel()

        await #expect(throws: CancellationError.self) { _ = try await iterator.next() }
        let report = try #require(await engine.lastRunReport)
        #expect(report.ending == .cancelled)
        #expect(report.segmentCount == 10)
        #expect(report.segmentsCompleted == 3)
        #expect(report.predictions == 3)
        #expect(EngineFixtures.openDescriptors(on: mix) == 0)
        #expect(probe.modelsAlive == 0)
        try await expectFree(engine, mix: mix)
    }

    @Test func cancellingDuringAPredictionDiscardsItWithoutAnotherAndReleasesEverything() async throws {
        let mix = try await tenSegmentMix()
        let probe = ModelProbe()
        let hold = PredictionHold(holdAt: 2)
        let engine = try await EngineFixtures.engine("gains", probe: probe, predictionCall: hold.call)
        let request = try EngineFixtures.request(for: mix)
        let run = engine.separate(request)

        let consumer = Task {
            var blocks = 0
            for try await event in run {
                if case .block = event { blocks += 1 }
            }
            return blocks
        }
        await waitUntil("the third prediction to be in flight") { hold.isHolding }

        consumer.cancel()
        // A prediction can't be interrupted: it finishes, and is thrown away.
        hold.release()

        await #expect(throws: CancellationError.self) { _ = try await consumer.value }
        #expect(hold.calls == 3)
        let report = try #require(await engine.lastRunReport)
        #expect(report.ending == .cancelled)
        #expect(report.predictions == 3)
        #expect(report.segmentsCompleted == 2)
        #expect(EngineFixtures.openDescriptors(on: mix) == 0)
        #expect(probe.modelsAlive == 0)
        try await expectFree(engine, mix: mix)
    }

    @Test func cancellingWhileTheModelLoadsAllocatesNothingMoreAndStartsNoPrediction() async throws {
        let mix = try await tenSegmentMix()
        let probe = ModelProbe(holdingLoad: true)
        let hold = PredictionHold()
        let engine = try await EngineFixtures.engine("gains", probe: probe, predictionCall: hold.call)
        let run = engine.separate(try EngineFixtures.request(for: mix))
        let consumer = Task {
            for try await _ in run {}
        }
        await waitUntil("the model load to be in flight") { probe.isLoadHeld }

        consumer.cancel()
        probe.releaseLoad()

        await #expect(throws: CancellationError.self) { try await consumer.value }
        let report = try #require(await engine.lastRunReport)
        #expect(report.ending == .cancelled)
        #expect(report.modelLoads == 1)
        // Nothing of pass 2 was built after the pause arrived.
        #expect(report.segmentCount == 0)
        #expect(report.outputRingCapacity == 0)
        #expect(hold.calls == 0)
        #expect(probe.modelsAlive == 0)
        #expect(EngineFixtures.openDescriptors(on: mix) == 0)
        try await expectFree(engine, mix: mix)
    }

    @Test func aFailedPredictionEndsTheRunNamingTheSegmentAndCleansUp() async throws {
        let mix = try await tenSegmentMix()
        let probe = ModelProbe()
        let hold = PredictionHold(failAt: 1)
        let engine = try await EngineFixtures.engine("gains", probe: probe, predictionCall: hold.call)
        let request = try EngineFixtures.request(for: mix)

        await #expect(throws: SeparationError.inferenceFailed(segment: 1)) {
            for try await _ in engine.separate(request) {}
        }
        #expect(hold.calls == 2)
        #expect(try #require(await engine.lastRunReport).ending == .failed)
        #expect(EngineFixtures.openDescriptors(on: mix) == 0)
        #expect(probe.modelsAlive == 0)
        try await expectFree(engine, mix: mix)
    }

    @Test func aRunDroppedMidwayIsCleanedUpFromItsDeinit() async throws {
        let mix = try await tenSegmentMix()
        let probe = ModelProbe()
        let engine = try await EngineFixtures.engine("gains", probe: probe)
        do {
            let run = engine.separate(try EngineFixtures.request(for: mix))
            var iterator = run.makeAsyncIterator()
            while let event = try await iterator.next() {
                if case .block = event { break }
            }
            // Leaving the scope drops every reference without ending the run:
            // the last-resort cleanup, in a detached task.
        }

        await waitUntil("the abandoned run's cleanup") {
            probe.modelsAlive == 0 && EngineFixtures.openDescriptors(on: mix) == 0
        }
        #expect(try #require(await engine.lastRunReport).ending == .abandoned)
        try await expectFree(engine, mix: mix)
    }

    // MARK: One run at a time

    @Test func aRunPulledWhileAnotherIsActiveIsRefusedAndTheActiveOneIsUndisturbed() async throws {
        let mix = try await tenSegmentMix()
        let engine = try await EngineFixtures.engine("gains")
        let request = try EngineFixtures.request(for: mix)
        let first = engine.separate(request)
        var firstIterator = first.makeAsyncIterator()
        _ = try await firstIterator.next()

        let second = engine.separate(request)
        var secondIterator = second.makeAsyncIterator()
        await #expect(throws: SeparationError.busy) { _ = try await secondIterator.next() }

        var frames: Int64 = 0
        while let event = try await firstIterator.next() {
            if case .block(let block) = event { frames = block.endFrame }
        }
        #expect(frames == request.frameCount)
        #expect(try #require(await engine.lastRunReport).ending == .finished)
        try await expectFree(engine, mix: mix)
    }

    // MARK: Executor (ruling #7)

    @Test func inferenceRunsOnTheEnginesUtilityQueueNotTheCooperativePool() async throws {
        let mix = try await tenSegmentMix()
        let hold = PredictionHold()
        let engine = try await EngineFixtures.engine("gains", predictionCall: hold.call)
        let request = try EngineFixtures.request(for: mix)

        // As the job queue will: a utility task off the main actor. Polled
        // rather than awaited, because awaiting it from this (higher
        // priority) test would escalate it, and the engine's queue with it.
        let finished = OSAllocatedUnfairLock(initialState: false)
        let consumer = Task.detached(priority: .utility) {
            defer { finished.withLock { $0 = true } }
            _ = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request,
                                             keepAudio: false)
        }
        await waitUntil("the run to end") { finished.withLock { $0 } }
        _ = try await consumer.value

        #expect(hold.calls == 10)
        #expect(hold.labels == Array(repeating: CoreMLSeparationEngine.executorLabel, count: 10))
        #expect(!hold.labels.contains { $0.contains("cooperative") })
        #expect(!hold.calledOnMainThread)
        // The engine never raises its priority: utility, as its queue and its caller.
        #expect(hold.qos.map(\.rawValue) == Array(repeating: QOS_CLASS_UTILITY.rawValue, count: 10))
    }

    // MARK: The mix

    @Test func theMixIsByteForByteUntouchedByAFinishedACancelledAndAFailedRun() async throws {
        let mix = try await tenSegmentMix()
        let digest = try EngineFixtures.sha256(mix)
        let identity = FileIdentity(atPath: mix.path)
        let modified = try FileManager.default.attributesOfItem(atPath: mix.path)[.modificationDate] as? Date
        func expectUntouched(_ label: String) throws {
            #expect(try EngineFixtures.sha256(mix) == digest, "\(label)")
            #expect(FileIdentity(atPath: mix.path) == identity, "\(label)")
            #expect(try FileManager.default.attributesOfItem(atPath: mix.path)[.modificationDate] as? Date == modified,
                    "\(label)")
            #expect(EngineFixtures.openDescriptors(on: mix) == 0, "\(label)")
        }
        let request = try EngineFixtures.request(for: mix)

        let engine = try await EngineFixtures.engine("gains")
        _ = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request,
                                             keepAudio: false)
        try expectUntouched("finished")

        let cancelled = engine.separate(request)
        var iterator = cancelled.makeAsyncIterator()
        while let event = try await iterator.next() {
            if case .block = event { break }
        }
        await cancelled.cancel()
        try expectUntouched("cancelled")

        let failing = try await EngineFixtures.engine("gains", predictionCall: PredictionHold(failAt: 4).call)
        await #expect(throws: SeparationError.inferenceFailed(segment: 4)) {
            for try await _ in failing.separate(request) {}
        }
        try expectUntouched("failed")
    }
}

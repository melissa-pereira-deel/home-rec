//
//  FakeSeparationEngineTests.swift
//  HomeRecTests
//
//  The fake is what the queue and writer tests stand on, so its promises are
//  tested as if it were production code: exact-length contiguous blocks that
//  sum back to the mix, back-pressure (an unconsumed run does no work),
//  prompt cancellation, and each scripted failure surfacing as itself.
//

import Testing
import Foundation
@testable import HomeRec

@MainActor
struct FakeSeparationEngineTests {

    private func request(frames: Int64, rate: Double = 48_000, gain: Float = 1) -> SeparationRequest {
        SeparationRequest(
            mixURL: URL(fileURLWithPath: "/nonexistent/recording.wav"),
            frameCount: frames,
            sampleRate: rate,
            channelCount: 2,
            outputGain: gain
        )
    }

    private func collect(_ run: SeparationRun) async throws -> (blocks: [StemBlock], progress: [Double]) {
        var blocks: [StemBlock] = []
        var progress: [Double] = []
        for try await event in run {
            switch event {
            case .block(let block): blocks.append(block)
            case .progress(let phase, let fraction):
                #expect(phase == .separating)
                progress.append(fraction)
            }
        }
        return (blocks, progress)
    }

    // MARK: Output

    @Test(arguments: [Float(1), 0.5])
    func stemsSumBackToTheScaledMixAndCoverItExactly(gain: Float) async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 1000
        let engine = FakeSeparationEngine(script: script)
        // Not a multiple of the block size, so the last block is short.
        let request = request(frames: 4321, rate: 44_100, gain: gain)

        let (blocks, _) = try await collect(engine.separate(request))

        #expect(blocks.map(\.frameCount) == [1000, 1000, 1000, 1000, 321])
        var expectedStart: Int64 = 0
        for block in blocks {
            #expect(block.startFrame == expectedStart)
            #expect(block.sampleRate == 44_100)
            #expect(block.channelCount == 2)
            #expect(block.stems == Set(engine.stems))
            expectedStart = block.endFrame

            let mix = FakeSeparationEngine.syntheticMix(request, startFrame: block.startFrame, frameCount: block.frameCount)
            var worst: Float = 0
            for channel in 0..<2 {
                for frame in 0..<block.frameCount {
                    let sum = engine.stems.reduce(Float(0)) { $0 + block.samples[$1]![channel][frame] }
                    worst = max(worst, abs(sum - gain * mix[channel][frame]))
                }
            }
            #expect(worst <= 1e-6)
        }
        #expect(expectedStart == request.frameCount)
    }

    @Test func eachStemIsTheMixTimesItsOwnGain() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 64
        let engine = FakeSeparationEngine(script: script)
        let request = request(frames: 64)
        let (blocks, _) = try await collect(engine.separate(request))
        let block = try #require(blocks.first)
        let mix = FakeSeparationEngine.syntheticMix(request, startFrame: 0, frameCount: 64)
        // Distinct gains, so a stem swapped with another is caught.
        #expect(block.samples[.vocals]?[1][10] == 0.4 * mix[1][10])
        #expect(block.samples[.drums]?[1][10] == 0.3 * mix[1][10])
        #expect(block.samples[.bass]?[0][10] == 0.2 * mix[0][10])
        #expect(block.samples[.other]?[0][10] == 0.1 * mix[0][10])
    }

    @Test func progressRisesToOneOnlyAfterTheLastBlock() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 300
        let engine = FakeSeparationEngine(script: script)
        var events: [SeparationEvent] = []
        for try await event in engine.separate(request(frames: 1000)) { events.append(event) }

        let fractions = events.compactMap { event -> Double? in
            if case .progress(_, let fraction) = event { return fraction } else { return nil }
        }
        #expect(fractions == fractions.sorted())
        #expect(fractions.allSatisfy { (0...1).contains($0) })
        #expect(fractions.last == 1.0)
        if case .block = events.last { Issue.record("the last event should be progress 1.0, after the last block") }
        #expect(fractions.dropLast().allSatisfy { $0 < 1 })
    }

    @Test func injectedMixSourceIsUsed() async throws {
        var script = FakeSeparationEngine.Script()
        script.gains = [.vocals: 1]
        let engine = FakeSeparationEngine(script: script) { _, _, frames in
            [Array(repeating: 0.25, count: frames), Array(repeating: -0.25, count: frames)]
        }
        let (blocks, _) = try await collect(engine.separate(request(frames: 10)))
        #expect(blocks.first?.samples[.vocals]?[0].first == 0.25)
        #expect(blocks.first?.samples[.drums]?[1].first == 0)
    }

    // MARK: Back-pressure

    @Test func nothingIsComputedUntilTheConsumerPulls() async throws {
        let engine = FakeSeparationEngine()
        let run = engine.separate(request(frames: 48_000))
        var iterator = run.makeAsyncIterator()
        await settle()
        #expect(engine.blocksProduced == 0)

        _ = try await iterator.next()
        #expect(engine.blocksProduced == 1)
    }

    @Test func aConsumerThatStopsPullingStopsProduction() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        script.emitsProgress = false
        let engine = FakeSeparationEngine(script: script)
        let run = engine.separate(request(frames: 10_000))
        var iterator = run.makeAsyncIterator()
        _ = try await iterator.next()
        _ = try await iterator.next()

        await settle()
        #expect(engine.blocksProduced == 2)
        withExtendedLifetime(iterator) {}
    }

    // MARK: Cancellation

    @Test func cancellingAfterTheFirstBlockEndsTheRunBeforeTheNext() async throws {
        var script = FakeSeparationEngine.Script()
        script.emitsProgress = false
        let engine = FakeSeparationEngine(script: script)
        let run = engine.separate(request(frames: 48_000))
        let consumer = Task {
            var iterator = run.makeAsyncIterator()
            _ = try await iterator.next()
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await iterator.next()
        }
        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(engine.blocksProduced == 1)
        #expect(engine.ended == [.cancelled])
        #expect(engine.activeRuns == 0)
    }

    @Test func aRunParkedAtTheGateWaitsThenContinuesWhenReleased() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        script.emitsProgress = false
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 3)
        let run = engine.separate(request(frames: 600))
        let consumer = Task { try await collect(run).blocks.count }

        await waitUntil("the run to park before block 3") { engine.isParked }
        #expect(engine.blocksProduced == 3)

        engine.release()
        #expect(try await consumer.value == 6)
        #expect(engine.ended == [.finished])
        #expect(!engine.isParked)
    }

    @Test func cancellingAParkedRunEndsItWithoutProducingMore() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        script.emitsProgress = false
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 2)
        let run = engine.separate(request(frames: 600))
        let consumer = Task { try await collect(run) }

        await waitUntil("the run to park before block 2") { engine.isParked }
        consumer.cancel()

        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(engine.blocksProduced == 2)
        #expect(!engine.isParked)
        #expect(engine.ended == [.cancelled])
    }

    @Test func aSecondPullerOfTheSameRunIsRefusedWithoutDisturbingTheFirst() async throws {
        var script = FakeSeparationEngine.Script()
        script.emitsProgress = false
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 0)
        let run = engine.separate(request(frames: 10))
        let first = Task {
            var iterator = run.makeAsyncIterator()
            return try await iterator.next()
        }
        await waitUntil("the first pull to park") { engine.isParked }

        var second = run.makeAsyncIterator()
        await #expect(throws: SeparationError.busy) { try await second.next() }

        engine.release()
        let event = try await first.value
        guard case .block(let block) = event else {
            Issue.record("expected the parked pull to deliver its block, got \(String(describing: event))")
            return
        }
        #expect(block.frameCount == 10)
    }

    // MARK: Scripted failures

    @Test func anInjectedFailureSurfacesAtItsBlock() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        script.failure = .init(block: 2, error: .nonFiniteOutput(segment: 2))
        let engine = FakeSeparationEngine(script: script)

        await #expect(throws: SeparationError.nonFiniteOutput(segment: 2)) {
            _ = try await collect(engine.separate(request(frames: 1000)))
        }
        #expect(engine.blocksProduced == 2)
        #expect(engine.ended == [.failed(.nonFiniteOutput(segment: 2))])
    }

    @Test func silentInputFailsBeforeAnyBlock() async throws {
        var script = FakeSeparationEngine.Script()
        script.silentInput = true
        let engine = FakeSeparationEngine(script: script)

        await #expect(throws: SeparationError.silentInput) {
            _ = try await collect(engine.separate(request(frames: 1000)))
        }
        #expect(engine.blocksProduced == 0)
        #expect(SeparationError.silentInput.disposition == .skip)
    }

    @Test func aBeforeBlockHookCanFailTheRun() async throws {
        struct NotPermitted: Error {}
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script, beforeBlock: { index in
            if index == 1 { throw NotPermitted() }
        })
        await #expect(throws: NotPermitted.self) {
            _ = try await collect(engine.separate(request(frames: 1000)))
        }
        #expect(engine.blocksProduced == 1)
    }

    // MARK: One run at a time

    @Test func aSecondConcurrentRunIsBusyAndTheFirstIsUndisturbed() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        let first = engine.separate(request(frames: 300))
        let second = engine.separate(request(frames: 300))

        await #expect(throws: SeparationError.busy) { _ = try await collect(second) }
        #expect(try await collect(first).blocks.count == 3)
        #expect(engine.runsStarted == 2)
        #expect(engine.maxConcurrentActiveRuns == 1)
        #expect(engine.ended == [.failed(.busy), .finished])
    }

    @Test func aRunDroppedUnconsumedFreesTheEngine() async throws {
        let engine = FakeSeparationEngine()
        do { _ = engine.separate(request(frames: 100)) }
        #expect(engine.ended == [.abandoned])
        #expect(engine.activeRuns == 0)

        let (blocks, _) = try await collect(engine.separate(request(frames: 100)))
        #expect(blocks.count == 1)
    }

    @Test func anEmptyRequestIsUnsupported() async throws {
        let engine = FakeSeparationEngine()
        await #expect(throws: SeparationError.unsupportedInput("empty or malformed request")) {
            _ = try await collect(engine.separate(request(frames: 0)))
        }
    }
}

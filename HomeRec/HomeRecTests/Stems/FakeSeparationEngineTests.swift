//
//  FakeSeparationEngineTests.swift
//  HomeRecTests
//
//  The fake is what the queue and writer tests stand on, so its promises are
//  tested as if it were production code: exact-length contiguous blocks that
//  sum back to the mix, back-pressure (an unconsumed run does no work),
//  prompt cancellation, the busy rule an actor engine can implement, cleanup
//  completed before a consumer sees the end, and each scripted failure
//  surfacing as itself.
//

import Testing
import Foundation
import os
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

    private func collect(_ run: SeparationRun) async throws -> (blocks: [StemBlock], progress: [SeparationEvent]) {
        var blocks: [StemBlock] = []
        var progress: [SeparationEvent] = []
        for try await event in run {
            if case .block(let block) = event { blocks.append(block) } else { progress.append(event) }
        }
        return (blocks, progress)
    }

    /// Skips progress events, so tests can count units of work.
    private func nextBlock(_ iterator: inout SeparationRun.Iterator) async throws -> StemBlock? {
        while let event = try await iterator.next() {
            if case .block(let block) = event { return block }
        }
        return nil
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

    @Test func progressStartsWithAnalysisAndRisesToOneOnlyAfterTheLastBlock() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 300
        let engine = FakeSeparationEngine(script: script)
        var events: [SeparationEvent] = []
        for try await event in engine.separate(request(frames: 1000)) { events.append(event) }

        #expect(events.first == .progress(.analysing, fraction: 0))
        let fractions = events.compactMap { event -> Double? in
            if case .progress(_, let fraction) = event { return fraction } else { return nil }
        }
        #expect(fractions == fractions.sorted())
        #expect(fractions.allSatisfy { (0...1).contains($0) })
        #expect(fractions.last == 1.0)
        if case .block = events.last { Issue.record("the last event should be progress 1.0, after the last block") }
        #expect(fractions.dropLast().allSatisfy { $0 < 1 })
    }

    @Test func analysingProgressCanBeTurnedOff() async throws {
        var script = FakeSeparationEngine.Script()
        script.emitsAnalysingProgress = false
        let engine = FakeSeparationEngine(script: script)
        var iterator = engine.separate(request(frames: 10)).makeAsyncIterator()
        guard case .block = try await iterator.next() else {
            Issue.record("expected the first event to be a block")
            return
        }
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
        #expect(engine.activeRuns == 0)

        _ = try await nextBlock(&iterator)
        #expect(engine.blocksProduced == 1)
    }

    @Test func aConsumerThatStopsPullingStopsProduction() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        let run = engine.separate(request(frames: 10_000))
        var iterator = run.makeAsyncIterator()
        _ = try await nextBlock(&iterator)
        _ = try await nextBlock(&iterator)

        await settle()
        #expect(engine.blocksProduced == 2)
        #expect(engine.unitsStarted == 2)
        withExtendedLifetime(iterator) {}
    }

    // MARK: Cancellation

    @Test func cancellingAfterTheFirstBlockEndsTheRunBeforeTheNext() async throws {
        let engine = FakeSeparationEngine()
        let run = engine.separate(request(frames: 48_000))
        let consumer = Task {
            var iterator = run.makeAsyncIterator()
            _ = try await nextBlock(&iterator)
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await iterator.next()
        }
        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(engine.blocksProduced == 1)
        #expect(engine.ended == [.cancelled])
        #expect(engine.activeRuns == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRunParkedAtTheGateWaitsThenContinuesWhenReleased() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 3)
        let run = engine.separate(request(frames: 600))
        let consumer = Task { try await collect(run).blocks.count }

        await waitUntil("the run to park before block 3") { engine.isParked }
        #expect(engine.blocksProduced == 3)
        #expect(engine.unitsStarted == 3)

        engine.release()
        #expect(try await consumer.value == 6)
        #expect(engine.ended == [.finished])
        #expect(!engine.isParked)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAParkedRunEndsItWithoutStartingTheUnit() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 2)
        let run = engine.separate(request(frames: 600))
        let consumer = Task { try await collect(run) }

        await waitUntil("the run to park before block 2") { engine.isParked }
        consumer.cancel()

        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(engine.unitsStarted == 2)
        #expect(engine.blocksProduced == 2)
        #expect(!engine.isParked)
        #expect(engine.ended == [.cancelled])
    }

    /// Models a Core ML prediction: once started it runs to the end, and the
    /// cancellation is noticed only afterwards.
    @Test(.timeLimit(.minutes(1)))
    func anUninterruptibleUnitFinishesBeforeCancellationIsNoticed() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 1, ignoresCancellation: true)
        let run = engine.separate(request(frames: 600))
        let consumerEnded = OSAllocatedUnfairLock(initialState: false)
        let consumer = Task {
            defer { consumerEnded.withLock { $0 = true } }
            return try await collect(run)
        }

        await waitUntil("the run to park inside unit 1") { engine.isParked }
        #expect(engine.unitsStarted == 2)
        consumer.cancel()
        await settle()
        #expect(engine.isParked)
        #expect(!consumerEnded.withLock { $0 })

        engine.release()
        await #expect(throws: CancellationError.self) { try await consumer.value }
        // The unit completed, its block was discarded, and nothing more started.
        #expect(engine.blocksProduced == 2)
        #expect(engine.unitsStarted == 2)
        #expect(engine.ended == [.cancelled])
    }

    // MARK: Cleanup

    @Test(.timeLimit(.minutes(1)))
    func theConsumerSeesTheEndOnlyAfterTheEngineHasCleanedUp() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        engine.holdCleanup()
        let run = engine.separate(request(frames: 300))
        let consumerEnded = OSAllocatedUnfairLock(initialState: false)
        let consumer = Task {
            defer { consumerEnded.withLock { $0 = true } }
            return try await collect(run).blocks.count
        }

        await waitUntil("the run's cleanup to start") { engine.isCleaningUp }
        await settle()
        #expect(!consumerEnded.withLock { $0 })
        #expect(engine.activeRuns == 1)

        engine.releaseCleanup()
        #expect(try await consumer.value == 3)
        #expect(engine.activeRuns == 0)
        #expect(engine.ended == [.finished])
    }

    /// The writer's second pass starts as soon as the first returns nil. That
    /// must never hit `.busy`, because the end is seen only after cleanup.
    @Test func backToBackRunsAreNeverBusy() async throws {
        let engine = FakeSeparationEngine()
        for _ in 0..<5 {
            #expect(try await collect(engine.separate(request(frames: 5000))).blocks.count == 2)
        }
        #expect(engine.ended == Array(repeating: .finished, count: 5))
    }

    @Test(.timeLimit(.minutes(1)))
    func twoCleanupsHeldAtOnceAreBothReleased() async throws {
        var script = FakeSeparationEngine.Script()
        script.rejectsConcurrentRuns = false
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        engine.holdCleanup()
        let runs = [engine.separate(request(frames: 100)), engine.separate(request(frames: 100))]
        let consumers = runs.map { run in Task { try await collect(run).blocks.count } }

        await waitUntil("both cleanups to be held") { engine.cleanupsHeld == 2 }
        engine.releaseCleanup()
        for consumer in consumers { #expect(try await consumer.value == 1) }
        #expect(engine.ended == [.finished, .finished])
    }

    // MARK: cancel()

    private struct DiskFull: Error {}

    /// The writer's loop, failing after its first block. Returns once it has
    /// left the loop; with `cancelsRun` it first awaits `run.cancel()`, as the
    /// contract requires.
    private func writerFailingAfterFirstBlock(engine: FakeSeparationEngine, cancelsRun: Bool) async {
        let run = engine.separate(request(frames: 10_000))
        do {
            for try await event in run {
                if case .block = event { throw DiskFull() }
            }
        } catch {
            if cancelsRun { await run.cancel() }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelAfterAPartialReadAwaitsCleanupAndFreesTheEngine() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        let run = engine.separate(request(frames: 1000))
        var iterator = run.makeAsyncIterator()
        _ = try await nextBlock(&iterator)

        engine.holdCleanup()
        let cancelReturned = OSAllocatedUnfairLock(initialState: false)
        let canceller = Task {
            await run.cancel()
            cancelReturned.withLock { $0 = true }
        }
        await waitUntil("the cleanup to be held") { engine.isCleaningUp }
        await settle()
        #expect(!cancelReturned.withLock { $0 })

        engine.releaseCleanup()
        await canceller.value
        #expect(engine.ended == [.cancelled])
        #expect(engine.activeRuns == 0)
        await #expect(throws: CancellationError.self) { try await iterator.next() }

        let (blocks, _) = try await collect(engine.separate(request(frames: 100)))
        #expect(blocks.count == 1)
    }

    /// The hole `cancel()` closes, kept as a negative test: a writer that
    /// leaves its loop and just drops the run leaves cleanup to a detached
    /// task, so a next run pulled before it ran is refused. Holding the
    /// cleanup makes the interleaving deterministic.
    @Test(.timeLimit(.minutes(1)))
    func aWriterThatDropsTheRunWithoutCancellingCanLeaveTheEngineBusy() async throws {
        let engine = FakeSeparationEngine()
        engine.holdCleanup()
        await writerFailingAfterFirstBlock(engine: engine, cancelsRun: false)
        await waitUntil("the dropped run's cleanup to be held") { engine.isCleaningUp }

        let next = Task { try await collect(engine.separate(request(frames: 100))) }
        // The refused run's own cleanup is held too: two held at once.
        await waitUntil("both cleanups to be held") { engine.cleanupsHeld == 2 }
        engine.releaseCleanup()
        await #expect(throws: SeparationError.busy) { _ = try await next.value }
        let ended = engine.ended
        #expect(ended.count == 2 && ended.contains(.abandoned) && ended.contains(.failed(.busy)))
    }

    @Test func aWriterThatCancelsTheRunLeavesTheEngineFreeForTheNext() async throws {
        let engine = FakeSeparationEngine()
        await writerFailingAfterFirstBlock(engine: engine, cancelsRun: true)
        #expect(engine.activeRuns == 0)

        let (blocks, _) = try await collect(engine.separate(request(frames: 100)))
        #expect(blocks.count == 1)
        #expect(engine.ended == [.cancelled, .finished])
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelRacingAParkedPullStopsItAndReturnsAfterCleanup() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 2)
        let run = engine.separate(request(frames: 600))
        let consumer = Task { try await collect(run) }
        await waitUntil("the run to park before block 2") { engine.isParked }

        await run.cancel()
        #expect(engine.ended == [.cancelled])
        #expect(engine.activeRuns == 0)
        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(engine.unitsStarted == 2)
        #expect(!engine.isParked)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelRacingAnUninterruptibleUnitWaitsForItToFinish() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 1, ignoresCancellation: true)
        let run = engine.separate(request(frames: 600))
        let consumer = Task { try await collect(run) }
        await waitUntil("the run to park inside unit 1") { engine.isParked }

        let cancelReturned = OSAllocatedUnfairLock(initialState: false)
        let canceller = Task {
            await run.cancel()
            cancelReturned.withLock { $0 = true }
        }
        await settle()
        #expect(engine.isParked)
        #expect(!cancelReturned.withLock { $0 })

        engine.release()
        await canceller.value
        #expect(engine.ended == [.cancelled])
        await #expect(throws: CancellationError.self) { try await consumer.value }
        // The unit ran to its end; its block was discarded.
        #expect(engine.blocksProduced == 2)
        #expect(engine.unitsStarted == 2)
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

    @Test func silentInputFailsAfterAnalysisAndBeforeAnyBlock() async throws {
        var script = FakeSeparationEngine.Script()
        script.silentInput = true
        let engine = FakeSeparationEngine(script: script)
        var iterator = engine.separate(request(frames: 1000)).makeAsyncIterator()

        #expect(try await iterator.next() == .progress(.analysing, fraction: 0))
        await #expect(throws: SeparationError.silentInput) { try await iterator.next() }
        #expect(engine.blocksProduced == 0)
        #expect(engine.unitsStarted == 0)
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

    @Test func separateNeverMarksTheEngineBusy() {
        let engine = FakeSeparationEngine()
        let runs = (0..<3).map { _ in engine.separate(request(frames: 100)) }
        #expect(engine.runsStarted == 3)
        #expect(engine.activeRuns == 0)
        withExtendedLifetime(runs) {}
    }

    @Test func aRunFirstPulledWhileAnotherIsActiveIsBusyAndTheFirstIsUndisturbed() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 100
        let engine = FakeSeparationEngine(script: script)
        let first = engine.separate(request(frames: 300))
        let second = engine.separate(request(frames: 300))

        var firstIterator = first.makeAsyncIterator()
        _ = try await firstIterator.next()
        #expect(engine.activeRuns == 1)

        await #expect(throws: SeparationError.busy) { _ = try await collect(second) }
        var blocks = 0
        while try await nextBlock(&firstIterator) != nil { blocks += 1 }
        #expect(blocks == 3)
        #expect(engine.ended == [.failed(.busy), .finished])
        #expect(engine.activeRuns == 0)
    }

    @Test func overlappingRunsAreVisibleWhenNotRejected() async throws {
        var script = FakeSeparationEngine.Script()
        script.rejectsConcurrentRuns = false
        let engine = FakeSeparationEngine(script: script)
        var first = engine.separate(request(frames: 100)).makeAsyncIterator()
        var second = engine.separate(request(frames: 100)).makeAsyncIterator()
        _ = try await first.next()
        _ = try await second.next()
        #expect(engine.maxConcurrentActiveRuns == 2)
        withExtendedLifetime((first, second)) {}
    }

    @Test func aRunDroppedUnconsumedFreesTheEngine() async throws {
        let engine = FakeSeparationEngine()
        do {
            var iterator = engine.separate(request(frames: 10_000)).makeAsyncIterator()
            _ = try await nextBlock(&iterator)
            withExtendedLifetime(iterator) { #expect(engine.activeRuns == 1) }
        }
        await waitUntil("the abandoned run's cleanup") { engine.ended == [.abandoned] }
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

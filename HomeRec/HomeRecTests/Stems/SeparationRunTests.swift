//
//  SeparationRunTests.swift
//  HomeRecTests
//
//  `SeparationRun` is the part of the seam every engine inherits, so its
//  guarantees are tested here with hand-written `produce` closures,
//  independent of any engine:
//  - cancellation is an error, never a clean finish;
//  - the ending is sticky, so a retry on the same run can't look like success;
//  - only one iterator may pull;
//  - the engine's cleanup has completed before the consumer sees the end;
//  - the engine hears exactly once, however the run ends.
//

import Testing
import Foundation
import os
@testable import HomeRec

struct SeparationRunTests {

    /// Counts `produce` calls and records each termination, after a cleanup
    /// that takes many hops, so a consumer that saw the end before the
    /// cleanup completed would see `ended` still empty.
    private final class Probe: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (produced: 0, ended: [String]()))
        var produced: Int { state.withLock { $0.produced } }
        var ended: [String] { state.withLock { $0.ended } }

        /// A run of `count` progress events; `produce` call `failAt`
        /// (zero-based) throws `error` instead.
        func makeRun(count: Int, failAt: Int? = nil, error: any Error = SeparationError.inferenceFailed(segment: 1)) -> SeparationRun {
            makeRun { index in
                if index == failAt { throw error }
                guard index < count else { return nil }
                return .progress(.separating, fraction: Double(index + 1) / Double(count))
            }
        }

        func makeRun(_ body: @escaping @Sendable (Int) async throws -> SeparationEvent?) -> SeparationRun {
            SeparationRun(
                produce: { [self] in
                    let index = state.withLock { state -> Int in
                        defer { state.produced += 1 }
                        return state.produced
                    }
                    return try await body(index)
                },
                onTermination: { [self] termination in
                    for _ in 0..<50 { await Task.yield() }
                    let name: String
                    switch termination {
                    case .finished: name = "finished"
                    case .cancelled: name = "cancelled"
                    case .abandoned: name = "abandoned"
                    case .failed(let error): name = "failed(\(error))"
                    }
                    state.withLock { $0.ended.append(name) }
                }
            )
        }
    }

    private struct OtherError: Error, Equatable {}

    // MARK: Laziness

    @MainActor
    @Test func nothingIsProducedBeforeTheFirstPull() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 3)
        var iterator = run.makeAsyncIterator()
        // Gives any eagerly started producer task the chance to run.
        await settle()
        #expect(probe.produced == 0)
        _ = try await iterator.next()
        #expect(probe.produced == 1)
    }

    // MARK: Sticky endings

    @Test func aFinishedRunKeepsReturningNilWithoutProducing() async throws {
        let probe = Probe()
        var iterator = probe.makeRun(count: 2).makeAsyncIterator()
        var events = 0
        while try await iterator.next() != nil { events += 1 }
        #expect(events == 2)
        #expect(probe.ended == ["finished"])

        #expect(try await iterator.next() == nil)
        #expect(probe.produced == 3)
        #expect(probe.ended == ["finished"])
    }

    @Test func aFailedRunRethrowsTheSameErrorOnEveryLaterPull() async throws {
        let probe = Probe()
        var iterator = probe.makeRun(count: 5, failAt: 1).makeAsyncIterator()
        _ = try await iterator.next()
        await #expect(throws: SeparationError.inferenceFailed(segment: 1)) { try await iterator.next() }
        await #expect(throws: SeparationError.inferenceFailed(segment: 1)) { try await iterator.next() }
        #expect(probe.produced == 2)
        #expect(probe.ended == ["failed(inferenceFailed(segment: 1))"])
    }

    /// `AsyncThrowingStream(unfolding:)` finishes *normally* here, which would
    /// let a writer commit a partial set of blocks.
    @Test func cancellingBetweenPullsThrowsNowAndOnEveryLaterPull() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 5)
        let consumer = Task { () -> [Bool] in
            var iterator = run.makeAsyncIterator()
            _ = try await iterator.next()
            withUnsafeCurrentTask { $0?.cancel() }
            var threw: [Bool] = []
            for _ in 0..<2 {
                do { _ = try await iterator.next(); threw.append(false) } catch is CancellationError { threw.append(true) }
            }
            return threw
        }
        #expect(try await consumer.value == [true, true])
        #expect(probe.produced == 1)
        #expect(probe.ended == ["cancelled"])
    }

    @Test func aRunWhoseConsumerWasCancelledStaysCancelledForAnyLaterPull() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 5)
        var iterator = run.makeAsyncIterator()
        let cancelled = Task { [iterator] in
            var iterator = iterator
            withUnsafeCurrentTask { $0?.cancel() }
            return try await iterator.next()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        // A retry from a task that is not cancelled must not look like a finish.
        await #expect(throws: CancellationError.self) { try await iterator.next() }
        #expect(probe.produced == 0)
        #expect(probe.ended == ["cancelled"])
    }

    // MARK: Cancellation

    @Test func cancellationBeforeTheFirstPullProducesNothing() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 3)
        let consumer = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var iterator = run.makeAsyncIterator()
            return try await iterator.next()
        }
        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(probe.produced == 0)
        #expect(probe.ended == ["cancelled"])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func aUnitThatCompletesAfterCancellationIsDiscardedAndEndsCancelled() async throws {
        let gate = Gate()
        let probe = Probe()
        // `Gate.wait` ignores cancellation, like a model prediction.
        let run = probe.makeRun { _ in
            await gate.wait()
            return .progress(.separating, fraction: 0.5)
        }
        let consumer = Task {
            var iterator = run.makeAsyncIterator()
            return try await iterator.next()
        }
        await waitUntil("the unit to be in flight") { gate.isWaiting }
        consumer.cancel()
        gate.release()
        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(probe.produced == 1)
        #expect(probe.ended == ["cancelled"])
    }

    @Test func produceThrowingCancellationEndsCancelled() async throws {
        let probe = Probe()
        var iterator = probe.makeRun(count: 3, failAt: 0, error: CancellationError()).makeAsyncIterator()
        await #expect(throws: CancellationError.self) { try await iterator.next() }
        #expect(probe.ended == ["cancelled"])
    }

    /// Core ML may throw its own error when cancelled. A paused job must not
    /// be reported to the queue as a failure it might retry or skip.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func anotherErrorThrownWhileCancelledIsReportedAsCancellation() async throws {
        let gate = Gate()
        let probe = Probe()
        let run = probe.makeRun { _ in
            await gate.wait()
            throw OtherError()
        }
        let consumer = Task {
            var iterator = run.makeAsyncIterator()
            return try await iterator.next()
        }
        await waitUntil("the unit to be in flight") { gate.isWaiting }
        consumer.cancel()
        gate.release()
        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(probe.ended == ["cancelled"])
    }

    // MARK: Cleanup before the end is seen

    enum EndKind: CaseIterable, Sendable { case finished, failed, cancelled }

    @Test(arguments: EndKind.allCases)
    func theEngineHasCleanedUpBeforeTheConsumerSeesTheEnd(_ kind: EndKind) async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 0, failAt: kind == .failed ? 0 : nil, error: OtherError())
        let consumer = Task {
            if kind == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            var iterator = run.makeAsyncIterator()
            _ = try? await iterator.next()
            // Read in the same task, right after the pull returned or threw.
            return probe.ended
        }
        let expected = switch kind {
        case .finished: "finished"
        case .failed: "failed(\(OtherError()))"
        case .cancelled: "cancelled"
        }
        #expect(await consumer.value == [expected])
    }

    // MARK: cancel()

    @Test func cancelOnANeverPulledRunEndsItWithoutProducing() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 3)
        await run.cancel()
        // `cancel()` returned only after the cleanup completed.
        #expect(probe.ended == ["cancelled"])
        var iterator = run.makeAsyncIterator()
        await #expect(throws: CancellationError.self) { try await iterator.next() }
        #expect(probe.produced == 0)
    }

    @Test func cancelOnAFinishedRunChangesNothing() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 1)
        var iterator = run.makeAsyncIterator()
        while try await iterator.next() != nil {}
        await run.cancel()
        #expect(try await iterator.next() == nil)
        #expect(probe.ended == ["finished"])
    }

    @Test func cancelOnAFailedRunKeepsTheFailure() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 3, failAt: 0)
        var iterator = run.makeAsyncIterator()
        _ = try? await iterator.next()
        await run.cancel()
        await #expect(throws: SeparationError.inferenceFailed(segment: 1)) { try await iterator.next() }
        #expect(probe.ended == ["failed(inferenceFailed(segment: 1))"])
    }

    @Test func cancellingTwiceEndsTheRunOnce() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 3)
        var iterator = run.makeAsyncIterator()
        _ = try await iterator.next()
        await run.cancel()
        await run.cancel()
        #expect(probe.ended == ["cancelled"])
        await #expect(throws: CancellationError.self) { try await iterator.next() }
    }

    @Test func concurrentCancelsAllReturnAfterTheOneCleanup() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 3)
        let seen = await withTaskGroup(of: [String].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await run.cancel()
                    return probe.ended
                }
            }
            return await group.reduce(into: [[String]]()) { $0.append($1) }
        }
        #expect(seen.allSatisfy { $0 == ["cancelled"] })
    }

    // MARK: One consumer

    @Test func onlyTheFirstIteratorMayPull() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 2)
        var first = run.makeAsyncIterator()
        var second = run.makeAsyncIterator()

        await #expect(throws: SeparationError.busy) { try await second.next() }
        while try await first.next() != nil {}
        await #expect(throws: SeparationError.busy) { try await second.next() }
        #expect(probe.produced == 3)
        #expect(probe.ended == ["finished"])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func anOverlappingPullIsRefusedWithoutDisturbingTheOneInProgress() async throws {
        let gate = Gate()
        let probe = Probe()
        let run = probe.makeRun { index in
            if index == 0 { await gate.wait() }
            return index == 0 ? .progress(.separating, fraction: 1) : nil
        }
        let iterator = run.makeAsyncIterator()
        let first = Task { [iterator] in
            var iterator = iterator
            return try await iterator.next()
        }
        await waitUntil("the first pull to be in progress") { gate.isWaiting }

        var overlapping = iterator
        await #expect(throws: SeparationError.busy) { try await overlapping.next() }

        gate.release()
        #expect(try await first.value == .progress(.separating, fraction: 1))
        #expect(probe.produced == 1)
        #expect(probe.ended.isEmpty)
    }

    // MARK: Abandonment

    @MainActor
    @Test func aRunDroppedBeforeAnyPullIsReportedAbandoned() async {
        let probe = Probe()
        do { _ = probe.makeRun(count: 3) }
        await waitUntil("the abandoned run's cleanup") { probe.ended == ["abandoned"] }
        #expect(probe.produced == 0)
    }

    @MainActor
    @Test func aRunDroppedMidwayIsReportedAbandonedOnce() async throws {
        let probe = Probe()
        do {
            var iterator = probe.makeRun(count: 3).makeAsyncIterator()
            _ = try await iterator.next()
            // Without this the optimiser may release the iterator right after
            // its last use, before the assertion.
            withExtendedLifetime(iterator) { #expect(probe.ended.isEmpty) }
        }
        await waitUntil("the abandoned run's cleanup") { probe.ended == ["abandoned"] }
        await settle()
        #expect(probe.ended == ["abandoned"])
    }

    // MARK: Stress (for Thread Sanitizer)

    /// Many runs pulled, cancelled, overlapped and dropped at once. Each must
    /// end exactly once. Its real value is under TSan.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func concurrentPullsCancelsAndDropsEndEachRunExactlyOnce() async throws {
        let runs = 200
        let terminations = OSAllocatedUnfairLock(initialState: [Int](repeating: 0, count: runs))
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<runs {
                let run = SeparationRun(
                    produce: {
                        await Task.yield()
                        return .progress(.separating, fraction: 0.5)
                    },
                    onTermination: { _ in
                        await Task.yield()
                        terminations.withLock { $0[index] += 1 }
                    }
                )
                let iterator = run.makeAsyncIterator()
                let consumer = Task.detached { [iterator] in
                    var iterator = iterator
                    for _ in 0..<(index % 7) { _ = try? await iterator.next() }
                }
                if index % 4 == 1 {
                    group.addTask { await run.cancel() }
                }
                group.addTask {
                    // An overlapping pull on a copy of the same iterator.
                    var copy = iterator
                    _ = try? await copy.next()
                }
                group.addTask {
                    for _ in 0..<(index % 5) { await Task.yield() }
                    if index % 3 == 0 { consumer.cancel() }
                    _ = await consumer.result
                }
            }
        }
        await waitUntil("every run to end") { terminations.withLock { $0.allSatisfy { $0 >= 1 } } }
        await settle()
        #expect(terminations.withLock { $0.allSatisfy { $0 == 1 } })
    }
}

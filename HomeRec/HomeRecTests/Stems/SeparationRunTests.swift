//
//  SeparationRunTests.swift
//  HomeRecTests
//
//  `SeparationRun` is the part of the seam every engine inherits, so its
//  guarantees are tested here with a hand-written `produce`, independent of
//  any engine: cancellation between pulls is an error (never a clean finish),
//  nothing runs after the run ends, and the engine hears exactly once, however
//  the run ends.
//

import Testing
import Foundation
import os
@testable import HomeRec

struct SeparationRunTests {

    /// A run of `count` progress events that counts how often it was asked to
    /// produce and records how it ended.
    private final class Probe: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (produced: 0, ended: [String]()))
        var produced: Int { state.withLock { $0.produced } }
        var ended: [String] { state.withLock { $0.ended } }

        func makeRun(count: Int, failAt: Int? = nil) -> SeparationRun {
            SeparationRun(
                produce: { [self] in
                    let index = state.withLock { state -> Int in
                        defer { state.produced += 1 }
                        return state.produced
                    }
                    if index == failAt { throw SeparationError.inferenceFailed(segment: index) }
                    guard index < count else { return nil }
                    return .progress(.separating, fraction: Double(index + 1) / Double(count))
                },
                onTermination: { [self] termination in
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

    @Test func aCompleteRunFinishesOnceAndThenStaysFinished() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 2)
        var events: [SeparationEvent] = []
        for try await event in run { events.append(event) }
        #expect(events.count == 2)
        #expect(probe.ended == ["finished"])

        // Single-pass: a second iteration gets nothing and asks for nothing.
        var again = run.makeAsyncIterator()
        #expect(try await again.next() == nil)
        #expect(probe.produced == 3)
        #expect(probe.ended == ["finished"])
    }

    /// `AsyncThrowingStream(unfolding:)` finishes *normally* here, which would
    /// let a writer commit a partial set of blocks.
    @Test func cancellingBetweenPullsThrowsInsteadOfFinishing() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 5)
        let consumer = Task {
            var iterator = run.makeAsyncIterator()
            _ = try await iterator.next()
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await iterator.next()
        }
        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(probe.produced == 1)
        #expect(probe.ended == ["cancelled"])
    }

    @Test func aUnitThatCompletesAfterCancellationIsDiscarded() async throws {
        let produced = OSAllocatedUnfairLock(initialState: 0)
        let run = SeparationRun(produce: {
            produced.withLock { $0 += 1 }
            // The consumer is cancelled while this unit is in flight.
            withUnsafeCurrentTask { $0?.cancel() }
            return .progress(.separating, fraction: 0.5)
        })
        let consumer = Task {
            var iterator = run.makeAsyncIterator()
            return try await iterator.next()
        }
        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(produced.withLock { $0 } == 1)
    }

    @Test func aFailureEndsTheRunAndIsNotRetriedByTheNextPull() async throws {
        let probe = Probe()
        let run = probe.makeRun(count: 5, failAt: 1)
        var iterator = run.makeAsyncIterator()
        _ = try await iterator.next()
        await #expect(throws: SeparationError.inferenceFailed(segment: 1)) { try await iterator.next() }
        #expect(try await iterator.next() == nil)
        #expect(probe.produced == 2)
        #expect(probe.ended == ["failed(inferenceFailed(segment: 1))"])
    }

    @Test func aRunDroppedBeforeAnyPullIsReportedAbandoned() {
        let probe = Probe()
        do { _ = probe.makeRun(count: 3) }
        #expect(probe.ended == ["abandoned"])
        #expect(probe.produced == 0)
    }

    @Test func aRunDroppedMidwayIsReportedAbandonedOnce() async throws {
        let probe = Probe()
        do {
            var iterator = probe.makeRun(count: 3).makeAsyncIterator()
            _ = try await iterator.next()
            // Without this the optimiser may release the iterator right after
            // its last use, before the assertion.
            withExtendedLifetime(iterator) { #expect(probe.ended.isEmpty) }
        }
        #expect(probe.ended == ["abandoned"])
    }
}

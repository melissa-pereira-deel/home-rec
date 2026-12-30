//
//  FakeStemAttemptPerformer.swift
//  HomeRecTests
//
//  A scriptable `StemAttemptPerforming` for the runner tests, standing in for
//  the stem writer's render job.
//
//  It drives the engine exactly as the contract asks (one run, read to its end
//  or cancelled before leaving), forwards progress, and writes one tiny file
//  per stem into the temporary folder so a commit has something real to
//  rename. It can choose a gain, fail after the run, and hold before
//  returning, ignoring cancellation, which is how a test makes finished stems
//  arrive after a take has started.
//
//  Everything a test reads is behind one lock and readable synchronously.
//

import Foundation
import os
import Testing
@testable import HomeRec

nonisolated final class FakeStemAttemptPerformer: StemAttemptPerforming {

    struct Script: Sendable {
        /// Reported before the run starts, as the writer does after its
        /// measuring pass, so a paused attempt still leaves a gain behind.
        var gainBeforeRun: Float?
        var clampedSamples = 0
        var engineRuns = 1
        /// Thrown after the run has ended cleanly.
        var errorAfterRun: (any Error)?
        var writesFiles = true
    }

    private struct State: Sendable {
        var script: Script
        var performs = 0
        var works: [StemAttemptWork] = []
        var reports: [@Sendable (StemAttemptReport) -> Void] = []
        var firstBlockStarts: [Int64] = []
        var holdArmed = false
        var held: CheckedContinuation<Void, Never>?
        var holdReleased = false
        var priorities: [TaskPriority] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(script: Script = Script()) {
        state = OSAllocatedUnfairLock(initialState: State(script: script))
    }

    // MARK: Control

    func update(_ change: @Sendable (inout Script) -> Void) {
        state.withLock { change(&$0.script) }
    }

    /// The next attempt, once its run has ended, waits until `releaseHold()`
    /// and ignores cancellation while it waits.
    func holdNextBeforeReturning() {
        state.withLock {
            $0.holdArmed = true
            $0.holdReleased = false
        }
    }

    func releaseHold() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.holdReleased = true
            state.holdArmed = false
            defer { state.held = nil }
            return state.held
        }
        waiter?.resume()
    }

    // MARK: Observation

    var performs: Int { state.withLock { $0.performs } }
    var works: [StemAttemptWork] { state.withLock { $0.works } }
    var isHolding: Bool { state.withLock { $0.held != nil } }
    /// `Task.currentPriority` as each attempt began and as its run ended,
    /// escalation included.
    var priorities: [TaskPriority] { state.withLock { $0.priorities } }
    /// The start frame of each attempt's first block.
    var firstBlockStarts: [Int64] { state.withLock { $0.firstBlockStarts } }

    /// Sends a report through attempt `index`'s closure, as a late report
    /// from that attempt would arrive.
    func sendLate(_ report: StemAttemptReport, fromAttempt index: Int) {
        let send = state.withLock { $0.reports[index] }
        send(report)
    }

    // MARK: StemAttemptPerforming

    @concurrent
    func perform(
        _ work: StemAttemptWork,
        report: @escaping @Sendable (StemAttemptReport) -> Void
    ) async throws -> StemAttemptOutput {
        // The runner calls from the main actor; a performer must never run there.
        #expect(pthread_main_np() == 0, "the performer ran on the main thread")
        let priority = Task.currentPriority
        let script = state.withLock { state -> Script in
            state.priorities.append(priority)
            state.performs += 1
            state.works.append(work)
            state.reports.append(report)
            return state.script
        }
        if let gain = script.gainBeforeRun { report(.gainChosen(gain)) }

        let run = work.engine.separate(work.request)
        var sawFirstBlock = false
        do {
            for try await event in run {
                switch event {
                case .progress(_, let fraction):
                    report(.progress(fraction))
                case .block(let block):
                    if !sawFirstBlock {
                        sawFirstBlock = true
                        state.withLock { $0.firstBlockStarts.append(block.startFrame) }
                    }
                }
            }
        } catch {
            await run.cancel()
            throw error
        }

        let endPriority = Task.currentPriority
        state.withLock { $0.priorities.append(endPriority) }
        if let error = script.errorAfterRun { throw error }
        await holdIfArmed()
        if script.writesFiles {
            do {
                for stem in work.layout.stems {
                    try Data("stem".utf8).write(to: work.layout.temporaryFileURL(for: stem))
                }
            } catch {
                throw StemAttemptError.writeFailed
            }
        }
        return StemAttemptOutput(
            prepared: PreparedStems(verifiedLayout: work.layout),
            outputGain: work.knownGain ?? script.gainBeforeRun ?? 1,
            clampedSamples: script.clampedSamples,
            engineRuns: script.engineRuns
        )
    }

    private func holdIfArmed() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                guard state.holdArmed, !state.holdReleased else { return true }
                state.holdArmed = false
                state.held = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

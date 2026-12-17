//
//  FakeSeparationEngine.swift
//  HomeRecTests
//
//  A scriptable `SeparationEngine` for the queue and writer tests, which are
//  built before any DSP or model exists.
//
//  It never reads the mix file. Its "mix" is a deterministic synthetic signal
//  (or one a test injects), and each stem is that mix times a fixed gain times
//  the request's `outputGain`. With the default gains summing to 1, the stems
//  sum back to the mix, so a writer test can assert the sum invariant without
//  a model.
//
//  Everything a test reads is behind one lock and readable synchronously, so a
//  `@MainActor` test can `waitUntil` on it.
//

import Foundation
import os
@testable import HomeRec

final class FakeSeparationEngine: SeparationEngine {

    struct Script: Sendable {
        var model = SeparationModelID(id: "fake", version: "1")
        var stems: [StemKind] = StemKind.standardSet
        /// Per-stem gain applied to the mix. Stems missing from the map get 0.
        /// The default sums to 1, so the stems sum back to the mix.
        var gains: [StemKind: Float] = [.vocals: 0.4, .drums: 0.3, .bass: 0.2, .other: 0.1]
        /// Frames per block; the last block of a run is shorter if needed.
        var blockFrames = 4096
        /// Emit `.progress(.separating, fraction:)` after every block.
        var emitsProgress = true
        /// Throw `.silentInput` on the first pull, before any block, as the real
        /// engine does after its statistics pass.
        var silentInput = false
        /// Throw `error` instead of producing block `block` (zero-based), so
        /// exactly `block` blocks are produced first.
        var failure: Failure?
        /// A second run started while one is active fails with `.busy` on its
        /// first pull, like the real engine.
        var rejectsConcurrentRuns = true

        struct Failure: Sendable {
            var block: Int
            var error: SeparationError
        }
    }

    /// `[channel][frame]` for `frameCount` frames of the mix from `startFrame`.
    typealias MixSource = @Sendable (_ request: SeparationRequest, _ startFrame: Int64, _ frameCount: Int) -> [[Float]]

    /// A simplified, `Equatable` view of `SeparationRun.Termination`.
    enum Ended: Equatable, Sendable {
        case finished, cancelled, abandoned
        case failed(SeparationError?)
    }

    /// A test hook run before every block, after the cancellation check. It
    /// may throw (to fail the run) or suspend (to hold it). The queue tests use
    /// it to record whether a unit started while running was not permitted.
    typealias BeforeBlock = @Sendable (_ blockIndex: Int) async throws -> Void

    let script: Script
    private let mixSource: MixSource
    private let beforeBlock: BeforeBlock?
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var runsStarted = 0
        var activeRuns = 0
        var maxConcurrentActiveRuns = 0
        var blocksProduced = 0
        var ended: [Ended] = []
        var parkBeforeBlock: Int?
        var gateReleased = false
        var parked: (id: UUID, continuation: CheckedContinuation<Void, Never>)?
        var cancelledWaiters: Set<UUID> = []
    }

    init(
        script: Script = Script(),
        mixSource: @escaping MixSource = FakeSeparationEngine.syntheticMix,
        beforeBlock: BeforeBlock? = nil
    ) {
        precondition(script.blockFrames > 0, "blockFrames must be positive")
        self.script = script
        self.mixSource = mixSource
        self.beforeBlock = beforeBlock
    }

    // MARK: SeparationEngine

    var model: SeparationModelID { script.model }
    var stems: [StemKind] { script.stems }

    func separate(_ request: SeparationRequest) -> SeparationRun {
        let rejected: Bool = state.withLock { state in
            state.runsStarted += 1
            if script.rejectsConcurrentRuns && state.activeRuns > 0 { return true }
            state.activeRuns += 1
            state.maxConcurrentActiveRuns = max(state.maxConcurrentActiveRuns, state.activeRuns)
            return false
        }
        let cursor = OSAllocatedUnfairLock(initialState: Cursor())
        return SeparationRun(
            produce: { [self] in
                try await self.nextEvent(for: request, cursor: cursor, rejected: rejected)
            },
            onTermination: { [self] termination in
                self.state.withLock { state in
                    if !rejected { state.activeRuns -= 1 }
                    state.ended.append(Ended(termination))
                }
            }
        )
    }

    // MARK: Observation (synchronous, for `waitUntil`)

    /// Blocks actually computed, across all runs. Pull-driven back-pressure
    /// means this never runs ahead of what consumers have asked for.
    var blocksProduced: Int { state.withLock { $0.blocksProduced } }
    /// Calls to `separate`, including rejected ones.
    var runsStarted: Int { state.withLock { $0.runsStarted } }
    /// Runs between `separate` and their termination, rejected ones excluded.
    var activeRuns: Int { state.withLock { $0.activeRuns } }
    var maxConcurrentActiveRuns: Int { state.withLock { $0.maxConcurrentActiveRuns } }
    /// How each run ended, in the order they ended.
    var ended: [Ended] { state.withLock { $0.ended } }
    /// True while a run is suspended at the gate set by `park(beforeBlock:)`.
    var isParked: Bool { state.withLock { $0.parked != nil } }

    // MARK: Gate

    /// The next run to reach block `index` (zero-based) suspends before
    /// computing it, until `release()` or until its consumer is cancelled.
    /// One-shot: later runs pass through.
    func park(beforeBlock index: Int) {
        state.withLock { state in
            state.parkBeforeBlock = index
            state.gateReleased = false
        }
    }

    /// Lets a parked run continue, or lets the next one pass the gate.
    func release() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.gateReleased = true
            state.parkBeforeBlock = nil
            defer { state.parked = nil }
            return state.parked?.continuation
        }
        waiter?.resume()
    }

    // MARK: Synthetic mix

    /// A deterministic, non-trivial stereo-or-more signal: a different sine per
    /// channel, phase-continuous across blocks because it is a function of the
    /// absolute frame index.
    static func syntheticMix(_ request: SeparationRequest, startFrame: Int64, frameCount: Int) -> [[Float]] {
        (0..<request.channelCount).map { channel in
            let frequency = 220.0 * Double(channel + 1)
            return (0..<frameCount).map { offset in
                let t = Double(startFrame + Int64(offset)) / request.sampleRate
                return Float(0.5 * sin(2 * .pi * frequency * t))
            }
        }
    }

    // MARK: Production

    private struct Cursor: Sendable {
        var nextFrame: Int64 = 0
        var blockIndex = 0
        var pendingProgress: Double?
        var started = false
    }

    private func nextEvent(
        for request: SeparationRequest,
        cursor: OSAllocatedUnfairLock<Cursor>,
        rejected: Bool
    ) async throws -> SeparationEvent? {
        let snapshot = cursor.withLock { $0 }
        if !snapshot.started {
            if rejected { throw SeparationError.busy }
            guard request.frameCount > 0, request.channelCount > 0, request.sampleRate > 0 else {
                throw SeparationError.unsupportedInput("empty or malformed request")
            }
            if script.silentInput { throw SeparationError.silentInput }
            cursor.withLock { $0.started = true }
        }
        if let fraction = snapshot.pendingProgress {
            cursor.withLock { $0.pendingProgress = nil }
            return .progress(.separating, fraction: fraction)
        }
        guard snapshot.nextFrame < request.frameCount else { return nil }

        let index = snapshot.blockIndex
        try Task.checkCancellation()
        if let failure = script.failure, failure.block == index { throw failure.error }
        try await beforeBlock?(index)
        if shouldPark(at: index) { await waitAtGate() }
        try Task.checkCancellation()

        let frames = Int(min(Int64(script.blockFrames), request.frameCount - snapshot.nextFrame))
        let mix = mixSource(request, snapshot.nextFrame, frames)
        var samples: [StemKind: [[Float]]] = [:]
        for stem in script.stems {
            let gain = (script.gains[stem] ?? 0) * request.outputGain
            samples[stem] = mix.map { channel in channel.map { $0 * gain } }
        }
        guard let block = StemBlock(startFrame: snapshot.nextFrame, sampleRate: request.sampleRate, samples: samples) else {
            throw SeparationError.inferenceFailed(segment: index)
        }
        let end = block.endFrame
        cursor.withLock { cursor in
            cursor.nextFrame = end
            cursor.blockIndex += 1
            if script.emitsProgress {
                cursor.pendingProgress = Double(end) / Double(request.frameCount)
            }
        }
        state.withLock { $0.blocksProduced += 1 }
        return .block(block)
    }

    private func shouldPark(at index: Int) -> Bool {
        state.withLock { state in
            guard state.parkBeforeBlock == index, !state.gateReleased else { return false }
            state.parkBeforeBlock = nil
            return true
        }
    }

    /// Suspends until `release()` or until the calling task is cancelled.
    /// Cancellation can land before the continuation is stored, so it is
    /// remembered by waiter id rather than lost.
    private func waitAtGate() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = state.withLock { state in
                    if state.gateReleased || state.cancelledWaiters.remove(id) != nil { return true }
                    state.parked = (id, continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
                if let parked = state.parked, parked.id == id {
                    state.parked = nil
                    return parked.continuation
                }
                state.cancelledWaiters.insert(id)
                return nil
            }
            waiter?.resume()
        }
    }
}

extension FakeSeparationEngine.Ended {
    init(_ termination: SeparationRun.Termination) {
        switch termination {
        case .finished: self = .finished
        case .cancelled: self = .cancelled
        case .abandoned: self = .abandoned
        case .failed(let error): self = .failed(error as? SeparationError)
        }
    }
}

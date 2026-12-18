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
//  It keeps the real engine's busy rule (busy from a run's first pull until its
//  cleanup has returned) and its cleanup is genuinely asynchronous, so a
//  consumer that moves on before a run's end has been awaited is caught here
//  rather than in production.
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
        /// Emit `.progress(.analysing, fraction: 0)` as the first event, as
        /// the real engine does before its statistics pass.
        var emitsAnalysingProgress = true
        /// Emit `.progress(.separating, fraction:)` after every block.
        var emitsProgress = true
        /// Throw `.silentInput` before any block (after the analysing event),
        /// as the real engine does after its statistics pass.
        var silentInput = false
        /// Throw `error` instead of producing block `block` (zero-based), so
        /// exactly `block` blocks are produced first.
        var failure: Failure?
        /// A run whose first pull comes while another run is active fails with
        /// `.busy`, like the real engine. With false, runs may overlap and
        /// `maxConcurrentActiveRuns` shows by how much.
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
        var unitsStarted = 0
        var blocksProduced = 0
        var ended: [Ended] = []
        var park: Park?
        var gateReleased = false
        var parked: Waiter?
        var cancelledWaiters: Set<UUID> = []
        var holdsCleanup = false
        var cleanupWaiters: [Waiter] = []
    }

    private struct Park: Sendable {
        var block: Int
        var ignoresCancellation: Bool
    }

    private struct Waiter: Sendable {
        var id: UUID
        var continuation: CheckedContinuation<Void, Never>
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

    /// Builds the run and counts it; never fails and never marks busy.
    func separate(_ request: SeparationRequest) -> SeparationRun {
        state.withLock { $0.runsStarted += 1 }
        let cursor = OSAllocatedUnfairLock(initialState: Cursor())
        return SeparationRun(
            produce: { [self] in
                try await self.nextEvent(for: request, cursor: cursor)
            },
            onTermination: { [self] termination in
                await self.cleanUp(after: termination, wasActive: cursor.withLock { $0.active })
            }
        )
    }

    // MARK: Observation (synchronous, for `waitUntil`)

    /// Units (blocks) whose computation began, including one that was then
    /// discarded because its consumer was cancelled meanwhile.
    var unitsStarted: Int { state.withLock { $0.unitsStarted } }
    /// Blocks whose computation finished, across all runs. Pull-driven
    /// back-pressure means this never runs ahead of what consumers asked for.
    var blocksProduced: Int { state.withLock { $0.blocksProduced } }
    /// Calls to `separate`.
    var runsStarted: Int { state.withLock { $0.runsStarted } }
    /// Runs between their first accepted pull and the end of their cleanup.
    var activeRuns: Int { state.withLock { $0.activeRuns } }
    var maxConcurrentActiveRuns: Int { state.withLock { $0.maxConcurrentActiveRuns } }
    /// How each run ended, appended when its cleanup completes.
    var ended: [Ended] { state.withLock { $0.ended } }
    /// True while a run is suspended at the gate set by `park(beforeBlock:)`.
    var isParked: Bool { state.withLock { $0.parked != nil } }
    /// True while at least one run's cleanup is held by `holdCleanup()`.
    var isCleaningUp: Bool { state.withLock { !$0.cleanupWaiters.isEmpty } }
    /// How many runs' cleanups are held by `holdCleanup()` right now.
    var cleanupsHeld: Int { state.withLock { $0.cleanupWaiters.count } }

    // MARK: Gates

    /// The next run to reach block `index` (zero-based) suspends there until
    /// `release()`. One-shot: later runs pass through.
    ///
    /// By default the run parks *before* the unit starts and its consumer's
    /// cancellation ends it at once. With `ignoresCancellation`, it parks
    /// *inside* the unit, after `unitsStarted` counts it, and cancellation is
    /// noticed only after `release()`: the model of a Core ML prediction that
    /// can't be interrupted once started.
    func park(beforeBlock index: Int, ignoresCancellation: Bool = false) {
        state.withLock { state in
            state.park = Park(block: index, ignoresCancellation: ignoresCancellation)
            state.gateReleased = false
        }
    }

    /// Lets a parked run continue, or lets the next one pass the gate.
    func release() {
        let waiter = state.withLock { state -> Waiter? in
            state.gateReleased = true
            state.park = nil
            defer { state.parked = nil }
            return state.parked
        }
        waiter?.continuation.resume()
    }

    /// Every run's cleanup (however many end meanwhile) suspends until
    /// `releaseCleanup()`, so a test can
    /// prove a consumer does not see the end of a run before it completes.
    func holdCleanup() {
        state.withLock { $0.holdsCleanup = true }
    }

    func releaseCleanup() {
        let waiters = state.withLock { state -> [Waiter] in
            state.holdsCleanup = false
            defer { state.cleanupWaiters = [] }
            return state.cleanupWaiters
        }
        waiters.forEach { $0.continuation.resume() }
    }

    // MARK: Synthetic mix

    /// A deterministic signal: a different sine per channel, phase-continuous
    /// across blocks because it is a function of the absolute frame index.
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
        var started = false
        var active = false
        var analysed = false
        var nextFrame: Int64 = 0
        var blockIndex = 0
        var pendingProgress: Double?
    }

    private func nextEvent(
        for request: SeparationRequest,
        cursor: OSAllocatedUnfairLock<Cursor>
    ) async throws -> SeparationEvent? {
        if !cursor.withLock({ $0.started }) {
            cursor.withLock { $0.started = true }
            let accepted: Bool = state.withLock { state in
                if script.rejectsConcurrentRuns && state.activeRuns > 0 { return false }
                state.activeRuns += 1
                state.maxConcurrentActiveRuns = max(state.maxConcurrentActiveRuns, state.activeRuns)
                return true
            }
            guard accepted else { throw SeparationError.busy }
            cursor.withLock { $0.active = true }
            guard request.frameCount > 0, request.channelCount > 0, request.sampleRate > 0 else {
                throw SeparationError.unsupportedInput("empty or malformed request")
            }
        }
        let snapshot = cursor.withLock { $0 }
        if !snapshot.analysed {
            cursor.withLock { $0.analysed = true }
            if script.emitsAnalysingProgress { return .progress(.analysing, fraction: 0) }
        }
        if script.silentInput { throw SeparationError.silentInput }
        if let fraction = snapshot.pendingProgress {
            cursor.withLock { $0.pendingProgress = nil }
            return .progress(.separating, fraction: fraction)
        }
        guard snapshot.nextFrame < request.frameCount else { return nil }

        let index = snapshot.blockIndex
        try Task.checkCancellation()
        if let failure = script.failure, failure.block == index { throw failure.error }
        try await beforeBlock?(index)
        let park = takePark(at: index)
        if let park, !park.ignoresCancellation { await waitAtGate(cancellable: true) }
        try Task.checkCancellation()

        state.withLock { $0.unitsStarted += 1 }
        if let park, park.ignoresCancellation { await waitAtGate(cancellable: false) }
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

    private func cleanUp(after termination: SeparationRun.Termination, wasActive: Bool) async {
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = state.withLock { state in
                guard state.holdsCleanup else { return true }
                state.cleanupWaiters.append(Waiter(id: id, continuation: continuation))
                return false
            }
            if resumeNow { continuation.resume() }
        }
        // A real hop, so a consumer that does not await the cleanup would
        // observe the end of the run before this line.
        await Task.yield()
        state.withLock { state in
            if wasActive { state.activeRuns -= 1 }
            state.ended.append(Ended(termination))
        }
    }

    private func takePark(at index: Int) -> Park? {
        state.withLock { state in
            guard let park = state.park, park.block == index, !state.gateReleased else { return nil }
            state.park = nil
            return park
        }
    }

    /// Suspends until `release()`, or, if `cancellable`, until the calling
    /// task is cancelled. Cancellation can land before the continuation is
    /// stored, so it is remembered by waiter id rather than lost.
    private func waitAtGate(cancellable: Bool) async {
        let id = UUID()
        let wait: @Sendable () async -> Void = { [state] in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = state.withLock { state in
                    if state.gateReleased || state.cancelledWaiters.remove(id) != nil { return true }
                    state.parked = Waiter(id: id, continuation: continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        guard cancellable else { return await wait() }
        await withTaskCancellationHandler {
            await wait()
        } onCancel: { [state] in
            let waiter = state.withLock { state -> Waiter? in
                if let parked = state.parked, parked.id == id {
                    state.parked = nil
                    return parked
                }
                state.cancelledWaiters.insert(id)
                return nil
            }
            waiter?.continuation.resume()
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

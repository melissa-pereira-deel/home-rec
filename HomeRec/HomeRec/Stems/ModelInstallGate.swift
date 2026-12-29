//
//  ModelInstallGate.swift
//  HomeRec
//
//  When the model installer may start a step: never while a take is open, not
//  in the few seconds after one, and not while the Mac is short of memory, hot
//  or going to sleep.
//
//  Two types, because two threads are involved. `ModelInstallGate` is the open
//  or closed flag the installer's queue asks. `ModelInstallGateKeeper` lives on
//  the main actor, hears from the recorder and the machine-state policy, and is
//  the only one that opens the gate.
//
//  Closing is immediate: it happens inside the recorder's own transition.
//  Opening waits out what `StemsRunPolicy` says is owed after a take, so a
//  quick retake doesn't land on a Core ML call that can't be interrupted.
//
//  `ModelManager` has a second gate with no keeper, for the start of a download:
//  that waits only until the take's file is closed.
//

import Foundation
import os

// MARK: - The gate

/// Whether work may start now: open only while no take is being recorded and
/// nothing else holds the installer back.
///
/// Set synchronously from the recorder's publisher and read from the
/// installer's queue, so a step that asks after a take began always sees it.
/// Closed until the first value arrives.
nonisolated final class ModelInstallGate: Sendable {
    private struct State {
        var isOpen = false
        var isShutDown = false
        var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isOpen: Bool { state.withLock { $0.isOpen } }
    /// Steps suspended in `waitUntilOpen`.
    var waiterCount: Int { state.withLock { $0.waiters.count } }

    func set(isOpen: Bool) {
        let released = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            guard !state.isShutDown else { return [] }
            state.isOpen = isOpen
            guard isOpen else { return [] }
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in released { waiter.resume() }
    }

    /// Closes it for good: the app is quitting, and nothing more may start.
    func shutDown() {
        state.withLock {
            $0.isOpen = false
            $0.isShutDown = true
        }
    }

    /// Returns at once while open; otherwise suspends until it opens.
    ///
    /// Being resumed is not an answer, only a reason to ask again: between an
    /// opening and the moment the waiter runs, the next take may have closed
    /// the gate. The last look is made on the caller's own executor with no
    /// suspension after it, so a caller that starts its call in the next
    /// statement can overlap only a take that began after that look, exactly
    /// as if the call had already been running.
    ///
    /// - Throws: `CancellationError` if the task is, or becomes, cancelled.
    func waitUntilOpen() async throws {
        while true {
            try Task.checkCancellation()
            if isOpen { return }
            try await waitForAnOpening()
        }
    }

    private func waitForAnOpening() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let answer = state.withLock { state -> Result<Void, any Error>? in
                    // Checked under the lock: a cancellation from here on finds
                    // the waiter stored.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if state.isOpen { return .success(()) }
                    state.waiters[id] = continuation
                    return nil
                }
                if let answer { continuation.resume(with: answer) }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }
}

// MARK: - The keeper

/// Opens and closes a `ModelInstallGate`, following the recorder, the
/// machine's state and the delays in `StemsRunPolicy`.
///
/// Delays are one deadline on one clock, as in `StemJobRunner`: what is owed
/// after a take and whatever else is in the way run at the same time, so the
/// longest decides and they never add up.
@MainActor
final class ModelInstallGateKeeper {
    /// The machine states that hold an install back. Battery and Low Power
    /// Mode are not among them: they pause separation, which nobody is waiting
    /// for, but not an install the user asked for.
    nonisolated static let blockingReasons: Set<StemsPauseReason> = [.memoryPressure, .thermal, .sleep]

    private let gate: ModelInstallGate
    private let policy: StemsRunPolicy
    private let clock: any PollClock
    private let uptime: @MainActor () -> TimeInterval

    /// Nil until the recorder's first value.
    private var isRecorderIdle: Bool?
    private var machineReasons: Set<StemsPauseReason> = []
    /// The uptime before which the gate stays closed.
    private var noOpeningBefore: TimeInterval = 0
    /// The uptime before which work nobody asked for stays off.
    private var noUpkeepBefore: TimeInterval = 0
    private var opening: Task<Void, Never>?

    /// - Parameters:
    ///   - clock: waits out delays. Must run on the same time as `uptime`.
    ///   - uptime: the runner's and the machine-state policy's own.
    init(gate: ModelInstallGate, policy: StemsRunPolicy, clock: any PollClock,
         uptime: @escaping @MainActor () -> TimeInterval) {
        self.gate = gate
        self.policy = policy
        self.clock = clock
        self.uptime = uptime
    }

    isolated deinit { opening?.cancel() }

    /// The recorder's gate, as its publisher delivers it. Closes before it
    /// returns.
    func recordingGateChanged(isOpen isIdle: Bool) {
        guard isIdle != isRecorderIdle else { return }
        // The first value is the launch state, not the end of a take.
        if isIdle, isRecorderIdle == false {
            noOpeningBefore = max(noOpeningBefore, uptime() + policy.resumeDelay(at: .takeEnded))
        }
        isRecorderIdle = isIdle
        update()
    }

    /// Every machine reason in force, as `StemsMachineStatePolicy` reports
    /// them. It has already held each for its own time, so clearing one adds
    /// no delay here.
    func setMachinePauseReasons(_ reasons: Set<StemsPauseReason>) {
        let blocking = reasons.intersection(Self.blockingReasons)
        guard blocking != machineReasons else { return }
        machineReasons = blocking
        update()
    }

    /// The app has launched: starts the delay `waitOutLaunch` serves.
    func launched() {
        noUpkeepBefore = uptime() + policy.resumeDelay(at: .launch)
    }

    /// Returns once the delay after launch has passed. Only for work nobody is
    /// waiting for: a download the user starts in the first seconds is not
    /// held up by it.
    ///
    /// - Throws: `CancellationError` if the task is cancelled meanwhile.
    func waitOutLaunch() async throws {
        while let remaining = remaining(until: noUpkeepBefore) {
            try await clock.sleep(for: remaining)
        }
    }

    private func update() {
        opening?.cancel()
        opening = nil
        guard isRecorderIdle == true, machineReasons.isEmpty else { return gate.set(isOpen: false) }
        guard let remaining = remaining(until: noOpeningBefore) else { return gate.set(isOpen: true) }
        gate.set(isOpen: false)
        let clock = clock
        opening = Task(priority: .utility) { [weak self] in
            guard (try? await clock.sleep(for: remaining)) != nil, !Task.isCancelled else { return }
            // Judged again by the deadline, however early or late this runs.
            self?.update()
        }
    }

    /// What is left until `deadline`, or nil when it has passed. Less than the
    /// policy's tolerance counts as none: it is rounding between two clocks.
    private func remaining(until deadline: TimeInterval) -> TimeInterval? {
        let remaining = deadline - uptime()
        return remaining > StemsMachineStatePolicy.tolerance ? remaining : nil
    }
}

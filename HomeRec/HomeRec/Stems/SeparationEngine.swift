//
//  SeparationEngine.swift
//  HomeRec
//
//  The model-agnostic seam between a stem-separation backend and everything
//  that schedules it or writes its output.
//
//  Why a seam at all: the job queue and the stem writer have to be built and
//  tested before any DSP or model exists, and a later model (more stems, a
//  different rate, a different segment length) must not change either of them.
//  So nothing here names a model, a sample rate, a segment length or a stem
//  count. Stems are data (`StemKind`), the rate is the input file's, and the
//  model identifies itself (`SeparationModelID`).
//
//  Why pull-driven: the consumer (the writer) is the slowest stage, and a take
//  can be hours long. If the engine pushed blocks into a buffered stream, a
//  slow disk would let separated audio pile up in memory. A pull-driven run
//  computes the next unit of work only when the consumer asks for it, so
//  memory stays flat and "pause" can be as simple as "stop pulling".
//
//  Why the engine never touches disk: it only reads the mix. Writing,
//  clipping-gain choice, dither and the disk-space guard belong to the writer,
//  which reuses the take encoders. The engine applies `outputGain` because the
//  writer chooses it, not because the engine decides anything about clipping.
//

import Foundation
import os

// MARK: - Stems

/// One output stem, identified by a stable, file-name-safe name.
///
/// A struct rather than a closed enum because the stem set belongs to the
/// model: a later model with more stems must not need a new case here, and the
/// writer must not be able to assume four. v1 models produce
/// `StemKind.standardSet`.
///
/// `rawValue` goes straight into file names (h1's `"<base> - vocals.wav"`), so
/// the initialiser only accepts 1–32 characters of lowercase ASCII letters,
/// digits, `-` and `_`, starting with a letter or digit. That keeps every name
/// valid on APFS, HFS+, SMB and FAT, and identical after Unicode normalisation.
nonisolated struct StemKind: RawRepresentable, Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    let rawValue: String

    init?(rawValue: String) {
        guard Self.isFileNameSafe(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    /// For the compile-time constants below, which are known to be valid.
    private init(validated rawValue: String) {
        self.rawValue = rawValue
    }

    static let vocals = StemKind(validated: "vocals")
    static let drums = StemKind(validated: "drums")
    static let bass = StemKind(validated: "bass")
    static let other = StemKind(validated: "other")

    /// The v1 stem set, in Home Rec's presentation order. A model's own source
    /// order (HTDemucs: drums, bass, other, vocals) is mapped by name, never by
    /// index, so this order is the app's choice and is stable across models.
    static let standardSet: [StemKind] = [.vocals, .drums, .bass, .other]

    var description: String { rawValue }

    /// Orders by name so sorted output (logs, dictionary dumps in tests) is
    /// deterministic. The *presentation* order is an engine's `stems` array,
    /// not this.
    static func < (lhs: StemKind, rhs: StemKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    private static func isFileNameSafe(_ name: String) -> Bool {
        let scalars = name.unicodeScalars
        guard (1...32).contains(scalars.count), let first = scalars.first else { return false }
        func isLowerAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
            ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
        }
        guard isLowerAlphanumeric(first) else { return false }
        return scalars.allSatisfy { isLowerAlphanumeric($0) || $0 == "-" || $0 == "_" }
    }
}

// MARK: - Model identity

/// Which model a run used, so a job can record `id@version` and discard a
/// persisted `outputGain` when the model has changed since.
nonisolated struct SeparationModelID: Hashable, Sendable, Codable, CustomStringConvertible {
    let id: String
    let version: String

    /// `"<id>@<version>"`, the form the `stems.start` log line uses.
    var description: String { "\(id)@\(version)" }
}

// MARK: - Request

/// Everything an engine needs to separate one mix. The caller fills it from
/// `AVAudioFile(forReading:)` when it starts the attempt.
nonisolated struct SeparationRequest: Sendable, Equatable {
    /// Opened read-only. An engine never writes, locks, moves or sets
    /// attributes on it.
    let mixURL: URL
    /// The mix's length in frames as the caller measured it. If the file's
    /// length differs when the engine opens it, the run fails with
    /// `.inputChanged` rather than produce stems of the wrong length.
    let frameCount: Int64
    /// The mix's own rate. Blocks come back at this rate, whatever rate the
    /// model runs at internally (48 kHz for WAV/FLAC takes, 44.1 kHz for M4A).
    let sampleRate: Double
    let channelCount: Int
    /// A common gain applied to every stem after separation. The writer picks
    /// it (from pass A's peak) so the stems can be re-rendered without clipping
    /// while still summing to the same scaled mix. 1 means "as separated".
    var outputGain: Float = 1
    /// The mix's identity as the caller captured it (`FileIdentity(atPath:)`).
    /// When set, the engine compares it when it opens the mix and again
    /// between passes, and fails with `.inputChanged` if the file was replaced
    /// (renamed over, re-recorded) in the meantime. Nil skips the check.
    var mixIdentity: FileIdentity? = nil
}

// MARK: - Blocks

/// A frame-contiguous slice of every stem.
///
/// Layout: `samples[stem][channel][frame]`, planar Float32, at the request's
/// `sampleRate`. Frame `i` of the block is frame `startFrame + i` of the take.
/// Every stem has the same `channelCount` channels, and every channel holds
/// exactly `frameCount` samples; the failable initialiser enforces that, so a
/// consumer can index without re-checking.
///
/// Within one run, blocks start at frame 0, follow each other with no gap or
/// overlap (`next.startFrame == previous.endFrame`), and end exactly at the
/// request's `frameCount`. That is what lets the writer produce stems of
/// exactly the mix's length.
///
/// Copying `[Float]` across the seam costs about 1.5 MB per second of 4-stem
/// stereo audio, negligible next to inference, and it is what keeps the seam
/// `Sendable` without `@unchecked`.
nonisolated struct StemBlock: Sendable, Equatable {
    let startFrame: Int64
    let frameCount: Int
    let channelCount: Int
    let sampleRate: Double
    let samples: [StemKind: [[Float]]]

    /// One past the last frame this block covers.
    var endFrame: Int64 { startFrame + Int64(frameCount) }

    /// The stems this block carries. Compare against the engine's `stems` to
    /// check a block is complete.
    var stems: Set<StemKind> { Set(samples.keys) }

    /// Fails if the shape is anything but rectangular and non-empty: no stems,
    /// a stem with no channels, channels of different lengths, stems with
    /// different channel counts, a zero-length block, a negative start or a
    /// non-positive rate. Returning nil instead of trapping keeps a malformed
    /// engine output from crashing the app; the engine maps nil to its own
    /// error.
    init?(startFrame: Int64, sampleRate: Double, samples: [StemKind: [[Float]]]) {
        guard startFrame >= 0, sampleRate > 0,
              let firstStem = samples.values.first,
              let firstChannel = firstStem.first,
              !firstChannel.isEmpty
        else { return nil }
        let channelCount = firstStem.count
        let frameCount = firstChannel.count
        for channels in samples.values {
            guard channels.count == channelCount,
                  channels.allSatisfy({ $0.count == frameCount })
            else { return nil }
        }
        self.startFrame = startFrame
        self.frameCount = frameCount
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        self.samples = samples
    }
}

// MARK: - Events

/// Which pass a progress event belongs to. Labels only: `fraction` is always
/// the whole run's progress, not the pass's.
nonisolated enum SeparationPhase: Sendable, Equatable {
    /// Reading the mix for whole-track statistics. No blocks are produced.
    case analysing
    /// Running the model. Blocks are produced in this phase only.
    case separating
}

nonisolated enum SeparationEvent: Sendable, Equatable {
    /// `fraction` is in [0, 1] and never decreases within a run. An engine
    /// emits it at most once per unit of work and once per phase boundary, and
    /// emits 1.0 only after the last block. Progress may restart at 0 in a new
    /// run (a retried attempt), never within one.
    case progress(SeparationPhase, fraction: Double)
    case block(StemBlock)
}

// MARK: - Errors

/// Every way a run can fail, other than cancellation, which surfaces as
/// `CancellationError` and is never wrapped.
///
/// Closed and `Equatable` so the queue can decide what to do with a failure
/// without string matching. The queue owns retry counts; `disposition` only
/// says which kind of failure this is.
nonisolated enum SeparationError: Error, Sendable, Equatable {
    /// The mix can't be opened or decoded.
    case inputUnreadable
    /// The mix's length or identity differs from the request, or changed
    /// between passes. Retry later with a fresh request.
    case inputChanged
    /// The mix is readable but outside what the engine supports (for
    /// example, a channel count it can't map). The text is for logs only.
    case unsupportedInput(String)
    /// The whole mix peaks below the silence threshold. Detected from the
    /// statistics pass, before any model loads, so no blocks precede it.
    case silentInput
    case modelUnavailable
    /// The model's declared inputs, outputs or metadata don't match what the
    /// engine implements.
    case modelContractMismatch
    /// A prediction failed for the unit at this zero-based index.
    case inferenceFailed(segment: Int)
    /// A prediction returned NaN or infinity for the unit at this index.
    case nonFiniteOutput(segment: Int)
    case resamplingFailed
    /// A run was pulled while another run on the same engine was active, a
    /// run was pulled from two tasks at once, or a second iterator was made
    /// from one run. With one attempt at a time, each is an orchestration bug.
    case busy

    /// How the queue should treat a failure.
    enum Disposition: Sendable, Equatable {
        /// Transient: try this mix again (the queue limits how often).
        case retryable
        /// This mix can't be separated: drop the job, keep the queue going.
        case skip
        /// The engine or model is unusable: stop separating until it changes.
        case fatal
    }

    var disposition: Disposition {
        switch self {
        case .inputChanged, .inferenceFailed, .nonFiniteOutput:
            return .retryable
        case .inputUnreadable, .unsupportedInput, .silentInput, .resamplingFailed:
            return .skip
        case .modelUnavailable, .modelContractMismatch:
            return .fatal
        // Retrying would hide the bug that let two runs overlap.
        case .busy:
            return .fatal
        }
    }
}

// MARK: - Engine

/// A stem-separation backend.
///
/// **Isolation.** Conformers are `Sendable` and may be actors. Every
/// requirement is synchronous and nonisolated, so it can be called from any
/// isolation, the main actor included, without awaiting. An actor conformer
/// implements them as `nonisolated` and does its work inside the run's
/// `produce` closure, which awaits into the actor. Heavy work must not run on
/// the main actor or block the cooperative pool.
///
/// **One run at a time.** `separate` never fails, never marks the engine busy
/// and starts no work: it can't consult actor state, so it only builds a run.
/// An engine is busy from a run's *first pull* until that run's
/// `onTermination` has returned. A run whose first pull happens while another
/// run is active throws `SeparationError.busy` and does not disturb the active
/// one. A consumer only sees a run end after its `onTermination` has returned
/// (see `SeparationRun`). So a caller that ends every run it started, either
/// by reading it to the end or by `await run.cancel()` when it leaves the loop
/// early, never sees `.busy`. Under that precondition the writer's pass B,
/// `separate(B)` straight after pass A ended, is never busy. A caller that
/// just drops a run without cancelling it may see `.busy`, because cleanup
/// then runs later, in a detached task.
///
/// **Lifetime of a run.** See `SeparationRun`: nothing is computed until the
/// first pull, each pull computes at most one unit of work, cancellation ends
/// the run before the next unit, and the engine releases its reader, buffers
/// and model in `onTermination`, however the run ends.
nonisolated protocol SeparationEngine: Sendable {
    /// The model this engine runs, recorded by the job so a persisted
    /// `outputGain` is only reused with the same model.
    var model: SeparationModelID { get }

    /// The stems every block of every run carries, in presentation order.
    /// Non-empty and without duplicates; fixed for the engine's lifetime.
    var stems: [StemKind] { get }

    /// Builds a run for `request`. Returns immediately and does no work: no
    /// file is opened and no model is loaded until the consumer first pulls.
    func separate(_ request: SeparationRequest) -> SeparationRun
}

// MARK: - Run

/// A single-pass, single-consumer, pull-driven sequence of `SeparationEvent`s.
///
/// Why not `AsyncThrowingStream(unfolding:)`: when the consuming task is
/// cancelled *between* pulls, that stream finishes normally, so a writer would
/// see a clean end after a partial set of blocks. It also gives the producer
/// no signal when the consumer walks away, and no way to finish its cleanup
/// before the consumer moves on. This type closes all three gaps.
///
/// **Contract for consumers.**
/// - Only the first iterator made from a run may pull; `next()` on any later
///   iterator throws `SeparationError.busy`. Pull from one task at a time:
///   overlapping `next()` calls make the later one throw `.busy`.
/// - Each `next()` asks the engine for at most one unit of work. Not calling
///   `next()` holds the run where it is, with no work in flight: that is
///   back-pressure, and it is also how a run is parked.
/// - Cancelling the consuming task makes the current or next `next()` throw
///   `CancellationError`. A unit already in flight is asked to stop, but a
///   unit that can't be interrupted (a model prediction) finishes first, and
///   its output is discarded. Any error the engine throws while the run is
///   being cancelled is reported as `CancellationError`, so a paused job
///   never looks like a failed one.
/// - **When a pull returns nil or throws, the engine's cleanup has
///   completed**: `onTermination` has been awaited first. The engine is idle
///   again and its memory released.
/// - **A consumer that leaves the loop early, for any reason (its own error,
///   `break`, or its own cancellation), must `await run.cancel()` before it
///   returns.** Only then is the engine guaranteed free and its memory
///   released. Dropping the run instead still cleans up eventually, from
///   `deinit` in a detached task, but that is a last-resort safety net: a
///   new run started meanwhile may be refused with `.busy`.
/// - A run that ends with nil has delivered every block. One that throws has
///   not, and the consumer must discard what it has written. The ending is
///   sticky: every later pull repeats it (nil after a finish, the same error
///   after a failure, `CancellationError` after a cancellation), so a retry on
///   the same run can never look like a clean finish.
///
/// **Contract for engines.**
/// - `produce` returns the next event, or nil when the run is complete. It is
///   only called by one pull at a time, and only while the run is live. It
///   runs in a child task, which is cancelled when the consumer's task or the
///   run is cancelled, so `Task.checkCancellation()` before each unit and
///   cancellation-aware awaits inside it both work.
/// - `onTermination` is called exactly once. When the run finishes, fails or
///   is cancelled it is awaited before the consumer sees the end, possibly in
///   a cancelled task, so it must not depend on cancellation checks to
///   complete. When the consumer drops the run without ending it (every copy
///   of the sequence and its iterators released), it runs in a detached task
///   with `.abandoned`. That is where readers are closed, buffers and the
///   model released, and the busy mark cleared.
/// - Neither `produce` nor `onTermination` may touch the run they belong to:
///   no `next()`, no `cancel()`. Both wait for the cleanup that is itself
///   waiting for the hook to return, so the run deadlocks.
nonisolated struct SeparationRun: AsyncSequence, Sendable {
    typealias Element = SeparationEvent
    typealias Failure = any Error

    /// How a run ended, as reported to the engine's `onTermination`.
    enum Termination: Sendable {
        /// `produce` returned nil: every block was delivered.
        case finished
        /// `produce` threw; the error was passed on to the consumer.
        case failed(any Error)
        /// The consuming task or the run was cancelled.
        case cancelled
        /// Every reference to the run was released before it ended.
        case abandoned
    }

    private let core: Core

    init(
        produce: @escaping @Sendable () async throws -> SeparationEvent?,
        onTermination: @escaping @Sendable (Termination) async -> Void = { _ in }
    ) {
        core = Core(produce: produce, onTermination: onTermination)
    }

    func makeAsyncIterator() -> Iterator {
        Iterator(core: core, isOwner: core.claimIterator())
    }

    /// Ends the run as `.cancelled` and returns only once the engine's
    /// cleanup has completed, so the engine is free for the next run.
    ///
    /// - A run never pulled ends without `produce` being called.
    /// - With a pull in flight, the unit is asked to stop (its task is
    ///   cancelled). An uninterruptible unit runs to its end first. The
    ///   in-flight pull then throws `CancellationError`, discarding that
    ///   unit's output, and `cancel()` returns after the cleanup that pull
    ///   ran.
    /// - On a run that has already ended (finished, failed or cancelled), it
    ///   changes nothing, but still waits for a cleanup in progress to
    ///   complete. Calling it twice is safe.
    /// - Later pulls throw `CancellationError` (or repeat the earlier ending).
    func cancel() async {
        await core.cancel()
    }

    struct Iterator: AsyncIteratorProtocol {
        fileprivate let core: Core
        /// False for every iterator after the first: two iterators that take
        /// turns would split the events between them, and one would see a
        /// clean end over a partial set.
        fileprivate let isOwner: Bool

        mutating func next() async throws -> SeparationEvent? {
            guard isOwner else { throw SeparationError.busy }
            return try await core.pull()
        }
    }

    /// Shared by the sequence and its iterators, so the run is single-pass
    /// and its `deinit` can tell when the consumer has walked away.
    fileprivate final class Core: Sendable {
        typealias Produce = @Sendable () async throws -> SeparationEvent?
        typealias OnTermination = @Sendable (Termination) async -> Void

        /// What every pull after the end repeats.
        private enum Ending: Sendable {
            case finished
            case failed(any Error)
            case cancelled
        }

        private enum Phase: Sendable {
            case idle(Produce)
            case pulling(Produce)
            case ended(Ending)
        }

        private struct State: Sendable {
            var phase: Phase
            var onTermination: OnTermination?
            var iteratorClaimed = false
            /// Set by `cancel()` while a pull is in flight; that pull ends the
            /// run instead of returning its event.
            var cancelRequested = false
            /// The in-flight unit, so `cancel()` can ask it to stop.
            var inFlight: Task<SeparationEvent?, any Error>?
            var cleanupDone = false
            var cleanupWaiters: [CheckedContinuation<Void, Never>] = []
        }

        private let state: OSAllocatedUnfairLock<State>

        init(produce: @escaping Produce, onTermination: @escaping OnTermination) {
            state = OSAllocatedUnfairLock(initialState: State(phase: .idle(produce), onTermination: onTermination))
        }

        deinit {
            // No pull or cancel can be in progress here: both hold a reference.
            let callback = state.withLock { state -> OnTermination? in
                defer { state.onTermination = nil }
                return state.onTermination
            }
            if let callback {
                Task.detached { await callback(.abandoned) }
            }
        }

        /// True for the first caller only.
        func claimIterator() -> Bool {
            state.withLock { state in
                defer { state.iteratorClaimed = true }
                return !state.iteratorClaimed
            }
        }

        func pull() async throws -> SeparationEvent? {
            enum Start { case run(Produce), ended(Ending), overlapping }
            let start: Start = state.withLock { state in
                switch state.phase {
                case .idle(let produce):
                    state.phase = .pulling(produce)
                    return .run(produce)
                case .pulling:
                    return .overlapping
                case .ended(let ending):
                    return .ended(ending)
                }
            }
            let produce: Produce
            switch start {
            case .overlapping:
                throw SeparationError.busy
            case .ended(let ending):
                await waitForCleanup()
                return try Self.repeat(ending)
            case .run(let body):
                produce = body
            }

            guard !Task.isCancelled, !state.withLock({ $0.cancelRequested }) else {
                return try await end(.cancelled)
            }
            // A child task, so `cancel()` can stop the unit even though it
            // can't reach the consumer's task. It inherits priority.
            let unit = Task { try await produce() }
            let cancelAtOnce = state.withLock { state -> Bool in
                state.inFlight = unit
                return state.cancelRequested
            }
            if cancelAtOnce { unit.cancel() }
            let result = await withTaskCancellationHandler {
                await unit.result
            } onCancel: {
                unit.cancel()
            }
            state.withLock { $0.inFlight = nil }

            // A unit that completed after cancellation is discarded, so a
            // cancelled consumer never receives one more block it must undo.
            let cancelled = Task.isCancelled || unit.isCancelled || state.withLock { $0.cancelRequested }
            let event: SeparationEvent
            switch result {
            case .failure(let error):
                // Core ML, for one, may throw its own error when cancelled.
                if cancelled || error is CancellationError { return try await end(.cancelled) }
                return try await end(.failed(error))
            case .success(nil):
                return try await end(cancelled ? .cancelled : .finished)
            case .success(let produced?):
                if cancelled { return try await end(.cancelled) }
                event = produced
            }
            let live = state.withLock { state -> Bool in
                guard !state.cancelRequested, case .pulling(let body) = state.phase else { return false }
                state.phase = .idle(body)
                return true
            }
            guard live else { return try await end(.cancelled) }
            return event
        }

        func cancel() async {
            enum Action { case cleanUp(OnTermination?), stopUnit(Task<SeparationEvent?, any Error>?), wait }
            let action: Action = state.withLock { state in
                switch state.phase {
                case .idle:
                    // Ended in the same critical section, so no pull can
                    // start in between.
                    state.phase = .ended(.cancelled)
                    defer { state.onTermination = nil }
                    return .cleanUp(state.onTermination)
                case .pulling:
                    state.cancelRequested = true
                    return .stopUnit(state.inFlight)
                case .ended:
                    return .wait
                }
            }
            switch action {
            case .cleanUp(let callback):
                await finishCleanup(callback, .cancelled)
            case .stopUnit(let unit):
                unit?.cancel()
                await waitForCleanup()
            case .wait:
                await waitForCleanup()
            }
        }

        /// Records the ending (unless the run already ended, in which case
        /// that ending stands), awaits the engine's cleanup, then returns nil
        /// or throws exactly as every later pull will. The lock is never held
        /// across the await; the callback is taken once, so it runs once.
        private func end(_ ending: Ending) async throws -> SeparationEvent? {
            let (final, callback) = state.withLock { state -> (Ending, OnTermination?) in
                if case .ended(let existing) = state.phase { return (existing, nil) }
                state.phase = .ended(ending)
                defer { state.onTermination = nil }
                return (ending, state.onTermination)
            }
            await finishCleanup(callback, final)
            return try Self.repeat(final)
        }

        /// Runs the cleanup if this caller took the callback and wakes every
        /// waiter; otherwise waits for whoever took it.
        private func finishCleanup(_ callback: OnTermination?, _ ending: Ending) async {
            if let callback {
                switch ending {
                case .finished: await callback(.finished)
                case .failed(let error): await callback(.failed(error))
                case .cancelled: await callback(.cancelled)
                }
                let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
                    state.cleanupDone = true
                    defer { state.cleanupWaiters = [] }
                    return state.cleanupWaiters
                }
                waiters.forEach { $0.resume() }
            } else {
                await waitForCleanup()
            }
        }

        /// Returns once the cleanup of an ended run has completed.
        private func waitForCleanup() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let done = state.withLock { state -> Bool in
                    if state.cleanupDone { return true }
                    state.cleanupWaiters.append(continuation)
                    return false
                }
                if done { continuation.resume() }
            }
        }

        private static func `repeat`(_ ending: Ending) throws -> SeparationEvent? {
            switch ending {
            case .finished: return nil
            case .failed(let error): throw error
            case .cancelled: throw CancellationError()
            }
        }
    }
}

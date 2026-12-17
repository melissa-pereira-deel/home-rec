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
    /// A second run was started while this engine was already running one, or
    /// a run was pulled from two tasks at once.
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
        case .inputChanged, .inferenceFailed, .nonFiniteOutput, .busy:
            return .retryable
        case .inputUnreadable, .unsupportedInput, .silentInput, .resamplingFailed:
            return .skip
        case .modelUnavailable, .modelContractMismatch:
            return .fatal
        }
    }
}

// MARK: - Engine

/// A stem-separation backend.
///
/// **Isolation.** Conformers are `Sendable` and may be actors. Every
/// requirement is synchronous and nonisolated, so it can be called from any
/// isolation, the main actor included, without awaiting: `separate` only
/// builds a run and must not start any work. An actor conformer implements the
/// requirements as `nonisolated` and does its work inside the run's `produce`
/// closure, which awaits into the actor. Heavy work must not run on the main
/// actor or block the cooperative pool.
///
/// **One run at a time.** An engine runs at most one separation at once. A
/// run counts as active from `separate` until its `onTermination` fires. A
/// second run started meanwhile fails with `SeparationError.busy` on its first
/// pull, and the first run is not disturbed.
///
/// **Lifetime of a run.** See `SeparationRun`: nothing is computed until the
/// first pull, each pull computes at most one unit of work, cancellation ends
/// the run before the next unit, and the engine releases its reader and
/// buffers in `onTermination`, however the run ends.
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

/// A single-pass, pull-driven sequence of `SeparationEvent`s.
///
/// Why not `AsyncThrowingStream(unfolding:)`: when the consuming task is
/// cancelled *between* pulls, that stream finishes normally, so a writer would
/// see a clean end after a partial set of blocks. It also gives the producer
/// no signal when the consumer simply walks away. This type closes both gaps.
///
/// **Contract for consumers.**
/// - Consume from one task. Each `next()` asks the engine for at most one unit
///   of work. Not calling `next()` holds the run where it is, with no work in
///   flight: that is back-pressure, and it is also how a run is parked.
/// - Cancelling the consuming task makes the current or next `next()` throw
///   `CancellationError`. A unit already in flight finishes first (a model
///   prediction can't be interrupted) and its output is discarded. After
///   that, the run is over: `produce` is never called again.
/// - A run that ends without throwing has delivered every block. One that
///   throws (`SeparationError` or `CancellationError`) has not, and the
///   consumer must discard what it has written.
/// - After the run ends, `next()` returns nil. Two overlapping `next()` calls
///   (two consumers) make the second throw `SeparationError.busy`.
///
/// **Contract for engines.**
/// - `produce` returns the next event, or nil when the run is complete. It is
///   only ever called by one pull at a time, and only while the run is live.
///   It should check `Task.checkCancellation()` before starting each unit.
/// - `onTermination` is called exactly once, when the run finishes, fails, is
///   cancelled, or is dropped by the consumer without being finished (all
///   copies of the sequence and its iterators released). It may run on any
///   thread, synchronously, sometimes from a `deinit`, so it must not block:
///   an actor engine hops with `Task { await self.endRun(id) }`. That is where
///   readers are closed, buffers released and the "busy" mark cleared.
nonisolated struct SeparationRun: AsyncSequence, Sendable {
    typealias Element = SeparationEvent
    typealias Failure = any Error

    /// How a run ended, as reported to the engine's `onTermination`.
    enum Termination: Sendable {
        /// `produce` returned nil: every block was delivered.
        case finished
        /// `produce` threw; the error was passed on to the consumer.
        case failed(any Error)
        /// The consuming task was cancelled.
        case cancelled
        /// Every reference to the run was released before it finished.
        case abandoned
    }

    private let core: Core

    init(
        produce: @escaping @Sendable () async throws -> SeparationEvent?,
        onTermination: @escaping @Sendable (Termination) -> Void = { _ in }
    ) {
        core = Core(produce: produce, onTermination: onTermination)
    }

    func makeAsyncIterator() -> Iterator {
        Iterator(core: core)
    }

    struct Iterator: AsyncIteratorProtocol {
        fileprivate let core: Core

        mutating func next() async throws -> SeparationEvent? {
            try await core.pull()
        }
    }

    /// Shared by the sequence and its iterators, so the run is single-pass
    /// and its `deinit` can tell when the consumer has walked away.
    fileprivate final class Core: Sendable {
        private enum Phase: Sendable {
            case idle(@Sendable () async throws -> SeparationEvent?)
            case pulling(@Sendable () async throws -> SeparationEvent?)
            case ended
        }

        private struct State: Sendable {
            var phase: Phase
            var onTermination: (@Sendable (Termination) -> Void)?
        }

        private let state: OSAllocatedUnfairLock<State>

        init(
            produce: @escaping @Sendable () async throws -> SeparationEvent?,
            onTermination: @escaping @Sendable (Termination) -> Void
        ) {
            state = OSAllocatedUnfairLock(initialState: State(phase: .idle(produce), onTermination: onTermination))
        }

        deinit {
            end(.abandoned)
        }

        func pull() async throws -> SeparationEvent? {
            enum Start { case run(@Sendable () async throws -> SeparationEvent?), ended, overlapping }
            let start: Start = state.withLock { state in
                switch state.phase {
                case .idle(let produce):
                    state.phase = .pulling(produce)
                    return .run(produce)
                case .pulling:
                    return .overlapping
                case .ended:
                    return .ended
                }
            }
            let produce: @Sendable () async throws -> SeparationEvent?
            switch start {
            case .ended: return nil
            case .overlapping: throw SeparationError.busy
            case .run(let body): produce = body
            }

            guard !Task.isCancelled else {
                end(.cancelled)
                throw CancellationError()
            }
            let event: SeparationEvent?
            do {
                event = try await produce()
            } catch is CancellationError {
                end(.cancelled)
                throw CancellationError()
            } catch {
                end(.failed(error))
                throw error
            }
            // A unit that completed after cancellation is discarded, so a
            // cancelled consumer never receives one more block it must undo.
            guard !Task.isCancelled else {
                end(.cancelled)
                throw CancellationError()
            }
            guard let event else {
                end(.finished)
                return nil
            }
            state.withLock { state in
                if case .pulling(let body) = state.phase { state.phase = .idle(body) }
            }
            return event
        }

        /// Ends the run once; later calls (including the one from `deinit`)
        /// are no-ops. The callback runs outside the lock so it may re-enter.
        private func end(_ termination: Termination) {
            let callback: (@Sendable (Termination) -> Void)? = state.withLock { state in
                state.phase = .ended
                defer { state.onTermination = nil }
                return state.onTermination
            }
            callback?(termination)
        }
    }
}

//
//  StemAttemptPerforming.swift
//  HomeRec
//
//  The seam between the stems runner and the work one attempt does: drive the
//  engine over the mix and write verified stem files into a hidden temporary
//  folder. The runner owns everything around it (when an attempt may start,
//  the temporary folder's lifetime, cancellation, the commit); the performer
//  owns only the separation and the writing.
//
//  Why a protocol: the runner is the part of the feature that sits next to a
//  live take, so it has to be proven against a fake before the real writer and
//  engine exist, and the real writer must not be able to reach the queue, the
//  recorder or the commit. Everything it may touch arrives in `StemAttemptWork`.
//

import Foundation
import AVFoundation
import os

// MARK: - Mix facts

/// The mix's length and format, read from the file itself, never from the
/// clock that timed the take.
nonisolated struct StemMixInfo: Sendable, Equatable {
    let frameCount: Int64
    let sampleRate: Double
    let channelCount: Int

    var duration: TimeInterval {
        sampleRate > 0 ? Double(frameCount) / sampleRate : 0
    }

    /// Opens the mix read-only with `AVAudioFile(forReading:)`. Blocking I/O:
    /// the runner calls it on a GCD utility thread, never on the main actor or
    /// the concurrency pool. Nil when the file can't be opened.
    static func read(_ url: URL) -> StemMixInfo? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        return StemMixInfo(
            frameCount: file.length,
            sampleRate: format.sampleRate,
            channelCount: Int(format.channelCount)
        )
    }

    /// Runs `read` on a GCD utility thread and gives up after `timeout`,
    /// first answer wins, as the take's identity read does: a take on a hung
    /// network share must not hold an attempt (or, worse, be judged
    /// unreadable and dropped) for as long as the share takes to answer.
    static func read(
        _ url: URL,
        timeout: TimeInterval,
        using read: @escaping @Sendable (URL) -> StemMixInfo?
    ) async -> StemMixRead {
        await StemsBackgroundIO.run(timeout: timeout, orElse: .timedOut) {
            read(url).map(StemMixRead.found) ?? .unreadable
        }
    }
}

/// What a timed read of the mix found.
nonisolated enum StemMixRead: Sendable, Equatable {
    case found(StemMixInfo)
    /// The file could not be opened as audio.
    case unreadable
    /// The volume did not answer in time. Says nothing about the take.
    case timedOut
}

extension StemsBackgroundIO {
    /// `run`, giving up after `timeout` with `timedOut`. A call that hangs
    /// keeps its GCD thread until it answers, but nothing waits for it past
    /// the timeout.
    nonisolated static func run<T: Sendable>(
        timeout: TimeInterval,
        orElse timedOut: T,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            let answered = OSAllocatedUnfairLock(initialState: false)
            let answer: @Sendable (T) -> Void = { value in
                let isFirst = answered.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if isFirst { continuation.resume(returning: value) }
            }
            DispatchQueue.global(qos: .utility).async { answer(work()) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { answer(timedOut) }
        }
    }
}

// MARK: - The performer contract

/// Everything one attempt may use. Built by the runner on the main actor.
nonisolated struct StemAttemptWork: Sendable {
    /// Seeds anything that must repeat across attempts (the writer's dither).
    let jobID: UUID
    let engine: any SeparationEngine
    /// The mix's URL, frame count, rate, channel count and identity, as the
    /// runner just read them. `outputGain` is `knownGain ?? 1`.
    let request: SeparationRequest
    /// Planned for `engine.stems`. Its temporary folder exists, is empty, and
    /// is already recorded for cleanup.
    let layout: StemLayout
    /// The gain an earlier attempt chose for this job with this same model.
    /// When set, the measuring pass can be skipped: `request` already
    /// carries it.
    let knownGain: Float?
}

/// What a performer reports while it works. Delivered from any thread; the
/// runner hops to the main actor and drops reports from an attempt that is
/// no longer current.
nonisolated enum StemAttemptReport: Sendable, Equatable {
    /// The whole attempt's progress in [0, 1], never decreasing within it.
    case progress(Double)
    /// The common output gain is known (after the measuring pass). Reported
    /// as soon as it is chosen, so a paused job restarts without measuring
    /// again.
    case gainChosen(Float)
}

nonisolated struct StemAttemptOutput: Sendable, Equatable {
    /// For `work.layout`: every file final, verified and synced.
    let prepared: PreparedStems
    /// The gain the stems were written with (1 when none was needed).
    let outputGain: Float
    /// Samples clamped in the final pass, for the `stems.done` log line.
    let clampedSamples: Int
    /// How often the engine went through the recording: 2 if the first time
    /// was too loud, and 1 otherwise.
    let engineRuns: Int
}

/// The writer-side failures a performer reports. Engine failures are thrown
/// as the engine's own `SeparationError`, unwrapped.
nonisolated enum StemAttemptError: Error, Sendable, Equatable {
    /// Writing, verifying or syncing a stem failed.
    case writeFailed
    /// The disk guard tripped. Carries the space the job needs.
    case insufficientSpace(requiredBytes: Int64)
    /// The engine's blocks did not match the request: a missing or extra
    /// stem, the wrong rate or channel count, a gap, a short run, a sample
    /// that is not finite. The engine's failure, found by the writer, and not
    /// one a retry is expected to fix.
    case malformedOutput
    /// The stems could never be written in their format (WAV stems of an M4A
    /// take past WAV's size limit). A skip, not a failure: no retry can fit.
    /// The runner refuses such a take before the attempt starts; this is the
    /// writer's own guard behind it.
    case exceedsWAVSizeLimit
}

/// Performs one attempt: separates `work.request` with `work.engine` and
/// writes the stems into `work.layout.temporaryDirectory`.
///
/// **Obligations** (the real conformer is the stem writer's render job):
/// - Write only inside `work.layout.temporaryDirectory`, scratch files
///   included. Never create, rename or remove that folder itself, and never
///   touch the mix except to read it through the engine.
/// - Return `PreparedStems` for exactly `work.layout`, only once every file
///   is final, verified and synced.
/// - Follow the engine contract: read every run to its end, or
///   `await run.cancel()` before leaving its loop for any reason. Then the
///   engine is free and its memory released when `perform` returns or throws.
/// - Honour cancellation: when the calling task is cancelled, start no new
///   pass and throw `CancellationError` (the run already throws it).
/// - Throw `SeparationError` unwrapped, and `StemAttemptError` for the
///   writer's own failures. Anything else is treated as a write failure.
/// - Report `.gainChosen` as soon as the measuring pass has chosen a gain.
/// - Never block a concurrency-pool thread for long: heavy compute belongs
///   to the engine's own executor, and file I/O must not wait on a lock.
///
/// `@concurrent`, because the runner calls from the main actor: under
/// approachable concurrency a plain `nonisolated async` requirement would
/// inherit that isolation, and a conformer would separate and write on the
/// main thread, beside a live take's UI.
nonisolated protocol StemAttemptPerforming: Sendable {
    @concurrent
    func perform(
        _ work: StemAttemptWork,
        report: @escaping @Sendable (StemAttemptReport) -> Void
    ) async throws -> StemAttemptOutput
}

// MARK: - Classifying an ending

/// How an attempt that threw ends, decided in one place so the runner never
/// improvises a disposition.
nonisolated enum StemAttemptEnding {

    /// The queue's result for `error`, and the `reason=` token of its
    /// `stems.fail` or `stems.skip` line. Cancellation is an interruption,
    /// never a failure. `.busy` is fatal: it means two runs overlapped, an
    /// orchestration bug that retrying would hide, so it gets its own token.
    static func classify(_ error: any Error) -> (result: StemAttemptResult, reason: String) {
        switch error {
        case is CancellationError:
            return (.interrupted, "")
        case let error as SeparationError:
            let result = StemAttemptResult.forEngineError(error)
            return (result, error == .busy ? "busy" : reason(for: result))
        case let error as StemAttemptError:
            switch error {
            case .writeFailed:
                return (.failed(.writeFailed), StemsFailure.writeFailed.logToken)
            case .insufficientSpace(let bytes):
                let failure = StemsFailure.insufficientSpace(requiredBytes: bytes)
                return (.failed(failure), failure.logToken)
            case .malformedOutput:
                return (.failed(.engine), StemsFailure.engine.logToken)
            case .exceedsWAVSizeLimit:
                return (.skipped(.ineligible), StemSkipReason.ineligible.rawValue)
            }
        default:
            return (.failed(.writeFailed), StemsFailure.writeFailed.logToken)
        }
    }

    /// The log token for a result that did not come from an error.
    static func reason(for result: StemAttemptResult) -> String {
        switch result {
        case .interrupted, .done: return ""
        case .failed(let failure): return failure.logToken
        case .retryableFailure: return "retry"
        case .stoppedByMemoryPressure: return StemsLogEvent.PauseToken.memory.rawValue
        case .skipped(let skip): return skip.rawValue
        }
    }
}

// MARK: - Progress throttle

/// Keeps progress publications to at most one per `minimumInterval` and only
/// for a change of at least `minimumStep`, so a fast engine can't flood the
/// UI. Completion (1.0) always passes, so a row never sticks at 99 %.
nonisolated struct StemProgressThrottle: Sendable, Equatable {
    var minimumInterval: TimeInterval = 0.25
    var minimumStep: Double = 0.01
    private(set) var lastFraction: Double = 0
    private(set) var lastTime: TimeInterval?

    init(minimumInterval: TimeInterval = 0.25, minimumStep: Double = 0.01) {
        self.minimumInterval = minimumInterval
        self.minimumStep = minimumStep
    }

    /// Whether to publish `fraction` now, and if so, remembers it.
    mutating func admit(_ fraction: Double, at time: TimeInterval) -> Bool {
        guard fraction.isFinite, fraction > lastFraction else { return false }
        let completes = fraction >= 1
        let bigEnough = fraction - lastFraction >= minimumStep
        let lateEnough = lastTime.map { time - $0 >= minimumInterval } ?? true
        guard completes || (bigEnough && lateEnough) else { return false }
        lastFraction = fraction
        lastTime = time
        return true
    }
}

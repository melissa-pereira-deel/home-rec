//
//  StemRenderPerformer.swift
//  HomeRec
//
//  The stems runner's real attempt performer: one `StemRenderJob` per
//  attempt, on the engine and layout the runner hands over, with the runner's
//  vocabulary on both sides of it.
//
//  Why a separate type rather than a conformance on the job: the job is built
//  around one engine, while the runner chooses the engine per attempt (it is
//  the installed model's, and may change between attempts). The performer
//  holds only what is fixed for the app's lifetime (how free space is
//  measured, how often, and which encoders), and builds a job per attempt.
//
//  What it translates:
//  · In: `knownGain` is the job's `persistedGain`; the dither seed is the
//    job's id (`TPDFDither.seed(forJob:)`), so a restarted job writes the same
//    bytes.
//  · Out: progress and the chosen gain become `StemAttemptReport`s as they
//    happen; the writer's errors become `StemAttemptError`s
//    (`attemptError(for:)`), while cancellation and the engine's own
//    `SeparationError` pass through unwrapped, as the runner's classifier
//    expects.
//
//  Threading: a `Sendable` value with no state. The job it runs is
//  `@concurrent`, so nothing here runs on the runner's main actor.
//

import Foundation

nonisolated struct StemRenderPerformer: StemAttemptPerforming {

    let availableBytes: StemRenderJob.AvailableBytes
    let diskCheckIntervalBytes: Int64
    let encoderFactory: StemRenderJob.EncoderFactory
    let flush: StemRenderJob.Flush

    /// The defaults are the render job's: the recorder's own measure of free
    /// space, re-read every 32 MB of output, the take encoders.
    init(
        availableBytes: @escaping StemRenderJob.AvailableBytes = { DiskSpace.availableBytes(at: $0) },
        diskCheckIntervalBytes: Int64 = 32 << 20,
        encoderFactory: @escaping StemRenderJob.EncoderFactory = { StemWriter.defaultEncoder(for: $0) },
        flush: @escaping StemRenderJob.Flush = { try StemWriter.flush($0, full: $1) }
    ) {
        self.availableBytes = availableBytes
        self.diskCheckIntervalBytes = diskCheckIntervalBytes
        self.encoderFactory = encoderFactory
        self.flush = flush
    }

    @concurrent
    func perform(
        _ work: StemAttemptWork,
        report: @escaping @Sendable (StemAttemptReport) -> Void
    ) async throws -> StemAttemptOutput {
        let job = StemRenderJob(
            engine: work.engine,
            availableBytes: availableBytes,
            diskCheckIntervalBytes: diskCheckIntervalBytes,
            encoderFactory: encoderFactory,
            flush: flush
        )
        let result: StemRenderResult
        do {
            result = try await job.run(
                work.request,
                layout: work.layout,
                persistedGain: work.knownGain,
                ditherSeed: TPDFDither.seed(forJob: work.jobID),
                onGainChosen: { report(.gainChosen($0)) },
                onProgress: { report(.progress($0)) }
            )
        } catch {
            throw Self.attemptError(for: error)
        }
        return StemAttemptOutput(
            prepared: result.prepared,
            outputGain: result.outputGain,
            clampedSamples: result.clampedSamples,
            engineRuns: result.engineRuns
        )
    }

    /// What the runner is given for an error the render job threw.
    ///
    /// Each writer error maps onto the disposition h2 gave it
    /// (`StemWriterError.failure`): a disk or verification fault is a write
    /// failure, the guard keeps its byte count, malformed engine output is the
    /// engine's failure, and a take too long for WAV is skipped. Anything the
    /// job should never throw is a write failure, as the runner would treat it
    /// anyway, so the mapping is total and in one place.
    static func attemptError(for error: any Error) -> any Error {
        switch error {
        case is CancellationError, is SeparationError:
            return error
        case let error as StemWriterError:
            switch error {
            case .writeFailed, .verificationFailed:
                return StemAttemptError.writeFailed
            case .insufficientSpace(let requiredBytes):
                return StemAttemptError.insufficientSpace(requiredBytes: requiredBytes)
            case .malformedOutput:
                return StemAttemptError.malformedOutput
            case .exceedsWAVSizeLimit:
                return StemAttemptError.exceedsWAVSizeLimit
            }
        default:
            return StemAttemptError.writeFailed
        }
    }
}

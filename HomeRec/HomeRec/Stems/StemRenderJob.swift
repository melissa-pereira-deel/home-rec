//
//  StemRenderJob.swift
//  HomeRec
//
//  One attempt at rendering a take's stems: runs the engine, feeds a
//  `StemWriter`, re-runs once with a common gain if pass A would clip, keeps
//  the disk above the stems reserve, and hands back stems that are verified
//  and flushed but not yet visible. Committing them (`StemLayout.commit`) is
//  the queue's decision, on the main actor, after its own re-checks.
//
//  Engine rule: every run this job starts is either read to its end or
//  cancelled with `await run.cancel()` before the job returns or starts the
//  next one, so whatever the job's caller does next, the engine is free.
//
//  Folder rule: the temporary folder belongs to the caller (the stems runner
//  creates it, lists it for crash cleanup and discards it). The job writes
//  only inside it, and on failure removes only the files it wrote there.
//
//  Progress is one fraction in [0, 1] that never goes down within the
//  attempt, across the engine's own two passes (analysing, separating) and a
//  possible re-run; see `StemRenderProgress`.
//
//  Threading: `run` is `@concurrent`, so it never runs on the caller's actor
//  (the queue calls from the main actor). It only awaits: the engine's blocks
//  on the engine's own queue, and every blocking file operation (encoding,
//  verification reads, deletes, syncs, free-space reads) on the writer's own
//  serial queue (`StemWriterQueue`). A hung volume then strands one GCD
//  thread, never a concurrency-pool thread beside a live take. The job value
//  itself is immutable and `Sendable`.
//

import Foundation

/// What a successful render hands the queue.
nonisolated struct StemRenderResult: Sendable, Equatable {
    /// Ready for `StemLayout.commit`.
    let prepared: PreparedStems
    /// The common gain the stems were rendered with: 1 unless pass A would
    /// have clipped or a remembered gain was supplied.
    let outputGain: Float
    /// Samples clamped in the final pass, for `stems.done clamped=`. Non-zero
    /// only when the re-run itself still passed the ceiling (the engine is
    /// not bit-exact between runs on every compute unit).
    let clampedSamples: Int
    /// Engine runs this attempt made: 1, or 2 after a clip re-run.
    let engineRuns: Int
}

nonisolated struct StemRenderJob: Sendable {

    /// Free bytes on the volume holding the given file, or nil if unknown.
    typealias AvailableBytes = @Sendable (URL) -> Int64?
    typealias EncoderFactory = @Sendable (StemFileFormat) throws -> any AudioFileEncoder
    typealias Flush = @Sendable (_ url: URL, _ full: Bool) throws -> Void

    let engine: any SeparationEngine
    let availableBytes: AvailableBytes
    /// Output between two free-space checks while writing. 0 checks before
    /// every block.
    let diskCheckIntervalBytes: Int64
    let encoderFactory: EncoderFactory
    let flush: Flush

    /// - Parameters:
    ///   - availableBytes: measured on the mix's volume, which is where the
    ///     stems are written. The default is the recorder's own measure
    ///     (`volumeAvailableCapacityForImportantUsage`), so both agree on
    ///     "free".
    ///   - diskCheckIntervalBytes: about 32 MB of output between checks, a few
    ///     engine blocks. Small next to the 1 GiB in the reserve, so other
    ///     apps filling the disk meanwhile are caught long before the next
    ///     take's space is touched.
    init(
        engine: any SeparationEngine,
        availableBytes: @escaping AvailableBytes = { DiskSpace.availableBytes(at: $0) },
        diskCheckIntervalBytes: Int64 = 32 << 20,
        encoderFactory: @escaping EncoderFactory = { StemWriter.defaultEncoder(for: $0) },
        flush: @escaping Flush = { try StemWriter.flush($0, full: $1) }
    ) {
        self.engine = engine
        self.availableBytes = availableBytes
        self.diskCheckIntervalBytes = max(diskCheckIntervalBytes, 0)
        self.encoderFactory = encoderFactory
        self.flush = flush
    }

    /// Renders `request`'s stems into `layout`'s temporary folder.
    ///
    /// - Parameters:
    ///   - request: filled from the mix, `outputGain` ignored (this job
    ///     chooses it).
    ///   - layout: planned for this mix with `engine.stems`. Its temporary
    ///     folder must already exist, be empty, and be recorded for cleanup;
    ///     the job never creates, renames or removes it.
    ///   - persistedGain: a gain an earlier attempt chose with the same model
    ///     (`StemJobQueue.outputGain(forJob:model:)`). Used as is, so pass A
    ///     is skipped: one engine run that clamps rather than re-runs.
    ///   - ditherSeed: `TPDFDither.seed(forJob:)`.
    ///   - onGainChosen: called once pass A has chosen a gain and before the
    ///     re-run starts, so the queue can persist it with `engine.model` and
    ///     an interrupted re-run never pays for pass A again.
    ///   - onProgress: the attempt's fraction; see `StemRenderProgress`.
    /// - Returns: verified, flushed stems in the temporary folder.
    /// - Throws: `StemWriterError`, a `SeparationError` from the engine, or
    ///   `CancellationError`, unwrapped. On any throw the temporary folder is
    ///   left empty (the files this job wrote are removed) and the engine is
    ///   free.
    @concurrent
    func run(
        _ request: SeparationRequest,
        layout: StemLayout,
        persistedGain: Float? = nil,
        ditherSeed: UInt64,
        onGainChosen: @escaping @Sendable (Float) -> Void = { _ in },
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> StemRenderResult {
        guard request.frameCount > 0, request.channelCount > 0, request.sampleRate > 0,
              layout.stems == engine.stems else { throw StemWriterError.malformedOutput }
        // The runner refuses these before the attempt; this is the job's own
        // guard, for any other caller.
        guard !StemWriter.exceedsSizeLimit(
            frameCount: request.frameCount, channelCount: request.channelCount, format: layout.fileFormat
        ) else { throw StemWriterError.exceedsWAVSizeLimit }
        let estimate = layout.estimatedBytes(frames: request.frameCount, channelCount: request.channelCount)

        var progress = StemRenderProgress(report: onProgress)
        // A remembered gain that is not a usable number is ignored, and pass A
        // runs as if there were none.
        let remembered = persistedGain.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        var gain = remembered ?? 1
        var mode: StemWriter.Mode = remembered == nil ? .optimistic : .final
        var engineRuns = 0

        while true {
            try Task.checkCancellation()

            var passRequest = request
            passRequest.outputGain = gain
            let io = StemWriterQueue(StemWriter(
                layout: layout,
                frameCount: request.frameCount,
                sampleRate: request.sampleRate,
                channelCount: request.channelCount,
                mode: mode,
                ditherSeed: ditherSeed,
                encoderFactory: encoderFactory,
                flush: flush
            ))
            try await io.perform { _ in try checkSpace(remaining: estimate, estimate: estimate, at: layout.mixURL) }
            let run = engine.separate(passRequest)
            engineRuns += 1

            let outcome: StemWriter.Outcome
            do {
                try await io.perform { io in
                    try io.writer.open()
                    io.checkedAt = io.writer.bytesWritten
                }
                for try await event in run {
                    switch event {
                    case .progress(_, let fraction):
                        progress.engineReported(fraction)
                    case .block(let block):
                        let passedCeiling = try await io.perform { io -> Bool in
                            let writer = io.writer
                            if writer.isEncoding, writer.bytesWritten - io.checkedAt >= diskCheckIntervalBytes {
                                try checkSpace(remaining: estimate - writer.bytesWritten, estimate: estimate, at: layout.mixURL)
                                io.checkedAt = writer.bytesWritten
                            }
                            let wasEncoding = writer.isEncoding
                            try writer.append(block)
                            return wasEncoding && !writer.isEncoding
                        }
                        if passedCeiling {
                            // Pass A just passed the ceiling: a re-run follows.
                            progress.addPass()
                        }
                    }
                }
                outcome = try await io.perform { try $0.writer.finish() }
                try Task.checkCancellation()
            } catch {
                // A no-op on a run that already ended; otherwise it waits for
                // the engine's cleanup, so the engine is free when we return.
                await run.cancel()
                await io.perform { $0.writer.abort() }
                throw error
            }

            switch outcome {
            case .prepared(let prepared, let clampedSamples):
                progress.finished()
                return StemRenderResult(
                    prepared: prepared,
                    outputGain: gain,
                    clampedSamples: clampedSamples,
                    engineRuns: engineRuns
                )
            case .needsGain(let chosen):
                // Only an optimistic pass asks, and it runs at most once.
                gain = chosen
                mode = .final
                progress.nextPass()
                onGainChosen(chosen)
            }
        }
    }

    /// Throws unless writing `remaining` more bytes would still leave the
    /// stems reserve free. An unknown free space fails closed: the reserve
    /// protects the next take, so doubt counts as no.
    private func checkSpace(remaining: Int64, estimate: Int64, at mixURL: URL) throws {
        guard let available = availableBytes(mixURL),
              available - max(remaining, 0) >= DiskSpace.stemsReserveBytes else {
            throw StemWriterError.insufficientSpace(requiredBytes: estimate)
        }
    }
}

// MARK: - The writer's queue

/// Confines one `StemWriter` to a serial GCD queue of its own at `.utility`
/// and runs every blocking call on it, so file I/O never occupies a
/// concurrency-pool thread. The same pattern as the engine's executor
/// (`CoreMLSeparationEngine`): work that may block goes to a queue made for
/// it, at a priority under the take's.
///
/// One per engine run: if a volume hangs, only that queue's thread waits, and
/// a later attempt gets a fresh queue rather than one stuck behind it.
///
/// `@unchecked Sendable`: `writer` and `checkedAt` are touched only inside
/// `perform`'s body, which runs on `queue`, one call at a time.
nonisolated final class StemWriterQueue: @unchecked Sendable {
    /// The label of every writer queue, so a test can tell it from the pool.
    static let label = "com.mdebritto.HomeRec.stems.writer"

    let writer: StemWriter
    /// Bytes written at the last free-space check.
    var checkedAt: Int64 = 0
    private let queue = DispatchQueue(label: StemWriterQueue.label, qos: .utility, autoreleaseFrequency: .workItem)

    init(_ writer: StemWriter) {
        self.writer = writer
    }

    /// Runs `body` on the queue and returns its result. The continuation is
    /// resumed exactly once, with whatever `body` returned or threw.
    func perform<T: Sendable>(_ body: @escaping @Sendable (StemWriterQueue) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self) }) }
        }
    }

    func perform(_ body: @escaping @Sendable (StemWriterQueue) -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async {
                body(self)
                continuation.resume()
            }
        }
    }
}

// MARK: - Progress

/// One attempt's progress, rescaled from the engine's per-run fraction.
///
/// The engine reports `f` in [0, 1] per run, across its own two passes
/// (analysing, then separating). The attempt's fraction `p` is piecewise
/// linear in `f`:
///
/// - With no re-run in sight, `p = f`.
/// - When pass A first passes the ceiling, at `p₀` and engine fraction `f₀`,
///   the work left is the rest of pass A (`1 − f₀`, still computed, to
///   measure the peak) plus a whole re-run (`1`). The remaining span
///   `1 − p₀` is split between them in that proportion: the rest of pass A
///   maps onto `p₀ … p₁` with `p₁ = p₀ + (1 − p₀)(1 − f₀)/(2 − f₀)`, and the
///   re-run maps `f` onto `p₁ … 1`.
///
/// So `p` is continuous, never goes down (each step is a non-negative slope
/// from where the last one ended, and reports are also floored at the last
/// value sent), and reaches 1 only when the last run has finished. It may
/// restart at 0 only in a new attempt, never in this one.
nonisolated struct StemRenderProgress {
    private let report: @Sendable (Double) -> Void
    /// `p` at the start of the current segment.
    private var base: Double = 0
    /// Engine fraction at the start of the current segment.
    private var engineStart: Double = 0
    /// Engine work, in runs, that the rest of `[base, 1]` covers.
    private var engineWorkLeft: Double = 1
    private var lastEngine: Double = 0
    private var last: Double = 0
    private var hasReported = false

    init(report: @escaping @Sendable (Double) -> Void) {
        self.report = report
    }

    /// The current run reported `fraction`.
    mutating func engineReported(_ fraction: Double) {
        let engine = min(max(fraction, 0), 1)
        lastEngine = max(lastEngine, engine)
        let value = base + (lastEngine - engineStart) * (1 - base) / engineWorkLeft
        send(value)
    }

    /// A re-run will follow the current run: from here on, the rest of this
    /// run and one whole run share what is left.
    mutating func addPass() {
        base = last
        engineStart = lastEngine
        engineWorkLeft = (1 - lastEngine) + 1
    }

    /// The current run ended and the re-run starts at engine fraction 0.
    mutating func nextPass() {
        engineReported(1)
        base = last
        engineStart = 0
        lastEngine = 0
        engineWorkLeft = 1
    }

    mutating func finished() {
        send(1)
    }

    private mutating func send(_ value: Double) {
        let clamped = min(max(value, last), 1)
        guard clamped > last || !hasReported else { return }
        hasReported = true
        last = clamped
        report(clamped)
    }
}

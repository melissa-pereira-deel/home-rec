//
//  StemWriter.swift
//  HomeRec
//
//  Turns one engine run's blocks into one finished file per stem, inside the
//  layout's hidden temporary folder, through the take's own encoders.
//
//  What it guarantees when `finish` returns `.prepared`: every file exists
//  under its final name, has exactly the mix's frame count, rate and channel
//  count, was reopened and checked, and has been flushed to disk together
//  with the folder. Nothing is ever written outside the temporary folder;
//  making the stems visible is `StemLayout.commit`, which is the queue's call.
//
//  The folder is the caller's, never the writer's: it exists and is empty
//  before `open`, it is already on the queue's cleanup list, and it outlives
//  the writer. The runner owns its whole lifetime (crash recovery included),
//  so a writer that made or removed it would race the runner's own cleanup.
//  The writer creates only its stem files, and on any failure removes only
//  those.
//
//  Clipping. Stems are never normalised one by one, because they must still
//  sum to the mix. An `.optimistic` writer tracks the peak across every stem
//  and channel; the moment a sample passes the format's ceiling it stops
//  encoding, deletes what it wrote, and only measures from then on, so the
//  render job can run the engine once more with one common gain. A `.final`
//  writer (that second run, or a run with a gain remembered from earlier)
//  clamps instead and counts what it clamped. There is never a third run.
//
//  Threading: like the encoders it drives (`AudioFileEncoder.swift`), it is
//  not thread-safe and not `Sendable`. Every call blocks on file I/O, so the
//  render job confines it to its own serial queue (`StemWriterQueue`), the
//  only thing that touches it.
//

import AVFoundation
import Darwin

/// How a stem render ended without stems. The job queue maps each case onto
/// its own vocabulary (`failure`).
nonisolated enum StemWriterError: Error, Equatable, Sendable {
    /// An encoder, or the temporary folder, failed: a full or ejected disk, no
    /// permission, a folder that is not there. Whatever was written has been
    /// removed.
    case writeFailed
    /// A finished file did not read back with the expected length, size or
    /// format. Whatever was written has been removed.
    case verificationFailed
    /// Writing the rest of the stems would leave less than
    /// `DiskSpace.stemsReserveBytes` free. Carries the space the whole job's
    /// stems need (`StemLayout.estimatedBytes`).
    case insufficientSpace(requiredBytes: Int64)
    /// WAV stems of this take would pass the WAV size limit. Only an M4A take
    /// can (its stems are WAV); found before any work starts.
    case exceedsWAVSizeLimit
    /// The engine's output did not match the request: a missing or extra
    /// stem, the wrong channel count or rate, a gap, an overlap, a short run,
    /// or a sample that is not finite.
    case malformedOutput

    /// What the job queue records: nil means the take should be skipped
    /// rather than failed, because no retry can ever succeed.
    var failure: StemsFailure? {
        switch self {
        case .writeFailed, .verificationFailed: return .writeFailed
        case .insufficientSpace(let requiredBytes): return .insufficientSpace(requiredBytes: requiredBytes)
        case .malformedOutput: return .engine
        case .exceedsWAVSizeLimit: return nil
        }
    }
}

nonisolated final class StemWriter {

    /// What happens to a sample above the format's ceiling.
    enum Mode: Equatable, Sendable {
        /// Pass A: stop encoding and measure, so the job can re-run with a gain.
        case optimistic
        /// Pass B (or a remembered gain): clamp, and count.
        case final
    }

    enum Outcome: Equatable, Sendable {
        /// Every stem is written, verified and flushed.
        case prepared(PreparedStems, clampedSamples: Int)
        /// Pass A passed the ceiling. Nothing is left on disk. Re-run the
        /// engine with this `outputGain`.
        case needsGain(Float)
    }

    /// Makes a fresh, unopened encoder for one stem file.
    typealias EncoderFactory = (StemFileFormat) throws -> any AudioFileEncoder

    /// Makes a file, or the folder of the stems, safe on the disk before it
    /// returns. `full` is for the last one. Only tests pass another than
    /// `flush(_:full:)`: they can't see what it does to the drive, but they can
    /// see when it is asked, and refuse.
    typealias Flush = (_ url: URL, _ full: Bool) throws -> Void

    /// The take encoders, unchanged: `WAVWriter` for 16-bit WAV (fed codes
    /// already rounded and dithered here, see `TPDFDither`) and `FLACEncoder`
    /// for 24-bit FLAC.
    static func defaultEncoder(for format: StemFileFormat) -> any AudioFileEncoder {
        switch format {
        case .wav16: return WAVWriter()
        case .flac24: return FLACEncoder()
        }
    }

    /// The largest magnitude a stem may reach before it counts as clipping.
    /// - 16-bit: one LSB under full scale, so the ±1 LSB of dither on top can
    ///   never reach the clamp: `1 − 2/32767`.
    /// - 24-bit: the largest positive code, `1 − 2⁻²³`.
    static func ceiling(for format: StemFileFormat) -> Float {
        switch format {
        case .wav16: return 1 - 2 / TPDFDither.pcm16Scale
        case .flac24: return 1 - 0x1p-23
        }
    }

    /// Whether stems of `frameCount` frames of `channelCount` channels are past
    /// what a file in `format` can hold. Only WAV has such a limit
    /// (`WAVWriter.maximumDataBytes`: 6 h 45 m of 44.1 kHz stereo), and only an
    /// M4A take's stems can reach it, since a WAV take's own file already fits.
    /// Pure, so it is decided from the mix's length before an attempt touches
    /// the disk or the engine; no retry can change the answer.
    static func exceedsSizeLimit(frameCount: Int64, channelCount: Int, format: StemFileFormat) -> Bool {
        guard format == .wav16 else { return false }
        let dataBytes = frameCount.multipliedReportingOverflow(by: Int64(channelCount) * 2)
        return dataBytes.overflow || dataBytes.partialValue > Int64(WAVWriter.maximumDataBytes)
    }

    /// The common gain that brings `peak` just under `ceiling`. A hair under,
    /// so the engine's own rounding when it applies the gain can't push a
    /// sample back over.
    static func gain(bringing peak: Float, under ceiling: Float) -> Float {
        guard peak > ceiling else { return 1 }
        return ceiling / peak * (1 - 0x1p-20)
    }

    let layout: StemLayout
    let frameCount: Int64
    let sampleRate: Double
    let channelCount: Int
    let mode: Mode

    /// Bytes this writer has put in its temporary folder so far, counted the
    /// way `StemLayout.estimatedBytes` counts them (header allowance at open,
    /// then raw PCM per block, which for FLAC is an upper bound), so
    /// `estimate − bytesWritten` never under-states what is still to come.
    /// Back to 0 once the writer stops encoding.
    private(set) var bytesWritten: Int64 = 0
    /// The largest finite magnitude seen so far, before any clamp.
    private(set) var peak: Float = 0
    /// Samples clamped to the ceiling (`.final` only).
    private(set) var clampedSamples = 0
    /// One past the last frame received.
    private(set) var nextFrame: Int64 = 0

    private enum State {
        case unopened, encoding, measuring, finished, aborted
    }
    private var state = State.unopened

    /// True while blocks are still being encoded, as opposed to measured or
    /// not yet opened.
    var isEncoding: Bool { state == .encoding }

    private let ceiling: Float
    private let ditherSeed: UInt64
    private let encoderFactory: EncoderFactory
    private let flush: Flush
    private let bufferFormat: AVAudioFormat?
    /// Parallel to `layout.stems`.
    private var encoders: [any AudioFileEncoder] = []
    private var dithers: [TPDFDither] = []
    /// Reused across blocks, one per stem, so a long take allocates no audio
    /// memory per block.
    private var buffers: [AVAudioPCMBuffer] = []
    /// Every stem file this writer has created, or tried to: the only things
    /// it may ever remove.
    private var createdFiles: [URL] = []

    /// - Parameters:
    ///   - frameCount, sampleRate, channelCount: the mix's, from the request.
    ///   - ditherSeed: the job's seed (`TPDFDither.seed(forJob:)`). Each stem
    ///     draws from its own stream, restarted for every writer, so a re-run
    ///     dithers identically.
    init(
        layout: StemLayout,
        frameCount: Int64,
        sampleRate: Double,
        channelCount: Int,
        mode: Mode,
        ditherSeed: UInt64,
        encoderFactory: @escaping EncoderFactory = StemWriter.defaultEncoder(for:),
        flush: @escaping Flush = StemWriter.flush(_:full:)
    ) {
        self.layout = layout
        self.frameCount = frameCount
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.mode = mode
        self.ceiling = Self.ceiling(for: layout.fileFormat)
        self.ditherSeed = ditherSeed
        self.encoderFactory = encoderFactory
        self.flush = flush
        // The encoders' exact input format: standard Float32, non-interleaved.
        // `FLACEncoder` refuses anything not equal to it.
        self.bufferFormat = channelCount > 0 && sampleRate > 0
            ? AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channelCount))
            : nil
    }

    // MARK: Lifecycle

    /// Creates one file per stem in the existing temporary folder. I/O.
    func open() throws {
        // Misuse is the job's bug, but it must never crash the app a take
        // may be recording in: it fails the attempt instead.
        guard state == .unopened else { throw StemWriterError.writeFailed }
        guard let bufferFormat else { throw StemWriterError.malformedOutput }
        state = .encoding
        for stem in layout.stems {
            let encoder: any AudioFileEncoder
            let url = layout.temporaryFileURL(for: stem)
            // Listed before the attempt: an encoder can leave a partial file
            // behind when `createFile` fails halfway. The folder was empty, so
            // whatever is at this name is ours.
            createdFiles.append(url)
            do {
                encoder = try encoderFactory(layout.fileFormat)
                try encoder.createFile(at: url, sampleRate: sampleRate, channels: channelCount)
            } catch {
                throw StemWriterError.writeFailed
            }
            encoders.append(encoder)
            dithers.append(TPDFDither(seed: TPDFDither.seed(ditherSeed, stem: stem)))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: bufferFormat, frameCapacity: 4_096) else {
                throw StemWriterError.writeFailed
            }
            buffers.append(buffer)
            bytesWritten += layout.fileFormat == .wav16 ? StemLayout.wavHeaderBytes : StemLayout.flacHeaderAllowanceBytes
        }
    }

    /// Takes the next block. It must start where the previous one ended, carry
    /// exactly the layout's stems at the request's rate and channel count, and
    /// hold only finite samples.
    func append(_ block: StemBlock) throws {
        guard state == .encoding || state == .measuring else { throw StemWriterError.writeFailed }
        guard block.startFrame == nextFrame,
              block.endFrame <= frameCount,
              block.channelCount == channelCount,
              block.sampleRate == sampleRate,
              block.stems == Set(layout.stems) else { throw StemWriterError.malformedOutput }

        // The whole block's peak first, across every stem, so a block that
        // clips is never half encoded.
        var blockPeak: Float = 0
        for channels in block.samples.values {
            for channel in channels {
                for sample in channel {
                    guard sample.isFinite else { throw StemWriterError.malformedOutput }
                    blockPeak = max(blockPeak, abs(sample))
                }
            }
        }
        peak = max(peak, blockPeak)
        nextFrame = block.endFrame

        if state == .encoding, mode == .optimistic, blockPeak > ceiling {
            stopEncoding()
            state = .measuring
        }
        guard state == .encoding else { return }

        for (index, stem) in layout.stems.enumerated() {
            // Non-nil: `stems` was checked above.
            let channels = block.samples[stem] ?? []
            let buffer = try buffer(at: index, frames: block.frameCount)
            guard let destination = buffer.floatChannelData else { throw StemWriterError.writeFailed }
            fill(destination, from: channels, frames: block.frameCount, stem: index)
            do {
                try encoders[index].writeBuffer(buffer)
            } catch {
                throw StemWriterError.writeFailed
            }
        }
        bytesWritten += Int64(layout.stems.count) * Int64(block.frameCount) * Int64(channelCount)
            * Int64(layout.fileFormat.bitsPerSample / 8)
    }

    /// Ends the pass. After the last block: either the stems are finalised,
    /// verified and flushed, or (pass A over the ceiling) the gain to re-run
    /// with. On a throw, call `abort`.
    func finish() throws -> Outcome {
        guard state == .encoding || state == .measuring else { throw StemWriterError.writeFailed }
        guard nextFrame == frameCount else { throw StemWriterError.malformedOutput }
        if state == .measuring {
            state = .finished
            return .needsGain(Self.gain(bringing: peak, under: ceiling))
        }

        for encoder in encoders {
            do {
                try encoder.finalize()
            } catch {
                throw StemWriterError.writeFailed
            }
        }
        encoders.removeAll()
        buffers.removeAll()

        for stem in layout.stems {
            try verify(layout.temporaryFileURL(for: stem))
        }
        // One `fsync` per file, then one full flush: `F_FULLFSYNC` empties the
        // whole drive's cache, so once is enough for every file before it.
        for stem in layout.stems {
            try flush(layout.temporaryFileURL(for: stem), false)
        }
        try flush(layout.temporaryDirectory, true)
        state = .finished
        return .prepared(PreparedStems(verifiedLayout: layout), clampedSamples: clampedSamples)
    }

    /// Closes every encoder and removes the files this writer created,
    /// leaving the folder itself, empty, to its owner. Idempotent and never
    /// throws; waits on nothing but local file calls.
    func abort() {
        guard state != .aborted else { return }
        state = .aborted
        encoders.removeAll()
        buffers.removeAll()
        removeCreatedFiles()
    }

    // MARK: Encoding

    /// Pass A went over the ceiling: nothing it wrote can be used.
    private func stopEncoding() {
        encoders.removeAll()
        buffers.removeAll()
        removeCreatedFiles()
        bytesWritten = 0
    }

    /// Only after the encoders are released, so no handle writes on after the
    /// unlink.
    private func removeCreatedFiles() {
        for url in createdFiles {
            try? FileManager.default.removeItem(at: url)
        }
        createdFiles.removeAll()
    }

    private func buffer(at index: Int, frames: Int) throws -> AVAudioPCMBuffer {
        if buffers[index].frameCapacity < AVAudioFrameCount(frames) {
            guard let bufferFormat,
                  let larger = AVAudioPCMBuffer(pcmFormat: bufferFormat, frameCapacity: AVAudioFrameCount(frames)) else {
                throw StemWriterError.writeFailed
            }
            buffers[index] = larger
        }
        buffers[index].frameLength = AVAudioFrameCount(frames)
        return buffers[index]
    }

    /// Copies one stem's block into `destination`, clamping in `.final` mode
    /// and, for 16-bit, rounding with dither to the codes the WAV writer will
    /// store. Samples are visited frame by frame, channels interleaved, the
    /// order the WAV file stores them, so the noise sequence is fixed by the
    /// file's layout alone.
    private func fill(
        _ destination: UnsafePointer<UnsafeMutablePointer<Float>>,
        from channels: [[Float]],
        frames: Int,
        stem index: Int
    ) {
        let isPCM16 = layout.fileFormat == .wav16
        for frame in 0..<frames {
            for channel in 0..<channelCount {
                var sample = channels[channel][frame]
                if sample > ceiling || sample < -ceiling {
                    // Only `.final` gets here: `.optimistic` stopped encoding.
                    clampedSamples += 1
                    sample = sample > 0 ? ceiling : -ceiling
                }
                if isPCM16 {
                    let code = TPDFDither.pcm16Code(sample, dither: dithers[index].next())
                    sample = TPDFDither.wavWriterInput(for: code)
                }
                destination[channel][frame] = sample
            }
        }
    }

    // MARK: Verification

    /// Reopens a finished file: it must decode at exactly the mix's length,
    /// rate and channel count, and a WAV must be exactly header plus PCM.
    private func verify(_ url: URL) throws {
        guard let file = try? AVAudioFile(forReading: url),
              file.length == frameCount,
              file.fileFormat.sampleRate == sampleRate,
              Int(file.fileFormat.channelCount) == channelCount else {
            throw StemWriterError.verificationFailed
        }
        if layout.fileFormat == .wav16 {
            let expected = StemLayout.wavHeaderBytes + frameCount * Int64(channelCount) * 2
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
            guard size?.int64Value == expected else { throw StemWriterError.verificationFailed }
        }
    }

    /// Flushes a file or folder to stable storage. `full` adds `F_FULLFSYNC`
    /// where the volume supports it (it also empties the drive's cache, which
    /// `fsync` does not on macOS), falling back to plain `fsync` where it
    /// doesn't (some network volumes).
    static func flush(_ url: URL, full: Bool) throws {
        let flushed = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            let descriptor = Darwin.open(path, O_RDONLY)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            return (full && fcntl(descriptor, F_FULLFSYNC) == 0) || fsync(descriptor) == 0
        }
        guard flushed else { throw StemWriterError.writeFailed }
    }
}

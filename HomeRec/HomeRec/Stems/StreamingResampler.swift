//
//  StreamingResampler.swift
//  HomeRec
//
//  Moves one audio stream between a take's sample rate and the separation
//  model's rate, block by block, with a frame-exact length and no shift in time.
//
//  Why exact matters: stems are dropped into a DAW next to the take and must
//  line up at 0:00 and end on the same frame. A converter's natural output
//  length drifts by a frame or so from the ideal ratio (it rounds up at the
//  end-of-stream flush), and a converter primed the wrong way delays everything
//  by its filter length (≈ 580 frames at 48 → 44.1 kHz). Both are invisible in
//  a listening test and obvious in a DAW.
//
//  How exactness is achieved:
//    · `primeMethod = .normal` lets `AVAudioConverter` assume silence before
//      the first frame and output from time zero, so there is no delay to
//      compensate. Measured on macOS 26: an impulse comes back within 0.05
//      sample of its ideal position; with `.none` it arrives ~581 frames late.
//    · While streaming, the stage never emits more than `floor(in · to/from)`
//      frames (nor more than an explicit target), which can only be at or
//      below the final length. Anything the converter produces beyond that is
//      carried to the next call, so nothing is ever emitted and then needed
//      back.
//    · `finish()` drains the converter with `.endOfStream`, then trims or
//      zero-pads so the stream totals exactly the target length.
//
//  ⚠️ Ownership: one instance per stream, owned by exactly one caller (the
//  separation engine's actor) for the stream's whole life. `AVAudioConverter`
//  is declared Sendable but carries mutable resampler state, so the compiler
//  will not stop a second caller. Sharing one converter between streams, or
//  rebuilding/`reset()`-ing it between blocks, puts a discontinuity at every
//  seam (see `AudioFormatNormalizer.converter(for:)`). The type is deliberately
//  not `Sendable`.
//

import AVFoundation

/// Why a `StreamingResampler` could not be built or could not convert.
///
/// Kept local to the stage; the separation engine maps every case to its own
/// `resamplingFailed` error.
nonisolated enum StreamingResamplerError: Error, Equatable {
    /// Only 44.1 and 48 kHz stereo are supported: those are the take rates
    /// (M4A is 44.1 kHz, WAV and FLAC are 48 kHz) and the model rate.
    case unsupportedFormat(sampleRate: Double, channels: AVAudioChannelCount)
    /// `AVAudioConverter` refused the format pair, or a buffer could not be
    /// allocated.
    case converterUnavailable
    /// A block's format differs from the one the stage was built for.
    case formatMismatch
    /// `AVAudioConverter` reported an error while converting.
    case conversionFailed(code: Int)
    /// A negative explicit output length.
    case invalidOutputFrameCount(Int64)
    /// `process` or `finish` was called after `finish`.
    case alreadyFinished
}

/// Resamples one non-interleaved Float32 stream between 44.1 and 48 kHz.
///
/// Call `process(_:)` for each block, of any size, then `finish()` once. The
/// concatenation of everything returned is exactly `outputFrameCount` frames
/// long, or `expectedOutputFrames(forInputFrames:)` of the total input when no
/// explicit count was given. Equal rates bypass the converter entirely, so a
/// 44.1 kHz M4A take passes through bit-exact.
///
/// Explicitly `nonisolated`: the app target defaults to `MainActor`, and this
/// stage runs on the engine's actor, never on the main thread.
nonisolated final class StreamingResampler {

    /// The rates the stage accepts, as exact integers so length arithmetic
    /// never goes through floating point.
    static let supportedSampleRates: Set<Int> = [44_100, 48_000]

    let inputFormat: AVAudioFormat
    let outputFormat: AVAudioFormat

    /// True when the rates are equal and no converter exists.
    var isIdentity: Bool { converter == nil }

    /// The converter's quality settings, so tests can pin them; nil for the
    /// identity bypass. Weaker settings still measure far inside the fidelity
    /// gates on this hardware, so only a direct check catches a regression.
    var converterSettings: (quality: Int, algorithm: String?, primeMethod: AVAudioConverterPrimeMethod)? {
        converter.map { ($0.sampleRateConverterQuality, $0.sampleRateConverterAlgorithm, $0.primeMethod) }
    }

    private let fromRate: Int64
    private let toRate: Int64
    /// Nil for the identity bypass, and never rebuilt for the stream's life.
    private let converter: AVAudioConverter?
    /// The exact total the caller asked for, e.g. the mix's frame count on the
    /// way back from the model rate.
    private let targetFrameCount: Int64?

    private var inputFrames: Int64 = 0
    private var emittedFrames: Int64 = 0
    /// Output produced beyond what could safely be emitted yet. A few frames at
    /// most, so memory stays flat however long the stream is.
    private var carry: [[Float]]
    private var isFinished = false

    /// - Parameters:
    ///   - fromSampleRate: The input rate, 44 100 or 48 000.
    ///   - toSampleRate: The output rate, 44 100 or 48 000.
    ///   - channels: Must be 2.
    ///   - outputFrameCount: The exact total to deliver. Pass the mix's frame
    ///     count when returning stems to the take's rate, because
    ///     `round(round(N · r) / r)` is not always `N`. Nil means
    ///     `round(totalInput · to/from)`.
    init(
        fromSampleRate: Double,
        toSampleRate: Double,
        channels: AVAudioChannelCount = 2,
        outputFrameCount: Int64? = nil
    ) throws {
        for rate in [fromSampleRate, toSampleRate] {
            guard channels == 2,
                  rate == rate.rounded(),
                  Self.supportedSampleRates.contains(Int(rate)) else {
                throw StreamingResamplerError.unsupportedFormat(sampleRate: rate, channels: channels)
            }
        }
        if let outputFrameCount, outputFrameCount < 0 {
            throw StreamingResamplerError.invalidOutputFrameCount(outputFrameCount)
        }
        guard let input = AVAudioFormat(standardFormatWithSampleRate: fromSampleRate, channels: channels),
              let output = AVAudioFormat(standardFormatWithSampleRate: toSampleRate, channels: channels) else {
            throw StreamingResamplerError.converterUnavailable
        }
        inputFormat = input
        outputFormat = output
        fromRate = Int64(fromSampleRate)
        toRate = Int64(toSampleRate)
        targetFrameCount = outputFrameCount
        carry = Array(repeating: [], count: Int(channels))

        if fromRate == toRate {
            converter = nil
        } else {
            guard let built = AVAudioConverter(from: input, to: output) else {
                throw StreamingResamplerError.converterUnavailable
            }
            built.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            built.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            // Zero latency: leading frames are taken as silence, so output
            // frame k corresponds to input time k · from/to with no offset.
            built.primeMethod = .normal
            converter = built
        }
    }

    /// `round(inputFrames · to/from)`, half away from zero, in exact integers.
    static func expectedOutputFrames(forInputFrames inputFrames: Int64, from: Int64, to: Int64) -> Int64 {
        (2 * inputFrames * to + from) / (2 * from)
    }

    /// The length the stream will have for `inputFrames` of input when no
    /// explicit `outputFrameCount` was given.
    func expectedOutputFrames(forInputFrames inputFrames: Int64) -> Int64 {
        Self.expectedOutputFrames(forInputFrames: inputFrames, from: fromRate, to: toRate)
    }

    /// Resample one block. The result may be shorter than the ratio suggests,
    /// or empty: the converter holds back a filter's worth of frames until it
    /// sees more input or `finish()`.
    func process(_ block: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        guard !isFinished else { throw StreamingResamplerError.alreadyFinished }
        guard block.format == inputFormat else { throw StreamingResamplerError.formatMismatch }

        inputFrames += Int64(block.frameLength)
        let produced: [[Float]]
        if let converter {
            produced = try convert(block, with: converter)
        } else {
            produced = Self.samples(of: block)
        }

        var limit = inputFrames * toRate / fromRate
        if let targetFrameCount { limit = min(limit, targetFrameCount) }
        return try emit(produced, upTo: limit, padToLimit: false)
    }

    /// Flush the converter and return the stream's last frames, trimmed or
    /// zero-padded so the whole stream has exactly its target length.
    func finish() throws -> AVAudioPCMBuffer {
        guard !isFinished else { throw StreamingResamplerError.alreadyFinished }
        isFinished = true

        var tail: [[Float]] = Array(repeating: [], count: Int(outputFormat.channelCount))
        if let converter {
            tail = try drain(converter)
        }
        let target = targetFrameCount ?? expectedOutputFrames(forInputFrames: inputFrames)
        return try emit(tail, upTo: target, padToLimit: true)
    }

    // MARK: - Converter

    private func convert(_ block: AVAudioPCMBuffer, with converter: AVAudioConverter) throws -> [[Float]] {
        var collected: [[Float]] = Array(repeating: [], count: Int(outputFormat.channelCount))
        guard block.frameLength > 0 else { return collected }

        // The input block is `@Sendable` in signature only: `convert` calls it
        // synchronously on this thread and is done with it before returning,
        // so the buffer never crosses a concurrency domain.
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = block
        let capacity = AVAudioFrameCount(Int64(block.frameLength) * toRate / fromRate + 64)
        while true {
            let output = try makeOutputBuffer(capacity: capacity)
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                guard let next = pending else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                pending = nil
                inputStatus.pointee = .haveData
                return next
            }
            if status == .error || conversionError != nil {
                throw StreamingResamplerError.conversionFailed(code: conversionError?.code ?? -1)
            }
            Self.append(output, to: &collected)
            // `.inputRanDry` is the normal end of a block. `.haveData` means
            // the output buffer filled before the input was used up.
            guard status == .haveData else { break }
        }
        return collected
    }

    /// Send end-of-stream and collect the converter's tail. Without this the
    /// last few hundred frames, still inside the filter, are lost.
    private func drain(_ converter: AVAudioConverter) throws -> [[Float]] {
        var collected: [[Float]] = Array(repeating: [], count: Int(outputFormat.channelCount))
        while true {
            let output = try makeOutputBuffer(capacity: 4096)
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            if status == .error || conversionError != nil {
                throw StreamingResamplerError.conversionFailed(code: conversionError?.code ?? -1)
            }
            Self.append(output, to: &collected)
            if status == .endOfStream || output.frameLength == 0 { break }
        }
        return collected
    }

    // MARK: - Length control

    /// Emit carried and newly produced frames up to the running total `limit`.
    /// Extra frames are carried; with `padToLimit`, a shortfall is zero-filled
    /// and the rest is discarded.
    private func emit(_ produced: [[Float]], upTo limit: Int64, padToLimit: Bool) throws -> AVAudioPCMBuffer {
        let channelCount = Int(outputFormat.channelCount)
        var available = carry
        for channel in 0..<channelCount {
            available[channel].append(contentsOf: produced[channel])
        }
        let availableCount = Int64(available[0].count)
        let room = max(0, limit - emittedFrames)
        let count = padToLimit ? room : min(room, availableCount)

        let output = try makeOutputBuffer(capacity: AVAudioFrameCount(count))
        output.frameLength = AVAudioFrameCount(count)
        let copied = Int(min(count, availableCount))
        if let channels = output.floatChannelData {
            for channel in 0..<channelCount {
                available[channel].withUnsafeBufferPointer { source in
                    guard let base = source.baseAddress else { return }
                    channels[channel].update(from: base, count: copied)
                }
                if count > Int64(copied) {
                    (channels[channel] + copied).initialize(repeating: 0, count: Int(count) - copied)
                }
            }
        }
        for channel in 0..<channelCount {
            carry[channel] = padToLimit ? [] : Array(available[channel].dropFirst(copied))
        }
        emittedFrames += count
        return output
    }

    private func makeOutputBuffer(capacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        // A zero-capacity buffer cannot be allocated, and an empty result is
        // legitimate, so allocate at least one frame.
        guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: max(capacity, 1)) else {
            throw StreamingResamplerError.converterUnavailable
        }
        return buffer
    }

    private static func samples(of buffer: AVAudioPCMBuffer) -> [[Float]] {
        let channelCount = Int(buffer.format.channelCount)
        guard let data = buffer.floatChannelData else {
            return Array(repeating: [], count: channelCount)
        }
        let frames = Int(buffer.frameLength)
        return (0..<channelCount).map { Array(UnsafeBufferPointer(start: data[$0], count: frames)) }
    }

    private static func append(_ buffer: AVAudioPCMBuffer, to collected: inout [[Float]]) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let data = buffer.floatChannelData else { return }
        for channel in collected.indices {
            collected[channel].append(contentsOf: UnsafeBufferPointer(start: data[channel], count: frames))
        }
    }
}

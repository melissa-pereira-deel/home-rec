//
//  M4AEncoder.swift
//  HomeRec
//
//  AAC-in-M4A conformer of AudioFileEncoder (BL-012). Encodes the captured
//  Float32 PCM stream to AAC via AVAssetWriter (44.1kHz, 256 kbps, stereo).
//
//  Like every encoder it runs entirely on AudioRecorder's serial processingQueue,
//  so it is not thread-safe by design — the owner guarantees serial access.
//
//  Impedance mismatch handled here: our contract is a *synchronous push*
//  (writeBuffer per buffer), while AVAssetWriterInput is push-but-async
//  (append only when `isReadyForMoreMediaData`, and `finishWriting` is async).
//  A small pending queue absorbs the rare not-ready window; finalize() drains it
//  and waits briefly for the async writer, then hands off any pending finish.
//

import Foundation
import AVFoundation
import CoreMedia
import os

enum M4AEncoderError: Error, LocalizedError, Equatable {
    case setupFailed
    case notOpen
    case writeFailed
    /// A buffer arrived whose rate/channels differ from what the writer input was
    /// configured for. Appending it would fail and cost the whole take at stop.
    case formatMismatch
    /// The writer closed, with a tail that could not be appended.
    case incompleteTake

    var errorDescription: String? {
        switch self {
        case .setupFailed:     return "Failed to set up the M4A encoder"
        case .notOpen:         return "M4A file is not open for writing"
        // Thrown from `writeBuffer` as well as `finalize` since BL-112, so the
        // copy can no longer name finalizing specifically.
        case .writeFailed:     return "Failed to write audio to the M4A file"
        case .formatMismatch:  return "Audio format changed mid-recording"
        case .incompleteTake:
            return "The M4A recording was saved without its full ending"
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .setupFailed:
            return "Check that the save folder exists and can be written to"
        case .notOpen:
            return "Call createFile() before writing data"
        case .writeFailed:
            return "Check that the disk has free space and is still connected"
        case .formatMismatch:
            return "Capture buffers must be normalised to the file's declared format before writing"
        case .incompleteTake:
            return "The audio written before the interruption is in your save folder"
        }
    }
}

/// Retains a one-shot completion after the initial wait on the processing
/// queue expires. The later wait suspends, leaving both queues responsive.
nonisolated final class M4AFinishPending: Error {
    private let completion = DispatchGroup()
    private let outcome = OSAllocatedUnfairLock<Result<Void, M4AEncoderError>?>(initialState: nil)

    init() {
        completion.enter()
    }

    func resolve(_ result: Result<Void, M4AEncoderError>) {
        let first = outcome.withLock { current in
            guard current == nil else { return false }
            current = result
            return true
        }
        if first { completion.leave() }
    }

    func wait(until deadline: DispatchTime) throws {
        guard completion.wait(timeout: deadline) == .success else { throw self }
        try checkOutcome()
    }

    func waitForClose() async throws {
        await withCheckedContinuation { continuation in
            completion.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
        try checkOutcome()
    }

    private func checkOutcome() throws {
        let result = outcome.withLock { $0 }
        try (result ?? .failure(.writeFailed)).get()
    }
}

nonisolated final class M4AEncoder: AudioFileEncoder {

    // AAC output config (BL-012).
    private let outputSampleRate: Double = 44_100
    private let bitRate: Int = 256_000

    /// Flush a movie fragment this often so the file on disk stays playable even
    /// if `finalize()` never runs (crash / force-quit). This is the M4A analogue
    /// of `WAVWriter.headerUpdateInterval` (BL-022): without it AVFoundation
    /// writes the `moov` atom *only* at `finishWriting`, and a mid-recording copy
    /// is completely unreadable — measured in BL-016, where fragmenting recovered
    /// everything up to the last flushed fragment. Recovery granularity equals
    /// this interval; the cost is ~6% larger output.
    static let fragmentIntervalSeconds: Double = 1.0

    /// Maximum time the serial processing queue waits for a close. The
    /// recording session stays open if the writer needs more time.
    static let finalizeBudget: TimeInterval = 5.0
    static let minimumFinishWait: TimeInterval = 0.5

    private let finalizeWait: TimeInterval
    private let deliverFinish: @Sendable (@escaping @Sendable () -> Void) -> Void

    init(
        finalizeWait: TimeInterval = M4AEncoder.finalizeBudget,
        deliverFinish: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { $0() }
    ) {
        self.finalizeWait = finalizeWait
        self.deliverFinish = deliverFinish
    }

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?

    /// Input (capture) sample rate, used to stamp presentation times. The AAC
    /// output rate differs; AVAssetWriter resamples and remaps timestamps.
    private var inputSampleRate: Double = 48_000
    /// Input channel count the writer input was configured for. A buffer with a
    /// different count cannot be appended to it (see the guard in `writeBuffer`).
    private var inputChannels: Int = 2
    private var totalInputFrames: Int64 = 0
    private(set) var createdFile: RecordingDrag?

    /// Buffers awaiting append while the input reports not-ready (FIFO).
    private var pending: [CMSampleBuffer] = []

    func createFile(at url: URL, sampleRate: Double, channels: Int) throws {
        inputSampleRate = sampleRate
        inputChannels = channels
        totalInputFrames = 0
        pending.removeAll()

        createdFile = nil
        // Let AVAssetWriter refuse collisions instead of deleting another file.

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .m4a) else {
            throw M4AEncoderError.setupFailed
        }
        // Must be set before `startWriting()` — see `fragmentIntervalSeconds`.
        writer.movieFragmentInterval = CMTime(
            seconds: Self.fragmentIntervalSeconds,
            preferredTimescale: 600
        )
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: outputSampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: bitRate
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true

        guard writer.canAdd(input) else { throw M4AEncoderError.setupFailed }
        writer.add(input)
        guard writer.startWriting() else { throw M4AEncoderError.setupFailed }
        writer.startSession(atSourceTime: .zero)

        createdFile = RecordingDrag(createdAt: url)
        self.writer = writer
        self.input = input
    }

    @discardableResult
    func writeBuffer(_ buffer: AVAudioPCMBuffer) throws -> AVAudioFrameCount {
        guard let input = input, writer != nil else { throw M4AEncoderError.notOpen }

        // Presentation times are stamped from the *declared* input rate while the
        // sample buffer's format description comes from the buffer's own — so a
        // rate mismatch drifts the timeline and reports a wrong duration. A
        // channel mismatch is worse: the writer input was configured for
        // `inputChannels`, so appending a differently-shaped buffer fails and
        // `finalize()` then throws `.writeFailed` — losing the entire take rather
        // than mistiming it. `AudioFormatNormalizer` should make this unreachable
        // (BL-112); reaching it must fail loudly, not silently.
        guard buffer.format.sampleRate == inputSampleRate,
              Int(buffer.format.channelCount) == inputChannels else {
            throw M4AEncoderError.formatMismatch
        }

        let pts = CMTime(value: totalInputFrames, timescale: CMTimeScale(inputSampleRate))
        guard let sample = Self.makeInterleavedSampleBuffer(from: buffer, presentationTime: pts) else {
            // Bad/empty buffer: drop it (matches the WAV path's hot-path tolerance).
            return 0
        }
        totalInputFrames += Int64(buffer.frameLength)

        pending.append(sample)
        guard drainPending(into: input) else { throw M4AEncoderError.writeFailed }
        return buffer.frameLength
    }

    /// Append as many pending buffers as the input will currently accept.
    ///
    /// - Returns: false once an append is refused. That return used to be
    ///   discarded, which made a rejected buffer invisible until `finalize()`
    ///   found `writer.status != .completed` and threw — by which point the whole
    ///   take was gone with no indication of when or why it broke.
    @discardableResult
    private func drainPending(
        into input: AVAssetWriterInput,
        until deadline: DispatchTime = .distantFuture
    ) -> Bool {
        while DispatchTime.now() < deadline, let head = pending.first, input.isReadyForMoreMediaData {
            guard input.append(head) else {
                // The writer has failed; every later append fails too. Stop and
                // let the caller surface it while there is still context.
                Log.recorder.error(
                    "M4A append rejected: \(self.writer?.error?.localizedDescription ?? "unknown", privacy: .public)"
                )
                return false
            }
            pending.removeFirst()
        }
        return true
    }

    func finalize() throws {
        guard let writer = writer, let input = input else { throw M4AEncoderError.notOpen }

        defer {
            self.writer = nil
            self.input = nil
            pending.removeAll()
        }

        let start = DispatchTime.now()
        let finishDeadline = start + finalizeWait
        let finishReserve = min(Self.minimumFinishWait, finalizeWait / 2)
        let drainDeadline = start + (finalizeWait - finishReserve)
        while !pending.isEmpty, DispatchTime.now() < drainDeadline {
            if !drainPending(into: input, until: drainDeadline) { break }
            if !pending.isEmpty { usleep(1_000) }
        }

        guard writer.status == .writing else { throw M4AEncoderError.writeFailed }
        let incomplete = !pending.isEmpty
        let finish = M4AFinishPending()
        input.markAsFinished()
        // After the handoff, only the AVFoundation completion reads the
        // writer. Retaining it here keeps its file open safely until then.
        let finishingWriter = UncheckedTransfer(writer)
        writer.finishWriting { [deliverFinish, createdFile] in
            deliverFinish {
                createdFile?.fileDidClose()
                let result: Result<Void, M4AEncoderError>
                if finishingWriter.value.status != .completed {
                    result = .failure(.writeFailed)
                } else if incomplete {
                    result = .failure(.incompleteTake)
                } else {
                    result = .success(())
                }
                finish.resolve(result)
            }
        }

        do {
            try finish.wait(until: finishDeadline)
        } catch let pending as M4AFinishPending {
            Log.recorder.info("M4A writer is still closing after the initial finish wait")
            throw pending
        }
    }

    // MARK: - PCM → CMSampleBuffer

    /// Convert a non-interleaved Float32 PCM buffer into an interleaved Float32
    /// `CMSampleBuffer` (the AAC encoder's preferred LPCM layout) stamped with
    /// `presentationTime`. The interleaved backing buffer is pinned to the sample
    /// buffer's lifetime via an attachment, since the sample buffer may sit in the
    /// pending queue and be appended after this call returns.
    private static func makeInterleavedSampleBuffer(
        from pcm: AVAudioPCMBuffer,
        presentationTime: CMTime
    ) -> CMSampleBuffer? {
        guard let src = pcm.floatChannelData else { return nil }
        let frames = Int(pcm.frameLength)
        let channels = Int(pcm.format.channelCount)
        guard frames > 0, channels > 0 else { return nil }

        guard let interleavedFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: pcm.format.sampleRate,
                channels: AVAudioChannelCount(channels),
                interleaved: true),
              let out = AVAudioPCMBuffer(pcmFormat: interleavedFormat, frameCapacity: AVAudioFrameCount(frames))
        else { return nil }
        out.frameLength = AVAudioFrameCount(frames)

        let dst = UnsafeMutableAudioBufferListPointer(out.mutableAudioBufferList)[0]
            .mData!.assumingMemoryBound(to: Float.self)
        for frame in 0..<frames {
            for channel in 0..<channels {
                dst[frame * channels + channel] = src[channel][frame]
            }
        }

        var asbd = interleavedFormat.streamDescription.pointee
        var formatDescription: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                extensions: nil, formatDescriptionOut: &formatDescription) == noErr,
              let format = formatDescription
        else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(pcm.format.sampleRate)),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
                allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                sampleCount: CMItemCount(frames), sampleTimingEntryCount: 1,
                sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
                sampleBufferOut: &sampleBuffer) == noErr,
              let sample = sampleBuffer
        else { return nil }

        guard CMSampleBufferSetDataBufferFromAudioBufferList(
                sample,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: 0,
                bufferList: out.audioBufferList) == noErr
        else { return nil }

        // The block buffer references `out`'s memory; pin its lifetime to the
        // sample buffer so it survives until appended (see SampleBufferFixtures).
        CMSetAttachment(
            sample,
            key: "HomeRecBackingPCMBuffer" as CFString,
            value: out,
            attachmentMode: kCMAttachmentMode_ShouldNotPropagate
        )
        return sample
    }
}

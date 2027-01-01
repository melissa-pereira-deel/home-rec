//
//  AudioRecorder.swift
//  HomeRec
//
//  Processes audio from ScreenCaptureKit and writes to WAV file
//

import Foundation
import AVFoundation
import os

/// Errors that can occur during audio recording
enum AudioRecorderError: Error, LocalizedError {
    case invalidSampleBuffer
    case formatNotSupported
    case bufferConversionFailed
    case notRecording
    case alreadyRecording

    var errorDescription: String? {
        switch self {
        case .invalidSampleBuffer:
            return "Invalid audio sample buffer"
        case .formatNotSupported:
            return "Audio format not supported"
        case .bufferConversionFailed:
            return "Failed to convert audio buffer"
        case .notRecording:
            return "Not currently recording"
        case .alreadyRecording:
            return "A recording is still open"
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .invalidSampleBuffer:
            return "Check if system audio is playing"
        case .formatNotSupported:
            return "System audio format must be PCM"
        case .bufferConversionFailed:
            return "Try restarting the recording"
        case .notRecording:
            return "Start recording first"
        case .alreadyRecording:
            return "Wait for the current recording to finish"
        }
    }
}

/// Records audio from ScreenCaptureKit to WAV file
///
/// `nonisolated` for the same reason its encoders are: everything here runs on
/// `processingQueue` or on the capture queue that feeds it. See
/// `AudioFileWriting` for why it used to claim otherwise.
///
/// `@unchecked Sendable` because the capture queue hands buffers to the
/// processing queue through a `@Sendable` closure that captures `self`. The
/// claim behind the `unchecked` is the one this class was already built on and
/// documents throughout: every mutable property is read and written **only**
/// inside `processingQueue`, which is serial. The two public sinks are the
/// exception that proves it — they are assigned before `startRecording` and
/// immediately snapshotted into queue-confined copies, so the queue never reads
/// a property another thread may be writing.
///
/// It is `unchecked` rather than checked because Swift cannot see a dispatch
/// queue as an isolation domain. If that confinement is ever broken, this
/// annotation is what will have stopped the compiler from saying so — so do not
/// add mutable state here without putting it behind the queue.
nonisolated final class AudioRecorder: AudioFileWriting, @unchecked Sendable {

    // MARK: - Properties

    private var encoder: (any AudioFileEncoder)?

    /// Set once, on the processing queue, when a write fails (BL-173). Latched
    /// rather than re-reported: buffers arrive ~47×/sec, so an unlatched failure
    /// would raise an alert for every one of them.
    private var writeFailure: WriteFailure?
    /// What the encoder has taken of this take. Only what it says it took: a
    /// buffer it refused or passed over is not in the file.
    private var acceptedFrames: Int64 = 0
    private var isClosing = false

    /// The most bytes a file with no sound in it can have: a WAV header. FLAC
    /// leaves 42 and M4A none.
    private static let emptyFileLimit = 44

    /// Snapshot of `onWriteError` taken at start and confined to the processing
    /// queue, so the queue never reads a property the main actor is writing.
    /// This is the confinement TD-009 exists about, applied to a new callback
    /// rather than repeated as a new instance of the same bug.
    private var activeWriteErrorHandler: (@MainActor (WriteFailure) -> Void)?

    /// Snapshot of `onWaveformData`, confined to the processing queue for the
    /// same reason as the handler above. `processPCMBuffer` used to read the
    /// stored property directly, ~47 times a second, while the main actor was
    /// free to assign it — the identical cross-thread read that was fixed for
    /// the write-error sink and left in place for this one.
    private var activeWaveformHandler: (@MainActor ([Float]) -> Void)?

    /// How an encoder is built for a format. Injectable so tests can drive the
    /// stop path with an encoder that fails to finalize (BL-016) — the real app
    /// always uses `AudioFormat.makeEncoder()`.
    private let encoderFactory: (AudioFormat) throws -> any AudioFileEncoder

    init(encoderFactory: @escaping (AudioFormat) throws -> any AudioFileEncoder = { try $0.makeEncoder() }) {
        self.encoderFactory = encoderFactory
    }

    private let sampleRate: Double = 48000  // Match ScreenCaptureKit config
    private let channels: Int = 2           // Stereo

    /// Callback for waveform visualization data (downsampled amplitude values)
    var onWaveformData: (@MainActor ([Float]) -> Void)?

    /// Called once when the encoder refuses a buffer (BL-173).
    var onWriteError: (@MainActor (WriteFailure) -> Void)?

    // Processing queue for writing to disk
    private let processingQueue = DispatchQueue(
        label: "com.mdebritto.homerec.audiorecorder.processing",
        qos: .userInitiated
    )

    // MARK: - Public Methods

    /// Start recording to file
    /// - Parameters:
    ///   - fileURL: destination file; its extension should match `format`.
    ///   - format: output format whose encoder is created (BL-015). `sampleRate`/
    ///     `channels` are the capture (input) format; the encoder owns its output.
    /// - Throws: the format's `makeEncoder()` error, or a file-creation error.
    func startRecording(to fileURL: URL, format: AudioFormat) throws {
        let handler = onWriteError
        let waveformHandler = onWaveformData
        try processingQueue.sync {
            guard self.encoder == nil, !isClosing else {
                throw AudioRecorderError.alreadyRecording
            }
            let encoder = try encoderFactory(format)
            try encoder.createFile(at: fileURL, sampleRate: sampleRate, channels: channels)
            self.encoder = encoder
            self.writeFailure = nil
            self.acceptedFrames = 0
            self.activeWriteErrorHandler = handler
            self.activeWaveformHandler = waveformHandler
        }

        Log.recorder.debug("AudioRecorder started: \(fileURL.path, privacy: .private)")
    }

    /// Process a captured audio buffer (already converted to the canonical
    /// 48kHz/stereo/Float32/non-interleaved format by the `AudioCapturing` source).
    /// - Parameter pcmBuffer: Audio buffer from the capture source
    func processAudioSample(_ pcmBuffer: AVAudioPCMBuffer) {
        // Hand off to the serial queue immediately. `encoder` is only ever read
        // there, so a concurrent stop cannot free it mid-read.
        //
        // The buffer crosses in an `UncheckedTransfer` because `async` takes a
        // `@Sendable` closure and `AVAudioPCMBuffer` is not Sendable. Why this
        // is a transfer and not a shared reference: the capture source builds a
        // fresh buffer for every callback — `AudioSampleConverter.makePCMBuffer`
        // from the `CMSampleBuffer`, then `AudioFormatNormalizer` — and does not
        // keep it. There is one reference, and it is being handed over.
        let transfer = UncheckedTransfer(pcmBuffer)
        processingQueue.async { [weak self] in
            guard let self, self.encoder != nil else { return }
            self.processPCMBuffer(transfer.value)
        }
    }

    /// Drains the capture queue's submitted buffers before finishing the file.
    /// The latch survives independently of delivery of the UI notification.
    ///
    /// Every way a take ends comes through here, so this is where a take with
    /// no sound is told from a recording, and where its file goes (BL-186d).
    func stopRecording() async throws {
        let ended = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<EndedTake, any Error>) in
            processingQueue.async {
                guard let encoder = self.encoder else {
                    continuation.resume(throwing: AudioRecorderError.notRecording)
                    return
                }
                self.isClosing = true
                self.encoder = nil
                self.activeWriteErrorHandler = nil
                self.activeWaveformHandler = nil
                let file = encoder.createdFile
                let result = Result { try encoder.finalize() }
                continuation.resume(returning: EndedTake(
                    file: file, acceptedFrames: self.acceptedFrames,
                    finalization: result, writeFailure: self.writeFailure
                ))
            }
        }

        defer { processingQueue.sync { isClosing = false } }
        let closeError: (any Error)?
        do {
            do {
                try ended.finalization.get()
            } catch let pending as M4AFinishPending {
                try await pending.waitForClose()
            }
            closeError = nil
        } catch {
            closeError = error
        }

        guard ended.acceptedFrames > 0 else {
            // FLAC closes an empty file and then says so with an error.
            let didClose = closeError == nil || (closeError as? FLACEncoderError) == .noAudioWritten
            await discardEmptyFile(of: ended, didClose: didClose)
            throw NoAudioCaptured(writeFailure: ended.writeFailure)
        }
        if let closeError { throw closeError }
        if let failure = ended.writeFailure { throw failure }
    }

    private struct EndedTake: Sendable {
        let file: RecordingDrag?
        let acceptedFrames: Int64
        let finalization: Result<Void, any Error>
        let writeFailure: WriteFailure?
    }

    /// Remove the file of a take that got no sound. Anything that leaves a
    /// doubt keeps it: an empty file in the save folder does no harm, and a
    /// removed recording cannot be brought back.
    ///
    /// On the processing queue, because the main actor must not wait for a disk.
    private func discardEmptyFile(of take: EndedTake, didClose: Bool) async {
        let removed = await withCheckedContinuation { continuation in
            processingQueue.async {
                guard didClose, take.writeFailure == nil, let file = take.file else {
                    continuation.resume(returning: false)
                    return
                }
                continuation.resume(returning: file.discardUnfinishedFile(ofAtMost: Self.emptyFileLimit))
            }
        }
        Log.recorder.info("The take got no audio; its file was \(removed ? "removed" : "left in place", privacy: .public)")
    }

    var createdFile: RecordingDrag? {
        processingQueue.sync { encoder?.createdFile }
    }

    /// Whether the recorder still owns an open or closing file.
    var recording: Bool {
        processingQueue.sync { encoder != nil || isClosing }
    }

    // MARK: - Private Methods

    /// Process a PCM buffer on background thread (orchestrator).
    /// - Parameter pcmBuffer: canonical AVAudioPCMBuffer from the capture source
    private func processPCMBuffer(_ pcmBuffer: AVAudioPCMBuffer) {
        // Runs ~47×/sec on the processing queue, so nothing here may log or report
        // per buffer. A write failure is the one exception, and it is latched so
        // it costs one log and one callback per take rather than per buffer
        // (BL-173). CMSampleBuffer→AVAudioPCMBuffer conversion now
        // happens at the capture source's delegate boundary (BL-099); downsampling
        // is still extracted into a `nonisolated` unit (BL-007), and the write goes
        // through the format-agnostic `AudioFileEncoder` seam (BL-011).
        guard let encoder = encoder else { return }

        // This take is already over. Keep taking buffers off the queue, but stop
        // writing and — the point of BL-173 — stop publishing evidence that the
        // recording is still healthy.
        guard writeFailure == nil else { return }

        // Write FIRST. This used to run after the waveform was already on screen,
        // with the error discarded by `try?`, so a file that had stopped growing
        // still drove a moving waveform and a running timer. The only evidence of
        // success the user got was produced by code that never touched the file.
        //
        // BL-112 made the encoders throw here; it never made this caller listen.
        do {
            acceptedFrames += Int64(try encoder.writeBuffer(pcmBuffer))
        } catch {
            // Classified here rather than downstream, because this is the only
            // place that still has the typed error. A size ceiling is not a
            // failure — the file is complete — and it must not inherit the
            // "couldn't save the audio" copy (BL-170).
            let reason: WriteFailure = (error as? WAVWriterError) == .sizeLimitReached
                ? .sizeLimitReached
                : .other(error.localizedDescription)
            writeFailure = reason
            // The one log this hot path is allowed: it happens once per take, on
            // the way out, not once per buffer.
            Log.recorder.error(
                "Write stopped mid-recording: \(error.localizedDescription, privacy: .public)"
            )
            if let handler = activeWriteErrorHandler {
                Task { @MainActor in handler(reason) }
            }
            return
        }

        // Waveform only once the audio is actually on disk, so the UI cannot
        // outlive the file it is describing.
        if let onWaveformData = activeWaveformHandler {
            let waveformSamples = WaveformDownsampler.downsample(pcmBuffer)
            // `DispatchQueue.main.async`, not `Task { @MainActor in }`: this runs
            // ~47×/sec and tasks carry no ordering guarantee relative to one
            // another, so waveform frames could arrive out of order and draw a
            // jittering trace. The main queue is FIFO. `assumeIsolated` states
            // what is already true inside it — this is the main actor.
            //
            // Captured directly: a global-actor-isolated closure is `Sendable`
            // from Swift 6.2, which the pinned toolchain provides. It needed an
            // `UncheckedTransfer` on 6.1, and if the CI pin is ever lowered this
            // is where that reappears.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { onWaveformData(waveformSamples) }
            }
        }
    }
}

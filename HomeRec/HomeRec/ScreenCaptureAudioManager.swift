//
//  ScreenCaptureAudioManager.swift
//  HomeRec
//
//  Manages system audio capture using ScreenCaptureKit
//

import Foundation
import ScreenCaptureKit
import AVFoundation
import os

/// Errors for ScreenCaptureKit audio capture
enum ScreenCaptureAudioError: Error, LocalizedError {
    case notAuthorized
    case noDisplaysAvailable
    case streamCreationFailed
    case startCaptureFailed(Error)
    /// The `.app` source's bundle ID has no matching running `SCRunningApplication` (BL-100).
    case appNotRunning(String)

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "Screen Recording permission not granted"
        case .noDisplaysAvailable:
            return "No displays available for capture"
        case .streamCreationFailed:
            return "Failed to create capture stream"
        case .startCaptureFailed(let error):
            return "Failed to start audio capture: \(error.localizedDescription)"
        case .appNotRunning(let bundleID):
            return "The selected app (\(bundleID)) is not currently running."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .notAuthorized:
            return "Grant Screen Recording permission in System Settings > Privacy & Security"
        case .noDisplaysAvailable:
            return "Ensure your Mac has at least one display connected"
        case .streamCreationFailed:
            return "Try restarting the application"
        case .startCaptureFailed:
            return "Check if another app is already capturing system audio"
        case .appNotRunning:
            return "Open the app, or choose a different capture source."
        }
    }
}

/// Manages system audio capture using ScreenCaptureKit
class ScreenCaptureAudioManager: NSObject, AudioCapturing {

    // MARK: - Properties

    private var stream: SCStream?
    private var isCapturing = false

    /// The queue ScreenCaptureKit delivers `.audio` and `.microphone` buffers
    /// on, for the manager's lifetime rather than one per session. Every
    /// recording's `CaptureReceiver` is confined to it. Internal so a test can
    /// run the sample handler on the queue it really runs on.
    ///
    /// ⚠️ `.audio` and `.microphone` deliberately SHARE it: they feed the same
    /// receiver's `AudioFormatNormalizer`, whose `AVAudioConverter` is declared
    /// Sendable but is not safe to drive from two queues, and the compiler will
    /// not warn about it. Giving the mic its own queue would be a silent data race.
    nonisolated let audioQueue = DispatchQueue(
        label: "com.mdebritto.homerec.audio.capture",
        qos: .userInitiated
    )

    /// The current recording's receiver, from `prepareSession` to `cleanup`.
    ///
    /// ⚠️ **`SCStream` holds its outputs weakly** (measured 2026-12-30 on macOS
    /// 26: one that nobody else held was released at once). With nothing holding
    /// it, the receiver would be gone before the first buffer, and the take would
    /// be empty with no error anywhere. `connect` ties it to the stream as well.
    private var receiver: CaptureReceiver?

    /// The key `connect` ties a receiver to its stream under; only its address
    /// is used. `nonisolated(unsafe)` because it is never read or written.
    nonisolated(unsafe) private static var receiverKey: UInt8 = 0

    /// Called when the stream stops unexpectedly. See `AudioCapturing`.
    var onStreamError: (@MainActor (String) -> Void)?

    // MARK: - Public Methods

    /// Set up capture for `source` (BL-100: all system audio or a specific running app).
    /// - Parameters:
    ///   - source: what to capture. `.app` resolves to the matching `SCRunningApplication`.
    ///   - audioCallback: Closure called for each audio buffer
    /// - Throws: ScreenCaptureAudioError if setup fails, or `.appNotRunning` if `source`
    ///   is `.app` and no running app matches its bundle ID.
    func setupCapture(source: AudioSource, audioCallback: @escaping (AVAudioPCMBuffer) -> Void) async throws {
        let receiver = prepareSession(audioCallback: audioCallback)

        // Get available displays (and, for .app, running applications)
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )

        guard let display = content.displays.first else {
            Log.capture.error("No displays available for audio capture")
            throw ScreenCaptureAudioError.noDisplaysAvailable
        }

        // Configure stream for audio capture
        // Note: ScreenCaptureKit requires video to be captured alongside audio
        let config = SCStreamConfiguration()

        // Audio configuration. For a mic source we want *only* the mic: mixing
        // mic and system audio into one file is a stated non-goal for v1.
        //
        // ⚠️ `sampleRate`/`channelCount` govern the `.audio` output ONLY. A
        // `.microphone` buffer arrives in the device's native format regardless
        // (SCStream.h), which is exactly why `AudioFormatNormalizer` exists.
        let isMicSource: Bool
        if case .mic = source { isMicSource = true } else { isMicSource = false }

        config.capturesAudio = !isMicSource
        config.excludesCurrentProcessAudio = true  // Don't record our own app
        config.sampleRate = 48000  // 48kHz
        config.channelCount = 2    // Stereo

        if case .mic(let deviceUID) = source {
            config.captureMicrophone = true
            // "This deviceID is the uniqueID from AVCaptureDevice" (SCStream.h),
            // which is precisely what `InputDeviceEnumerator` returns.
            config.microphoneCaptureDeviceID = deviceUID
        }

        // Minimal video configuration (required but we won't use it)
        config.width = 100
        config.height = 100
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.scalesToFit = false

        // Content filter: all display audio, or a single app's audio (BL-100).
        let filter: SCContentFilter
        switch source {
        case .systemAll:
            filter = SCContentFilter(display: display, excludingWindows: [])
        case .app(let bundleID):
            guard let app = content.applications.first(where: { $0.bundleIdentifier == bundleID }) else {
                Log.capture.error("Selected app not running for per-app capture")
                throw ScreenCaptureAudioError.appNotRunning(bundleID)
            }
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        case .mic:
            // The filter still has to describe *something* capturable — the
            // stream needs a display for its (unused) video output — but with
            // `capturesAudio = false` no system audio is recorded from it.
            filter = SCContentFilter(display: display, excludingWindows: [])
        }

        // Create stream
        stream = SCStream(filter: filter, configuration: config, delegate: self)

        // Add output handlers
        guard let stream = stream else {
            throw ScreenCaptureAudioError.streamCreationFailed
        }

        try connect(receiver, to: stream, source: source)

        Log.capture.debug("Capture stream configured (screen + audio handlers added)")
    }

    /// Begins a session: a receiver of its own for its sound, made before any
    /// stream exists.
    ///
    /// Split out of `setupCapture` so a test can begin a session without
    /// `SCShareableContent`, which needs Screen Recording permission and can
    /// raise the system prompt.
    ///
    /// An earlier receiver that `cleanup` never closed is closed first, on
    /// `audioQueue`, which its handler owns. A buffer still arriving from the
    /// previous take either runs before that and goes to the previous take, or
    /// after it and goes nowhere. It cannot reach this one: its stream only
    /// knows the old receiver (BL-186c). Nothing compares streams for that, since
    /// a comparison that was ever wrong would silence a whole recording.
    func prepareSession(audioCallback: @escaping (AVAudioPCMBuffer) -> Void) -> CaptureReceiver {
        closeReceiver()
        let receiver = CaptureReceiver(audioCallback: audioCallback)
        self.receiver = receiver
        return receiver
    }

    /// Connects this recording's receiver to its stream, for what `source` needs.
    /// Takes the stream so that a test can pass one that never captures.
    ///
    /// The stream holds its outputs only weakly (see `receiver`), so the receiver
    /// is also attached to it and lives as long as it does: a call that comes
    /// after `cleanup` finds a closed receiver, never a missing one. That makes no
    /// cycle, because a receiver refers to neither the stream nor this manager.
    func connect(_ receiver: CaptureReceiver, to stream: SCStream, source: AudioSource) throws {
        objc_setAssociatedObject(stream, &Self.receiverKey, receiver, .OBJC_ASSOCIATION_RETAIN)

        // Add screen output (required even though we only want audio)
        try stream.addStreamOutput(
            receiver,
            type: .screen,
            sampleHandlerQueue: DispatchQueue(label: "com.mdebritto.homerec.screen.capture", qos: .userInitiated)
        )

        // Add audio output. `.microphone` shares `audioQueue`; see there.
        try stream.addStreamOutput(receiver, type: .audio, sampleHandlerQueue: audioQueue)

        if case .mic = source {
            try stream.addStreamOutput(receiver, type: .microphone, sampleHandlerQueue: audioQueue)
        }
    }

    /// Start audio capture
    /// - Throws: ScreenCaptureAudioError if start fails
    func startCapture() async throws {
        guard let stream = stream else {
            throw ScreenCaptureAudioError.streamCreationFailed
        }

        do {
            try await stream.startCapture()
            isCapturing = true
            Log.capture.info("Capture started")
        } catch {
            Log.capture.error("Capture failed to start: \(error.localizedDescription, privacy: .public)")
            throw ScreenCaptureAudioError.startCaptureFailed(error)
        }
    }

    /// Stop audio capture
    func stopCapture() async throws {
        guard let stream = stream else { return }

        try await stream.stopCapture()
        isCapturing = false
    }

    /// Not `closeReceiver()`, whose `sync` would freeze the app if macOS were
    /// keeping `audioQueue` busy, and this is for when macOS does not answer. The
    /// receiver stays with this manager until `cleanup`.
    func endDelivery() async {
        guard let receiver else { return }
        await withCheckedContinuation { continuation in
            audioQueue.async {
                receiver.close()
                continuation.resume()
            }
        }
    }

    /// Clean up resources
    ///
    /// The receiver is closed on `audioQueue`, so once this returns no buffer
    /// can reach its callback. The wait is at most one buffer's conversion: the
    /// handler hands each buffer on with `processingQueue.async` and never waits
    /// on the main actor, so this `sync` cannot deadlock.
    func cleanup() async {
        try? await stopCapture()
        stream = nil
        closeReceiver()
    }

    /// Closes the current receiver, if there is one, and lets go of it. It lives
    /// on for as long as its stream does.
    private func closeReceiver() {
        guard let receiver else { return }
        audioQueue.sync { receiver.close() }
        self.receiver = nil
    }

    var capturing: Bool {
        return isCapturing
    }
}

// MARK: - SCStreamDelegate

extension ScreenCaptureAudioManager: SCStreamDelegate {

    /// ScreenCaptureKit calls this on a queue of its own, so it hops to the main
    /// actor before touching anything — `stream`, `isCapturing` and
    /// `onStreamError` are all written there.
    ///
    /// The hop is also what makes the identity check possible (BL-171c). A
    /// stream this manager has already let go of can still report: without the
    /// check, a take that ended would mark the *next* take as not capturing and
    /// report it as failed. Compared by identity on the main actor, where
    /// `stream` is assigned; the reporting stream is carried across in an
    /// `UncheckedTransfer` so it stays alive until the comparison, and a new
    /// stream cannot be allocated at its address in between.
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let message = error.localizedDescription
        Log.capture.error("Capture stream stopped with error: \(message, privacy: .public)")
        let reporting = UncheckedTransfer(stream)
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard reporting.value === self.stream else {
                Log.capture.error("Ignored a stop report from a stream that is no longer current")
                return
            }
            self.isCapturing = false
            self.onStreamError?(message)
        }
    }
}

// MARK: - CaptureReceiver

/// Receives the sound of exactly one recording (BL-186c).
///
/// `ScreenCaptureAudioManager` makes one per recording and closes it at the end.
/// The manager outlives a recording, and while it was the receiver itself, a late
/// buffer from one recording would have gone into the next. Now it can only reach
/// the closed receiver of the recording it belongs to.
///
/// ⚠️ **Confined to the manager's `audioQueue`.** The sample handler reads and
/// writes everything here on it; the main actor only makes a receiver, before
/// anything else can see it, and closes it inside `audioQueue.sync`. `@unchecked
/// Sendable` because the compiler cannot express queue confinement, not because
/// the access is unordered. Dropping the callback directly from the main actor
/// races the handler — the Thread Sanitizer tests in
/// `ScreenCaptureAudioManagerTests` report exactly that.
///
/// `nonisolated` because the app target defaults to `MainActor`, and
/// ScreenCaptureKit calls this on queues of its own.
nonisolated final class CaptureReceiver: NSObject, SCStreamOutput, @unchecked Sendable {

    /// Where each normalised buffer goes; nil once closed.
    private var audioCallback: ((AVAudioPCMBuffer) -> Void)?

    /// Forces every captured buffer to the canonical 48 kHz stereo format the
    /// encoders are told to expect (BL-112). One per recording: a converter
    /// carrying the previous take's resampler state would start the next one
    /// mid-phase.
    ///
    /// ⚠️ It holds a stateful `AVAudioConverter`, which is declared Sendable but
    /// is not safe to drive from two queues. `.audio` and `.microphone` may share
    /// it only because they share `audioQueue`.
    private let audioNormalizer = AudioFormatNormalizer()

    /// One-shot latches so a rejected buffer is reported once per recording
    /// rather than per buffer — this is the capture hot path (BL-150). Readable
    /// so a test can check that each recording has its own.
    private(set) var hasLoggedConversionFailure = false
    private(set) var hasLoggedNormalizeFailure = false

    init(audioCallback: @escaping (AVAudioPCMBuffer) -> Void) {
        self.audioCallback = audioCallback
    }

    /// Drops the callback, so nothing that arrives later goes anywhere. Call it
    /// on `audioQueue` only.
    func close() {
        audioCallback = nil
    }

    /// Called on `audioQueue` (and the screen queue, for `.screen`), never on
    /// the main actor, whatever the SDK's unannotated protocol lets the
    /// compiler assume.
    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        processSample(sampleBuffer, of: type)
    }

    /// The handler's work. It has no use for the `SCStream`: this receiver only
    /// ever belongs to one.
    private func processSample(_ sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Ignore video samples (we only need audio). No logging here: this
        // fires per audio buffer on the capture queue — the hot path.
        //
        // `.microphone` is a distinct output type from `.audio` (BL-130), and
        // only one of them is ever configured at a time — a mic source sets
        // `capturesAudio = false`, so no `.audio` buffers arrive to interleave
        // with it. Both are normalised by the same converter on the same queue.
        guard type == .audio || type == .microphone else { return }

        // Convert at the delegate boundary so every AudioCapturing implementation
        // hands AudioRecorder the same canonical AVAudioPCMBuffer type (BL-099),
        // then normalise so it is the same *format* too (BL-112). For system
        // audio the normaliser is a pass-through — the SCK config already pins
        // 48 kHz stereo — so the existing path stays byte-identical.
        // ⚠️ Never drop a buffer here in silence (BL-150). These two guards used
        // to be one `else { return }`, so when a Scarlett 2i2's integer-format
        // microphone buffers were rejected, every one vanished without a trace
        // and the only symptom was "No audio was captured for this recording"
        // at the end. The format is logged once per recording — this is the hot
        // path, so it must not log per buffer.
        guard let pcmBuffer = AudioSampleConverter.makePCMBuffer(from: sampleBuffer) else {
            if !hasLoggedConversionFailure {
                hasLoggedConversionFailure = true
                let desc = CMSampleBufferGetFormatDescription(sampleBuffer)
                    .flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
                    .map { "\($0.mChannelsPerFrame)ch \($0.mSampleRate)Hz \($0.mBitsPerChannel)-bit flags=\($0.mFormatFlags)" }
                    ?? "unknown format"
                Log.capture.error("Dropping buffers: unsupported capture format — \(desc, privacy: .public)")
            }
            return
        }
        guard let normalized = audioNormalizer.normalize(pcmBuffer) else {
            if !hasLoggedNormalizeFailure {
                hasLoggedNormalizeFailure = true
                let f = pcmBuffer.format
                Log.capture.error("Dropping buffers: normalizer rejected \(f.channelCount, privacy: .public)ch \(f.sampleRate, privacy: .public)Hz")
            }
            return
        }
        audioCallback?(normalized)
    }
}

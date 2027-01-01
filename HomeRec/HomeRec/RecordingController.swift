//
//  RecordingController.swift
//  HomeRec
//
//  Orchestrates the recording workflow
//

import Foundation
import os

/// Errors originating from the recording controller before/around capture.
enum RecordingControllerError: Error {
    case insufficientDiskSpace
    case sessionInProgress
    /// The caller stopped waiting before the start was through (BL-199).
    case startedTooLate
}

/// Controller that coordinates audio recording workflow
class RecordingController: RecordingControlling {

    // MARK: - Properties

    private let captureManager: AudioCapturing
    private let audioRecorder: AudioFileWriting
    private let saveLocation: SaveLocationProviding
    private let audioSource: AudioSourceProviding

    private var session: RecordingSession?

    /// Asks macOS to keep the display on, and returns what ends that.
    private let beginDisplayOn: @MainActor () -> (@MainActor () -> Void)
    /// Non-nil only while a take is being captured.
    private var endDisplayOn: (@MainActor () -> Void)?

    /// Callback for waveform visualization data
    var onWaveformData: (@MainActor ([Float]) -> Void)?

    /// Forwarded from the capture manager when the stream fails mid-recording.
    var onStreamError: (@MainActor (String) -> Void)?

    /// Forwarded from the recorder when a buffer cannot be written (BL-173).
    var onWriteError: (@MainActor (WriteFailure) -> Void)?

    // MARK: - Initialization

    init(
        captureManager: AudioCapturing? = nil,
        audioRecorder: AudioFileWriting? = nil,
        saveLocation: SaveLocationProviding? = nil,
        audioSource: AudioSourceProviding? = nil,
        keepDisplayOn: @escaping @MainActor () -> (@MainActor () -> Void) = { RecordingController.keepDisplayOn() }
    ) {
        self.captureManager = captureManager ?? ScreenCaptureAudioManager()
        self.audioRecorder = audioRecorder ?? AudioRecorder()
        self.saveLocation = saveLocation ?? SaveLocationManager()
        self.audioSource = audioSource ?? AudioSourceManager()
        self.beginDisplayOn = keepDisplayOn
    }

    // MARK: - The display

    /// macOS shows this to whoever asks what keeps the display on
    /// (`pmset -g assertions`).
    nonisolated static let recordingReason = "Recording audio"

    /// Keeps the display from going to sleep by itself, and App Nap from slowing
    /// the app down, until the returned closure is called.
    ///
    /// The display, because every capture needs one, also of sound alone: when
    /// it sleeps, macOS ends the stream with "no displays or windows to capture"
    /// and the take is cut there (BL-196). This doesn't help when somebody turns
    /// the display off or closes the lid.
    static func keepDisplayOn(reason: String = recordingReason) -> (@MainActor () -> Void) {
        let token = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled],
            reason: reason
        )
        return { ProcessInfo.processInfo.endActivity(token) }
    }

    /// Called first on every way out of a running take, before anything that
    /// waits: a stop that hangs must not keep the display on for good.
    private func letDisplaySleep() {
        endDisplayOn?()
        endDisplayOn = nil
    }

    // MARK: - Public Methods

    /// Start recording system audio in the given output `format` (BL-015).
    /// - Returns: URL where the recording is being saved
    /// - Throws: Error if recording cannot start
    @MainActor
    func startRecording(format: AudioFormat, mayGoOn: @MainActor () -> Bool) async throws -> URL {
        // Pre-flight: fail before touching disk if the selected source isn't
        // capturable right now (BL-100 — e.g. the chosen app isn't running).
        failedStartSoundPlace = nil
        let source = audioSource.selectedSource
        try await audioSource.validate(source)
        guard mayGoOn() else { throw RecordingControllerError.startedTooLate }

        // Validation suspends. A take that acquired ownership meanwhile must
        // keep it until teardown completes, even if the UI has entered error.
        guard session == nil else { throw RecordingControllerError.sessionInProgress }

        // Generate file path (extension follows the chosen format).
        let fileURL = generateFilePath(format: format)

        // Refuse to start a doomed recording on a near-full disk.
        if let available = DiskSpace.availableBytes(at: fileURL),
           !DiskSpace.hasEnoughSpace(availableBytes: available) {
            throw RecordingControllerError.insufficientDiskSpace
        }

        let session = RecordingSession(fileURL: fileURL, folder: saveFolder(of: fileURL))
        self.session = session
        installSinks(for: session)

        // Everything from here acquires something, so it is one transaction
        // (BL-171a). Before this, a throw from either capture call left an open
        // encoder, a file on disk the controller had no reference to, a retained
        // SCStream, and a stale waveform sink — and `deinit` could not rescue any
        // of it, because it was gated on capture having started.
        do {
            // Pin the encoder's identity even if setup fails partway through.
            // A failed open must never claim whatever is now at the requested path.
            do {
                defer { self.session?.file = audioRecorder.createdFile }
                try audioRecorder.startRecording(to: fileURL, format: format)
            }

            // Set up capture with audio callback
            let recorder = audioRecorder  // Keep strong reference
            try await captureManager.setupCapture(source: source) { pcmBuffer in
                recorder.processAudioSample(pcmBuffer)
            }
            guard mayGoOn() else { throw RecordingControllerError.startedTooLate }

            // Start capturing system audio
            try await captureManager.startCapture()
            // Nothing may suspend from here to the return: see the protocol.
            guard mayGoOn() else { throw RecordingControllerError.startedTooLate }
            self.session?.hasBegun = true
        } catch {
            await rollbackFailedStart()
            throw error
        }

        // Only now, so a start that hangs doesn't hold it either.
        endDisplayOn = beginDisplayOn()
        Log.recorder.info("Recording started")
        return fileURL
    }

    func giveUpStart() async {
        guard let given = session, !given.hasBegun else { return }
        await captureManager.endDelivery()
        // The start can have ended meanwhile, and the next one begun.
        guard session?.id == given.id else { return }
        _ = await closeFailedStart()
    }

    /// Finish the file of this start: removed if it is empty, playable if not.
    /// Once only, whoever asks first; the other waits for the same close. Not
    /// before `endDelivery()`, or sound that had already arrived is lost.
    private func closeFailedStart() async -> Bool {
        if let closing = session?.failedStartClose { return await closing.value }
        // The file as the encoder made it: later there may be another at its path.
        let file = session?.file
        let audioRecorder = audioRecorder
        let closing = Task { @MainActor in
            var maySoundBeIn = true
            do {
                try await audioRecorder.stopRecording()
            } catch let empty as NoAudioCaptured {
                // A write that failed may still have stored a part.
                maySoundBeIn = empty.writeFailure != nil
            } catch {
                // It could not be closed, which says nothing about what it holds.
            }
            guard let file else { return false }
            return await !Self.removeIfEmpty(file) && maySoundBeIn
        }
        session?.failedStartClose = closing
        return await closing.value
    }

    /// Away from the main actor, which must not wait for a disk.
    private nonisolated static func removeIfEmpty(_ file: RecordingDrag) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: file.discardUnfinishedFile(ofAtMost: RecordingDrag.emptyFileLimit))
            }
        }
    }

    /// Route everything the layers below report through a check that it comes
    /// from the take that is still current (BL-171c).
    ///
    /// Installed per take rather than once at init, because the sink *is* the
    /// identity. `AudioRecorder` snapshots its handlers when a take starts and
    /// hops to the main actor to deliver, so a report from a take that has since
    /// been released arrives through that take's closure, carrying that take's
    /// id — and is dropped here. A single shared sink could not tell it from
    /// the live take's, and it stopped the live take.
    ///
    /// `ScreenCaptureAudioManager` reads `onStreamError` when it fires, not when
    /// the stream is set up, so for the stream path this check only covers
    /// reports that arrive with no take open; its delegate does the rest by
    /// ignoring a stream it no longer holds.
    private func installSinks(for session: RecordingSession) {
        let id = session.id
        captureManager.onStreamError = { [weak self] message in
            guard let self, self.session?.id == id else {
                Log.recorder.error("Dropped a stream failure from a take that is no longer current")
                return
            }
            self.onStreamError?(message)
        }
        audioRecorder.onWriteError = { [weak self] reason in
            guard let self, self.session?.id == id else {
                Log.recorder.error("Dropped a write failure from a take that is no longer current")
                return
            }
            self.onWriteError?(reason)
        }
        // Left nil when nobody is listening: the recorder skips downsampling
        // altogether for a nil sink, and a wrapper would make it do the work.
        if let onWaveformData {
            audioRecorder.onWaveformData = { [weak self] samples in
                guard let self, self.session?.id == id else { return }
                onWaveformData(samples)
            }
        } else {
            audioRecorder.onWaveformData = nil
        }
    }

    /// Stop recording
    /// - Throws: Error if stop fails
    func stopRecording() async throws {
        letDisplaySleep()

        // Stop capturing audio.
        //
        // Latched rather than rethrown for the same reason as the finalize below,
        // which it used to sit one line above without sharing (BL-171a): a throw
        // here skipped finalize, cleanup, the waveform clear and the URL clear —
        // leaving the file open and the stream leaked, the exact outcome the
        // comment below says the design prevents.
        let captureError: Error?
        do {
            try await captureManager.stopCapture()
            captureError = nil
        } catch {
            captureError = error
        }

        // Remove the capture output and flush its callback before scheduling
        // the encoder close, so every delivered buffer goes ahead of Stop.
        await captureManager.cleanup()
        defer {
            audioRecorder.onWaveformData = nil
            session = nil
        }

        if let captureError {
            Log.recorder.error(
                "Stop capture failed: \(captureError.localizedDescription, privacy: .public)"
            )
        }
        do {
            try await audioRecorder.stopRecording()
        } catch {
            Log.recorder.error(
                "Finalizing the take reported: \(error.localizedDescription, privacy: .public)"
            )
            throw error
        }
        if let captureError { throw captureError }
        Log.recorder.info("Recording stopped")
    }

    /// Release everything a failed start acquired, then let the caller rethrow.
    ///
    /// Deliberately best-effort: nothing here is rethrown. A rollback that
    /// threw would replace the diagnosis with its own, the mistake BL-016 fixed
    /// on the stop path.
    ///
    /// **A file with sound in it stays** (BL-199). Nothing promises that none
    /// has arrived: the callback is installed during `setupCapture`, and macOS
    /// may use it before `startCapture()` reports back, above all in a start
    /// that was given up on. An empty file goes, as one does after Stop.
    ///
    /// Leaving an empty file is not the safer option it looks like. An abandoned WAV
    /// is exactly 44 bytes, and `isUnfinalized` tests `total > headerByteCount`
    /// — `44 > 44` is false, so it reports **true** and puts a "Too short to
    /// recover" row in Recover Recordings for a crash that never happened.
    /// Finalizing instead of deleting does not help: it rewrites the same 44
    /// bytes. FLAC and M4A orphans are skipped by the scanner but still litter
    /// the save folder with unopenable files.
    private func rollbackFailedStart() async {
        // First, and not left to `cleanup`: that waits for the capture to stop,
        // which macOS may never report, with sound still arriving.
        await captureManager.endDelivery()
        await captureManager.cleanup()
        let hasSound = await closeFailedStart()
        audioRecorder.onWaveformData = nil
        // Not there any more, or not ours: then there is nothing to tell.
        if hasSound, let session, session.file?.isAtOriginalPath == true { failedStartSoundPlace = session.folder }
        session = nil
        Log.recorder.error("Recording start failed; rolled back")
    }

    /// Finalize after an unexpected capture failure. The stream has already
    /// stopped, so capture teardown is best-effort; finalizing the recorder
    /// preserves the audio captured before the failure as a playable file.
    func finalizeAfterFailure() async throws {
        letDisplaySleep()
        try? await captureManager.stopCapture()
        await captureManager.cleanup()
        defer {
            audioRecorder.onWaveformData = nil
            session = nil
        }

        do {
            try await audioRecorder.stopRecording()
        } catch is WriteFailure {
            // The close succeeded and the write failure was already reported.
            // `NoAudioCaptured` does go on: the caller must not remember that take.
        }
    }

    /// Check if currently recording
    var isRecording: Bool {
        return captureManager.capturing
    }

    /// The session's file, from before creation through finalization and cleanup.
    var recordingURL: URL? {
        return session?.fileURL
    }

    var recordingFile: RecordingDrag? { session?.file }

    private(set) var failedStartSoundPlace: SaveFolder?

    // MARK: - File path

    /// Asked of the path itself: the chosen folder can come back at any moment.
    private func saveFolder(of file: URL) -> SaveFolder {
        guard let chosen = saveLocation.configuredDirectory else { return .chosen }
        return file.deletingLastPathComponent().path == chosen.path ? .chosen : .fallback
    }

    /// Generate a unique file path in the resolved save directory, with the
    /// extension for `format` (BL-015). `internal` for unit testing. The directory
    /// comes from `SaveLocationProviding`, which always resolves to a writable
    /// folder (falling back to the Desktop).
    func generateFilePath(format: AudioFormat) -> URL {
        let directory = saveLocation.resolvedDirectory

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let timestamp = formatter.string(from: Date())
        let base = "recording_\(timestamp)"
        let ext = format.fileExtension

        // Avoid clobbering an existing file (timestamps are second-granular).
        var candidate = directory.appendingPathComponent("\(base).\(ext)")
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base) (\(suffix)).\(ext)")
            suffix += 1
        }
        return candidate
    }

    // MARK: - Cleanup

    /// `isolated deinit` (SE-0371; needs Swift 6.2+, see `Clock.swift`):
    /// `audioRecorder` is a non-Sendable `AudioFileWriting`, and reading it from
    /// a nonisolated `deinit` is an error in the Swift 6 language mode.
    /// Isolating also means the `Task` below starts from the main actor instead
    /// of hopping onto it with a non-Sendable value in hand.
    isolated deinit {
        endDisplayOn?()
        // Capture managers directly to avoid referencing self inside the Task closure
        let captureManager = captureManager
        let audioRecorder = audioRecorder
        Task { @MainActor in
            // No `capturing` gate (BL-171a). It was only ever true after
            // `startCapture()` succeeded, so on a failed start this returned
            // immediately and the encoder was never released. Every call below
            // already no-ops safely when nothing was acquired: `stopCapture`
            // early-returns on a nil stream, `stopRecording` throws
            // `.notRecording` into a `try?`, and `cleanup` is safe after no,
            // partial or full setup.
            try? await captureManager.stopCapture()
            await captureManager.cleanup()
            try? await audioRecorder.stopRecording()
        }
    }
}

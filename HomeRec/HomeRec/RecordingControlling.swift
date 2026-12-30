//
//  RecordingControlling.swift
//  HomeRec
//
//  Abstraction over the recording workflow orchestrator so the view model
//  can be driven by a mock controller in tests.
//

import Foundation

/// Orchestrates the start/stop recording workflow. Implemented by `RecordingController`.
@MainActor
protocol RecordingControlling: AnyObject {
    var onWaveformData: (@MainActor ([Float]) -> Void)? { get set }
    /// Called when the underlying capture stream fails unexpectedly mid-recording.
    var onStreamError: (@MainActor (String) -> Void)? { get set }
    /// Called when a buffer cannot be written mid-recording (BL-173).
    var onWriteError: (@MainActor (WriteFailure) -> Void)? { get set }
    var isRecording: Bool { get }
    /// Owned output, including start, stop and failure cleanup; nil after release.
    var recordingURL: URL? { get }
    /// File identity sampled when the encoder created this take.
    var recordingFile: RecordingDrag? { get }
    /// Whether the last start, which failed, left sound in the save folder.
    var failedStartKeptSound: Bool { get }
    /// Start recording in the given output `format` (BL-015), returning the file URL.
    /// The format is captured here, at start, and fixed for the recording.
    ///
    /// Nothing it waits for has a limit, so it asks `mayGoOn` after every wait,
    /// and once more when sound is coming in. After a no it undoes the start,
    /// as it does for one that failed, and throws. The URL is returned in the
    /// same turn as the last yes, so the caller can count on that answer.
    func startRecording(format: AudioFormat, mayGoOn: @MainActor () -> Bool) async throws -> URL
    func stopRecording() async throws
    /// Finalize after an unexpected capture failure: best-effort capture teardown
    /// plus finalizing the partial recording so captured audio is preserved.
    func finalizeAfterFailure() async throws
}

extension RecordingControlling {
    /// A start with nobody to give up on it.
    func startRecording(format: AudioFormat) async throws -> URL {
        try await startRecording(format: format, mayGoOn: { true })
    }
}

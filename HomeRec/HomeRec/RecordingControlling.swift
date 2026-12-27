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
    /// Start recording in the given output `format` (BL-015), returning the file URL.
    /// The format is captured here, at start, and fixed for the recording.
    func startRecording(format: AudioFormat) async throws -> URL
    func stopRecording() async throws
    /// Finalize after an unexpected capture failure: best-effort capture teardown
    /// plus finalizing the partial recording so captured audio is preserved.
    func finalizeAfterFailure() async throws
}

//
//  AudioCapturing.swift
//  HomeRec
//
//  Abstraction over the system-audio capture source so the recording
//  workflow can be exercised with a mock instead of real hardware.
//

import Foundation
import AVFoundation

/// A source of captured system audio. Implemented by `ScreenCaptureAudioManager`.
///
/// Every implementation must deliver `AVAudioPCMBuffer` at 48kHz, stereo, Float32,
/// non-interleaved — the contract `AudioRecorder` and its encoders depend on.
@MainActor
protocol AudioCapturing: AnyObject, Sendable {
    var capturing: Bool { get }
    /// Called when the capture stream stops unexpectedly (e.g. permission revoked,
    /// display sleep, another capturer). The argument is a plain-language detail.
    var onStreamError: (@MainActor (String) -> Void)? { get set }
    /// Set up capture for `source` (BL-100). Implementations resolve `.app` to
    /// their own framework's filter; the source is otherwise opaque to callers.
    func setupCapture(source: AudioSource, audioCallback: @escaping (AVAudioPCMBuffer) -> Void) async throws
    func startCapture() async throws
    func stopCapture() async throws
    /// Lets no more sound through, without waiting for the capture to stop:
    /// that has no limit. Takes effect with the call. Once it returns, all that
    /// arrived before has reached the callback.
    func endDelivery() async
    func cleanup() async
}

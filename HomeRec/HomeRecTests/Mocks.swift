//
//  Mocks.swift
//  HomeRecTests
//
//  Test doubles for the recording protocols, enabling hardware-free tests
//  of the workflow (BL-003 seams used by BL-020 / BL-005).
//

import Foundation
import AVFoundation
@testable import HomeRec

@MainActor
final class MockAudioCapturing: AudioCapturing {
    var capturing = false
    var onStreamError: (@MainActor (String) -> Void)?
    private(set) var setupCount = 0
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cleanupCount = 0
    /// Buffers are taken and dropped from here on, as a closed receiver does.
    private(set) var hasEndedDelivery = false
    /// Suspends `endDelivery()` after it has taken effect.
    var onEndDelivery: (() async -> Void)?
    /// The source passed to the most recent `setupCapture`, for assertions (BL-100).
    private(set) var lastSource: AudioSource?
    private var audioCallback: ((AVAudioPCMBuffer) -> Void)?

    /// Injected failures, one per stage, so a failed start can be driven at the
    /// exact point it breaks (BL-171a). Independent knobs on purpose: the
    /// resources held differ at each stage.
    var setupError: Error?
    var startCaptureError: Error?
    var stopCaptureError: Error?
    /// Suspension hooks for inspecting session ownership across capture awaits.
    var onSetup: (() async -> Void)?
    var onStartCapture: (() async -> Void)?
    var onStopCapture: (() async -> Void)?
    var onCleanup: (() async -> Void)?

    func setupCapture(source: AudioSource, audioCallback: @escaping (AVAudioPCMBuffer) -> Void) async throws {
        setupCount += 1
        lastSource = source
        self.audioCallback = audioCallback
        hasEndedDelivery = false
        await onSetup?()
        if let setupError { throw setupError }
    }

    func startCapture() async throws {
        startCount += 1
        await onStartCapture?()
        if let startCaptureError { throw startCaptureError }
        capturing = true
    }

    func stopCapture() async throws {
        stopCount += 1
        await onStopCapture?()
        // Thrown before clearing `capturing`, mirroring the real manager, where
        // `isCapturing = false` sits after the `try`.
        if let stopCaptureError { throw stopCaptureError }
        capturing = false
    }

    func endDelivery() async {
        hasEndedDelivery = true
        await onEndDelivery?()
    }

    func cleanup() async {
        cleanupCount += 1
        await onCleanup?()
        // The real one stops a stream that is still running, then closes the receiver.
        capturing = false
        hasEndedDelivery = true
    }

    /// Deliver a buffer the way a live stream would, through whatever callback
    /// `setupCapture` was handed. Returns false if nothing is wired up yet, so a
    /// test cannot quietly assert on a stream it never started.
    @discardableResult
    func simulateAudioBuffer(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let audioCallback else { return false }
        if !hasEndedDelivery { audioCallback(buffer) }
        return true
    }

    /// Simulate the capture stream dying unexpectedly.
    func simulateStreamError(_ message: String) {
        capturing = false
        onStreamError?(message)
    }
}

/// Isolated exactly as `AudioRecorder` is, because that is what it stands in
/// for: `AudioFileWriting` is `nonisolated`, so a `@MainActor` mock could not
/// witness its requirements. The `@unchecked Sendable` carries the same claim
/// as the real one, and here it is trivially true — every test drives this from
/// the main actor, serially, and never hands it to a queue.
nonisolated final class MockAudioFileWriting: AudioFileWriting, @unchecked Sendable {
    var onWaveformData: (@MainActor ([Float]) -> Void)?
    var onWriteError: (@MainActor (WriteFailure) -> Void)?
    private(set) var recording = false
    private(set) var startCount = 0
    private(set) var stopCount = 0
    /// Format passed to the most recent `startRecording(to:format:)`, for assertions.
    private(set) var lastStartFormat: AudioFormat?
    /// Fired each time `stopRecording()` (the finalize point) is called.
    var onStop: (() -> Void)?
    /// If set, `stopRecording()` throws this — models a finalize failure so the
    /// controller's teardown-before-rethrow ordering can be asserted (BL-016).
    var stopError: Error?
    /// If set, `startRecording(to:format:)` throws this — models the encoder
    /// failing to open its file (BL-171a).
    var startError: Error?
    private(set) var createdFile: RecordingDrag?
    /// Runs at the file-creation boundary, before a possible encoder failure.
    var onStart: ((URL) throws -> Void)?

    func startRecording(to fileURL: URL, format: AudioFormat) throws {
        startCount += 1
        lastStartFormat = format
        createdFile = nil
        try onStart?(fileURL)
        createdFile = RecordingDrag(url: fileURL)
        if let startError { throw startError }
        recording = true
    }

    /// Counts buffers that actually reached the encoder, so a test can assert
    /// none did on a failed start (BL-171a).
    private(set) var processedBufferCount = 0

    func processAudioSample(_ pcmBuffer: AVAudioPCMBuffer) {
        processedBufferCount += 1
    }

    /// Simulate the encoder refusing a buffer mid-take (BL-173).
    ///
    /// `@MainActor` because `onWriteError` is, and because this is a test helper
    /// rather than a protocol requirement — so it can be isolated without the
    /// mock failing to witness `AudioFileWriting`. Kept synchronous: the tests
    /// assert on the very next line, and a hop would make them race.
    @MainActor
    func emitWriteError(_ reason: WriteFailure = .other("write failed")) {
        onWriteError?(reason)
    }

    func stopRecording() async throws {
        stopCount += 1
        recording = false
        onStop?()
        if let stopError { throw stopError }
    }
}

@MainActor
final class MockPermissionProviding: PermissionProviding {
    var status: PermissionStatus
    private(set) var openSettingsCount = 0
    /// Probes received, so tests can assert a poll loop actually stopped —
    /// a leaked loop is invisible from published state alone.
    private(set) var checkCount = 0
    /// Kinds the caller asked about, in order.
    private(set) var requestedKinds: [PermissionKind] = []
    /// Suspends `checkPermission` until `resumePendingChecks()` is called, so a
    /// test can hold one probe mid-flight and start a second — the shape of the
    /// overlapping-probe race.
    var holdsChecks = false
    private var pending: [CheckedContinuation<Void, Never>] = []

    /// Silent launch-time reads, counted separately from authoritative probes —
    /// the whole point of BL-085 is *which* of the two a call site uses.
    private(set) var preflightCount = 0
    /// What `preflight` reports, independent of `status`. Defaults to tracking
    /// `status`; pin it to model the real API's latching, where the system value
    /// moves on while preflight keeps answering with what it saw at launch.
    var preflightStatus: PermissionStatus?

    init(_ status: PermissionStatus = .granted) {
        self.status = status
    }

    func preflight(_ kind: PermissionKind = .screenCapture) -> PermissionStatus {
        preflightCount += 1
        if kind == .microphone, let micStatus { return micStatus }
        return preflightStatus ?? status
    }

    /// Answer with the status as it was when the probe was *issued* rather than
    /// when it is released.
    ///
    /// The real API's answer describes the moment the system call ran, so a probe
    /// taken before a grant reports `.denied` however late its result is applied.
    /// A held probe otherwise answers with a value that did not exist when it was
    /// taken, which cannot reproduce a stale-write race at all.
    var answersWithStatusAtIssue = false

    func checkPermission(_ kind: PermissionKind = .screenCapture) async -> PermissionStatus {
        checkCount += 1
        requestedKinds.append(kind)
        let atIssue = status
        if holdsChecks {
            await withCheckedContinuation { pending.append($0) }
        }
        return answersWithStatusAtIssue ? atIssue : status
    }

    /// Answer for `.microphone` only, when the two kinds must differ — the mic
    /// branch is only reachable once Screen Recording is already `.granted`, so
    /// a single `status` cannot express "screen yes, mic no" at all.
    var micStatus: PermissionStatus?

    private func status(for kind: PermissionKind) -> PermissionStatus {
        kind == .microphone ? (micStatus ?? status) : status
    }

    /// Kinds passed to `requestPermission`, in order. Deliberately separate from
    /// `requestedKinds`, which records `checkPermission` — merging them would
    /// make the existing probe assertions answer a different question.
    private(set) var requestedPermissionKinds: [PermissionKind] = []

    /// Suspends `requestPermission`, as an open system prompt does.
    var onRequest: (() async -> Void)?

    func requestPermission(_ kind: PermissionKind = .screenCapture) async -> Bool {
        requestedPermissionKinds.append(kind)
        await onRequest?()
        return status(for: kind) == .granted
    }
    func openSystemPreferences(for kind: PermissionKind = .screenCapture) { openSettingsCount += 1 }

    /// Release every held probe.
    func resumePendingChecks() {
        let held = pending
        pending = []
        held.forEach { $0.resume() }
    }
}

/// Only `ManualPollClock` tells the two apart.
extension PollClock {
    func sleepWhileAwake(for interval: TimeInterval) async throws { try await sleep(for: interval) }
}

/// Poll clock that never returns from a wait, so a deadline built on it never
/// fires — lets a test hold the "probe still in flight" state open.
@MainActor
final class NeverPollClock: PollClock {
    func sleep(for interval: TimeInterval) async throws {
        // Long enough to never fire within a test, but still cancellable — an
        // uncancellable wait would leak a task past the end of the run.
        try await Task.sleep(nanoseconds: .max / 2)
    }
}

/// Poll clock whose waits return immediately, so a poll loop runs at full speed
/// under test and the suite never sleeps.
@MainActor
final class ImmediatePollClock: PollClock {
    private(set) var sleepCount = 0
    func sleep(for interval: TimeInterval) async throws {
        sleepCount += 1
        try Task.checkCancellation()
        await Task.yield()
    }
}

@MainActor
final class MockAudioSourceProviding: AudioSourceProviding {
    var selectedSource: AudioSource
    var availableAppsResult: [RunningAppInfo] = []
    /// If set, `validate(_:)` throws this instead of succeeding.
    var validateError: Error?
    /// Suspends `validate(_:)` before it returns or throws.
    var onValidate: (() async -> Void)?
    private(set) var setCount = 0
    private(set) var validateCount = 0

    init(selectedSource: AudioSource = .systemAll) {
        self.selectedSource = selectedSource
    }

    func setSelectedSource(_ source: AudioSource) {
        setCount += 1
        selectedSource = source
    }

    func validate(_ source: AudioSource) async throws {
        validateCount += 1
        await onValidate?()
        if let validateError { throw validateError }
    }

    private(set) var availableAppsCallCount = 0

    func availableApps() async throws -> [RunningAppInfo] {
        availableAppsCallCount += 1
        return availableAppsResult
    }

    var availableInputDevicesResult: [InputDeviceInfo] = []

    func availableInputDevices() -> [InputDeviceInfo] {
        availableInputDevicesResult
    }

    var knownAppNamesResult: [String: String] = [:]

    func knownAppName(forBundleID bundleID: String) -> String? {
        knownAppNamesResult[bundleID]
    }

    var knownInputDeviceNamesResult: [String: String] = [:]

    func knownInputDeviceName(forUID uid: String) -> String? {
        knownInputDeviceNamesResult[uid]
    }
}

@MainActor
final class MockSaveLocationProviding: SaveLocationProviding {
    var configuredDirectory: URL?
    var resolvedDirectory: URL
    var isConfiguredLocationUnavailable = false
    private(set) var setCount = 0
    private(set) var resetCount = 0

    init(directory: URL) {
        self.resolvedDirectory = directory
        self.configuredDirectory = directory
    }

    func setSaveDirectory(_ url: URL) {
        setCount += 1
        configuredDirectory = url
        resolvedDirectory = url
    }

    func reset() {
        resetCount += 1
        configuredDirectory = nil
        resolvedDirectory = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        isConfiguredLocationUnavailable = false
    }
}

/// Install location as a test input (BL-082). Defaults to `.applications` so the
/// existing suites — which care about recording, not about where the bundle
/// lives — are unaffected by the location tier.
@MainActor
final class MockInstallLocationProviding: InstallLocationProviding {
    var location: InstallLocation
    var bundleURL: URL

    init(
        _ location: InstallLocation = .applications,
        bundleURL: URL = URL(fileURLWithPath: "/Applications/Home Rec.app")
    ) {
        self.location = location
        self.bundleURL = bundleURL
    }
}

@MainActor
final class ManualClock: DurationClock {
    var now: Date = Date(timeIntervalSinceReferenceDate: 0)
    private var tick: (@MainActor () -> Void)?

    var isTicking: Bool { tick != nil }

    func startTicking(every interval: TimeInterval, onTick: @escaping @MainActor () -> Void) {
        tick = onTick
    }

    func stopTicking() {
        tick = nil
    }

    /// Advance the clock and fire the tick once, simulating a timer firing.
    func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        tick?()
    }
}

@MainActor
final class MockRecordingControlling: RecordingControlling {
    var onWaveformData: (@MainActor ([Float]) -> Void)?
    var onStreamError: (@MainActor (String) -> Void)?
    var onWriteError: (@MainActor (WriteFailure) -> Void)?
    private(set) var isRecording = false
    private(set) var recordingURL: URL?
    var recordingFile: RecordingDrag? { recordingURL.flatMap(RecordingDrag.init(url:)) }

    var failedStartSoundPlace: SaveFolder?

    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var finalizeCount = 0

    /// If set, `startRecording(format:)` throws this instead of succeeding.
    var startError: Error?
    /// If set, `stopRecording()` throws this instead of succeeding.
    var stopError: Error?
    var fileURL = URL(fileURLWithPath: "/tmp/mock-recording.wav")
    /// Format passed to the most recent `startRecording(format:)`, for assertions.
    private(set) var lastStartFormat: AudioFormat?
    /// Fired when `finalizeAfterFailure()` runs.
    var onFinalize: (() -> Void)?
    var finalizeError: (any Error)?
    /// Suspends `finalizeAfterFailure()` before it releases anything, so a test
    /// can hold a failed take's teardown open and look at what is allowed
    /// meanwhile (BL-171c).
    var onFinalizeHold: (() async -> Void)?
    /// Runs inside `startRecording(format:)` before it returns or throws — the
    /// window in which a real stream can fail while the view model is still
    /// `.starting` (BL-171c).
    var onStart: (() async -> Void)?
    /// Runs inside `stopRecording()` before it returns or throws, for a failure
    /// that lands while the view model is `.stopping`.
    var onStop: (() async -> Void)?

    struct ToldNotToGoOn: Error {}

    private(set) var giveUpCount = 0
    func giveUpStart() async { giveUpCount += 1 }

    func startRecording(format: AudioFormat, mayGoOn: @MainActor () -> Bool) async throws -> URL {
        startCount += 1
        lastStartFormat = format
        await onStart?()
        guard mayGoOn() else { throw ToldNotToGoOn() }
        if let startError { throw startError }
        isRecording = true
        recordingURL = fileURL
        return fileURL
    }

    func stopRecording() async throws {
        stopCount += 1
        await onStop?()
        if let stopError { throw stopError }
        isRecording = false
        recordingURL = nil
    }

    func finalizeAfterFailure() async throws {
        finalizeCount += 1
        await onFinalizeHold?()
        isRecording = false
        recordingURL = nil
        onFinalize?()
        if let finalizeError { throw finalizeError }
    }

    /// Simulate the underlying capture stream failing.
    func emitStreamError(_ message: String) {
        onStreamError?(message)
    }

    /// Simulate a buffer being refused by the encoder (BL-173).
    func emitWriteError(_ reason: WriteFailure = .other("write failed")) {
        onWriteError?(reason)
    }
}

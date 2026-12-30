//
//  StillSavingTests.swift
//  HomeRecTests
//
//  BL-185: a take whose close never ends used to leave "Stopping…" (or, after
//  a failure, "Starting…" on the next Record) on screen for ever. The M4A
//  writer's own case is `M4AEncoderTests.delayedWriterRetainsOwnership`.
//

import Testing
import Foundation
import AVFoundation
import Combine
@testable import HomeRec

/// Poll clock that moves only when told to, and shows what is still waiting.
@MainActor
final class ManualPollClock: PollClock {
    private struct Wait {
        var left: TimeInterval
        let countsSleep: Bool
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var waits: [UUID: Wait] = [:]

    var pendingWaits: Int { waits.count }
    /// What the longest of them still has to go.
    var longestWait: TimeInterval? { waits.values.map(\.left).max() }

    func sleep(for interval: TimeInterval) async throws {
        try await wait(interval, countsSleep: true)
    }

    func sleepWhileAwake(for interval: TimeInterval) async throws {
        try await wait(interval, countsSleep: false)
    }

    private func wait(_ interval: TimeInterval, countsSleep: Bool) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waits[id] = Wait(left: interval, countsSleep: countsSleep, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in self.waits.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError()) }
        }
    }

    func advance(by seconds: TimeInterval) { pass(seconds, asleep: false) }

    /// The Mac sleeps for this long.
    func macSleeps(for seconds: TimeInterval) { pass(seconds, asleep: true) }

    private func pass(_ seconds: TimeInterval, asleep: Bool) {
        for (id, var wait) in waits where wait.countsSleep || !asleep {
            wait.left -= seconds
            waits[id] = wait.left <= 0 ? nil : wait
            if wait.left <= 0 { wait.continuation.resume() }
        }
    }
}

@MainActor
struct StillSavingTests {
    private let controller = MockRecordingControlling()
    private let pollClock = ManualPollClock()
    private let clock = ManualClock()

    private func makeViewModel(announce: @escaping (String) -> Void = { _ in }) -> RecorderViewModel {
        RecorderViewModel(
            controller: controller, permissions: MockPermissionProviding(.granted),
            clock: clock, audioSource: MockAudioSourceProviding(),
            installLocation: MockInstallLocationProviding(),
            notificationCenter: NotificationCenter(), pollClock: pollClock, announce: announce
        )
    }

    /// Reach the bound with the close still held, one second at a time at the
    /// end so a shorter delay is caught too.
    private func passTheBound(_ model: RecorderViewModel) async {
        await waitUntil("the close to be timed") { pollClock.pendingWaits == 1 }
        pollClock.advance(by: 29)
        await settle()
        #expect(!model.isStillSaving, "told before 30 s")
        pollClock.advance(by: 1)
        await waitUntil("the user to be told") { model.isStillSaving }
    }

    /// Nothing limits `stopCapture()` either, whatever the format.
    @Test("A WAV stop held in capture says so after 30 s, keeps its file, and ends normally")
    func stopHeldInCapture() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("still-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let domain = "StillSavingTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = LastRecordingStore(defaults: defaults)
        let capture = MockAudioCapturing()
        let location = MockSaveLocationProviding(directory: directory)
        let source = MockAudioSourceProviding()
        let controller = RecordingController(
            captureManager: capture, audioRecorder: AudioRecorder(), saveLocation: location, audioSource: source
        )
        var spoken: [String] = []
        let model = RecorderViewModel(
            controller: controller, permissions: MockPermissionProviding(.granted),
            clock: clock, saveLocation: location, audioSource: source,
            installLocation: MockInstallLocationProviding(), defaults: defaults,
            notificationCenter: NotificationCenter(), pollClock: pollClock,
            lastRecordingStore: store, announce: { spoken.append($0) }
        )
        let gate = Gate()
        defer { gate.release() }
        await model.startRecording()
        let url = try #require(controller.recordingURL)
        #expect(capture.simulateAudioBuffer(SampleBufferFixtures.makePCMBuffer(
            channels: 2, frames: 1_024, sampleRate: 48_000, interleaved: false
        ) { _, _ in 0.25 }))
        capture.onStopCapture = { await gate.wait() }

        let stop = Task { await model.stopRecording() }
        await waitUntil("the stop to be held in capture") { gate.isWaiting }
        #expect(model.statusText == "Stopping…")
        await passTheBound(model)

        #expect(model.statusText == "Still saving…")
        #expect(spoken == ["Still saving… \(RecorderViewModel.stillSavingMessage)"])
        #expect(model.state == .stopping)
        #expect(!model.allowsProcessTermination)
        #expect(model.recordingURLProvider() == url)
        #expect(store.load() == nil, "not remembered before it closes")
        #expect(!model.showError, "no alert")
        await model.toggleRecording()
        #expect(controller.recordingURL == url, "no second take while this one owns its file")

        gate.release()
        await stop.value
        #expect(!model.isStillSaving)
        #expect(model.state == .idle)
        #expect(model.allowsProcessTermination)
        #expect(controller.recordingURL == nil)
        #expect(model.recordingDrag?.url == url)
        #expect(store.load()?.url == url)
        #expect(try AVAudioFile(forReading: url).length == 1_024)
        #expect(spoken.count == 1)
    }

    /// The next Record used to wait in `.starting` until the app was quit.
    @Test("Record pressed on a failed take that never closes gives up at 30 s, and works again after the close",
          arguments: [false, true])
    func retryDoesNotWaitForEver(closeFails: Bool) async {
        let model = makeViewModel()
        var alerts = 0
        let observation = model.$showError.sink { if $0 { alerts += 1 } }
        defer { observation.cancel() }
        let gate = Gate()
        defer { gate.release() }
        controller.onFinalizeHold = { await gate.wait() }
        struct CannotClose: LocalizedError { var errorDescription: String? { "Cannot close" } }
        if closeFails { controller.finalizeError = CannotClose() }

        await model.startRecording()
        controller.emitStreamError("stream died")
        await waitUntil("the failed take's close to be held") { gate.isWaiting }
        var gaveUp = false
        let retry = Task {
            await model.startRecording()
            gaveUp = true
        }
        await waitUntil("the retry to wait for the close") { model.state == .starting }
        await passTheBound(model)
        await waitUntil("the retry to stop waiting") { gaveUp }

        #expect(model.state == .error(.streamFailed("stream died")))
        #expect(model.statusText == "Something went wrong", "still a failed take")
        #expect(!model.allowsProcessTermination)
        #expect(model.recordingURLProvider() != nil)
        var moves: [RecordingState] = []
        let states = model.$state.dropFirst().sink { moves.append($0) }
        await model.startRecording()
        states.cancel()
        #expect(moves.isEmpty, "Record is off while this shows")
        #expect(controller.startCount == 1)
        #expect(alerts == 0)

        gate.release()
        await waitUntil("the failed take to close") { model.allowsProcessTermination }
        await retry.value
        await settle()
        #expect(!model.isStillSaving)
        #expect(model.statusText == "Something went wrong")
        let outcome: RecorderError = closeFails ? .stopFailed("Cannot close") : .streamFailed("stream died")
        #expect(model.state == .error(outcome))
        #expect(model.errorMessage == outcome.message)
        #expect(alerts == 1, "the failure is news once")
        #expect(controller.startCount == 1, "an old Record press must not start a take by itself")

        await model.startRecording()
        #expect(model.state == .recording)
        #expect(controller.startCount == 2)
    }

    @Test("A failed take is still announced as failed")
    func failedTakeIsAnnouncedAsFailed() async {
        var spoken: [String] = []
        let model = makeViewModel { spoken.append($0) }
        let gate = Gate()
        defer { gate.release() }
        controller.onFinalizeHold = { await gate.wait() }
        await model.startRecording()
        controller.emitStreamError("stream died")
        await waitUntil("the failed take's close to be held") { gate.isWaiting }
        await passTheBound(model)
        #expect(spoken == ["Something went wrong. \(RecorderViewModel.stillSavingMessage)"])
    }

    /// The message would otherwise stay, with Record off, over a closed take.
    @Test("A close that ends just as the 30 s do leaves no message behind", arguments: 0..<8)
    func closeEndsAtTheBound(turnsBetween: Int) async {
        let model = makeViewModel()
        let gate = Gate()
        defer { gate.release() }
        controller.onFinalizeHold = { await gate.wait() }
        await model.startRecording()
        controller.emitStreamError("stream died")
        await waitUntil("the close to be timed") { gate.isWaiting && pollClock.pendingWaits == 1 }
        let retry = Task { await model.startRecording() }
        await waitUntil("the retry to wait for the close") { model.state == .starting }

        gate.release()
        for _ in 0..<turnsBetween { await Task.yield() }
        pollClock.advance(by: 30)
        await retry.value
        await waitUntil("the failed take to close") { model.allowsProcessTermination || model.state == .recording }
        await settle()

        #expect(!model.isStillSaving)
        if model.state != .recording { await model.startRecording() }
        #expect(model.state == .recording)
        #expect(controller.startCount == 2)
    }

    @Test("A close that ends in time says nothing and leaves no timer, nor does the next take",
          arguments: [false, true])
    func promptCloseIsSilent(failedTake: Bool) async {
        var spoken: [String] = []
        let model = makeViewModel { spoken.append($0) }
        let gate = Gate()
        defer { gate.release() }
        controller.onStop = { await gate.wait() }
        controller.onFinalizeHold = { await gate.wait() }
        await model.startRecording()
        #expect(pollClock.pendingWaits == 0, "only a close is timed")

        let stop = failedTake ? nil : Task { await model.stopRecording() }
        if failedTake { controller.emitStreamError("stream died") }
        await waitUntil("the close to be timed") { gate.isWaiting && pollClock.pendingWaits == 1 }
        pollClock.advance(by: 29)
        gate.release()
        await stop?.value
        await waitUntil("the take to close") { model.allowsProcessTermination }
        await waitUntil("its timer to be gone") { pollClock.pendingWaits == 0 }
        #expect(!clock.isTicking)

        await model.startRecording()
        #expect(model.state == .recording)
        pollClock.advance(by: 60)
        await settle()
        #expect(!model.isStillSaving)
        #expect(model.statusText == "Recording")
        #expect(pollClock.pendingWaits == 0)
        #expect(spoken.isEmpty)
    }
}

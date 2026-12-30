//
//  StuckStartTests.swift
//  HomeRecTests
//
//  BL-199: nothing limits what a start waits for, so "Starting…" could stay
//  until the app was quit. After 30 s the user is told, and from then on that
//  start may only end: a recording that begins by itself minutes after the
//  press would be worse than none. The app from its view model down to the
//  disk; only the sound is fake.
//

import AVFoundation
import Combine
import Foundation
import ScreenCaptureKit
import Testing
@testable import HomeRec

/// `.serialized` because `M4AEncoder.finalize()` blocks a thread while it waits.
@Suite(.serialized)
@MainActor
struct StuckStartTests {
    private typealias App = EmptyTakeTests.App

    private static let message =
        "Home Rec can't start recording right now. Quit Home Rec, open it again, then try once more."

    nonisolated static let sources: [AudioSource] = [.systemAll, .app(bundleID: "com.example.player"), .mic(deviceUID: "usb-mic")]

    /// Everything a start waits for. The first may wait for the Mac's list of
    /// apps, the last is the clean-up of a start that has already failed.
    enum Step: CaseIterable {
        case checkingSource, setup, startingCapture, cleaningUp
    }

    private struct Refused: Error {}

    /// Holds the next start at `step`. `release` lets it, and all later ones, go on.
    private func hold(_ app: App, at step: Step) -> Gate {
        let gate = Gate()
        let wait: () async -> Void = { await gate.wait() }
        switch step {
        case .checkingSource: app.source.onValidate = wait
        case .setup: app.capture.onSetup = wait
        case .startingCapture: app.capture.onStartCapture = wait
        case .cleaningUp:
            app.capture.startCaptureError = Refused()
            app.capture.onCleanup = wait
        }
        return gate
    }

    /// One second at a time at the end, so a shorter limit is caught too.
    private func passTheLimit(_ app: App) async {
        await waitUntil("the start to be timed") {
            app.pollClock.pendingWaits == 1 && app.pollClock.longestWait == 30
        }
        app.pollClock.advance(by: 29)
        await settle()
        #expect(!app.viewModel.isStartStuck, "told before 30 s")
        #expect(app.viewModel.statusText == "Starting…")
        app.pollClock.advance(by: 1)
        await waitUntil("the user to be told") { app.viewModel.isStartStuck }
    }

    /// What a normal start still has to do, whatever happened before it.
    private func expectNextTakeRecords(_ app: App) async throws {
        app.capture.startCaptureError = nil
        app.capture.setupError = nil
        app.source.validateError = nil
        let url = try await app.start(.wav)
        app.play()
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(try AVAudioFile(forReading: url).length == 1_024)
        app.expectLastRecording(RecordingDrag(url: url))
    }

    // MARK: - Past the limit

    @Test("A start held anywhere says so after 30 s, and ends as one that failed, never as a recording",
          arguments: Step.allCases, sources)
    func held(step: Step, source: AudioSource) async throws {
        let app = try App(source: source)
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        let starts = app.capture.startCount
        let setups = app.capture.setupCount
        let gate = hold(app, at: step)
        defer { gate.release() }
        var moves: [RecordingState] = []
        let states = app.viewModel.$state.dropFirst().sink { moves.append($0) }
        defer { states.cancel() }
        var mayQuit: [Bool] = []
        let quits = app.viewModel.allowsProcessTerminationPublisher.dropFirst().sink { mayQuit.append($0) }
        defer { quits.cancel() }

        let start = Task { await app.viewModel.startRecording() }
        await waitUntil("the start to be held") { gate.isWaiting }
        await passTheLimit(app)

        #expect(app.viewModel.longWaitMessage == Self.message)
        #expect(app.viewModel.statusText == "Something went wrong")
        #expect(app.spoken == ["Something went wrong. \(Self.message)"])
        #expect(app.messages.isEmpty && !app.viewModel.showError, "no alert")
        // All that a start forbids, it still does.
        #expect(app.viewModel.state == .starting)
        #expect(!app.viewModel.allowsProcessTermination, "an update would end the app now")
        #expect(!app.viewModel.showsSettingsShelf && !app.viewModel.showsRecordingControls)
        let validations = app.source.validateCount
        await app.viewModel.toggleRecording()
        await app.viewModel.startRecording()
        #expect(app.source.validateCount == validations, "a second start")
        app.pollClock.advance(by: 3_600)
        await settle()

        gate.release()
        await start.value
        await settle()
        #expect(moves == [.starting, app.viewModel.state], "\(moves)")
        guard case .error(.startFailed) = app.viewModel.state else {
            Issue.record("ended as \(app.viewModel.state)")
            return
        }
        #expect(mayQuit == [false, true], "a parked update is let go once, at the end")
        #expect(app.messages == [RecorderError.startFailed("").message])
        #expect(app.viewModel.recoverySuggestion == .tryAgain)
        #expect(!app.viewModel.isStartStuck && app.viewModel.longWaitMessage == nil)
        #expect(app.spoken.count == 1)
        #expect(app.pollClock.pendingWaits == 0)
        #expect(app.controller.recordingURL == nil)
        #expect(!app.recorder.recording)
        let capturing = step == .startingCapture || step == .cleaningUp
        #expect(app.capture.startCount == starts + (capturing ? 1 : 0), "capture begun by itself")
        // Setting up could ask for access again, long after the press.
        #expect(app.capture.setupCount == setups + (step == .checkingSource ? 0 : 1), "set up after the limit")
        app.expectLastRecording(earlier)

        try await expectNextTakeRecords(app)
    }

    /// The capture is on by the time a late start reports it. Sound from before
    /// the limit stays; what comes after it is not let in.
    @Test("Capture that comes on late, with sound, is turned off again", arguments: AudioFormat.available, sources)
    func lateSuccessWithSound(format: AudioFormat, source: AudioSource) async throws {
        let app = try App(source: source)
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        let cleanups = app.capture.cleanupCount
        let gate = hold(app, at: .startingCapture)
        defer { gate.release() }
        app.viewModel.setFormat(format)
        let start = Task { await app.viewModel.startRecording() }
        await waitUntil("the start to be held") { gate.isWaiting }
        let url = try #require(app.controller.recordingURL)
        for _ in 0..<20 { app.play() }
        await passTheLimit(app)
        for _ in 0..<200 { app.play() }
        gate.release()
        await start.value

        let length = try AVAudioFile(forReading: url).length
        #expect(length > 15 * 1_024 && length < 25 * 1_024, "\(length) frames")
        #expect(app.viewModel.state != .recording)
        #expect(app.capture.cleanupCount == cleanups + 1)
        #expect(app.messages == [
            "\(RecorderError.startFailed("").message) The sound captured so far is in your save folder."
        ])
        #expect(app.controller.recordingURL == nil)
        #expect(!app.recorder.recording)
        app.expectLastRecording(earlier)
        app.capture.onStartCapture = nil
        try await expectNextTakeRecords(app)
    }

    @Test("A start that fails late reports its failure as an early one does", arguments: [false, true])
    func lateFailure(late: Bool) async throws {
        let unavailable = AudioSourceError.appNotRunning("com.example.player")
        let denied = NSError(domain: SCStreamErrorDomain, code: SCStreamError.userDeclined.rawValue)
        let cases: [(Step, any Error, RecordingState)] = [
            (.checkingSource, unavailable, .error(.sourceUnavailable(unavailable))),
            (.setup, Refused(), .error(.startFailed(Refused().localizedDescription))),
            (.startingCapture, Refused(), .error(.startFailed(Refused().localizedDescription))),
            (.setup, denied, .idle),
        ]
        for (step, error, outcome) in cases {
            let app = try App(source: .app(bundleID: "com.example.player"))
            defer { app.remove() }
            let gate = hold(app, at: step)
            defer { gate.release() }
            switch step {
            case .checkingSource: app.source.validateError = error
            case .setup: app.capture.setupError = error
            case .startingCapture, .cleaningUp: app.capture.startCaptureError = error
            }
            let start = Task { await app.viewModel.startRecording() }
            await waitUntil("the start to be held") { gate.isWaiting }
            if late { await passTheLimit(app) }
            gate.release()
            await start.value

            #expect(app.viewModel.state == outcome)
            #expect(app.viewModel.permissionStatus == (outcome == .idle ? .denied : .granted))
            #expect(!app.viewModel.isStartStuck)
            #expect(app.viewModel.allowsProcessTermination)
            #expect(app.spoken.count == (late ? 1 : 0))
            await waitUntil("its timer to be gone") { app.pollClock.pendingWaits == 0 }
            #expect(app.controller.recordingURL == nil)
            #expect(try app.files().isEmpty)
        }
    }

    @Test("A capture that fails while its start is stuck adds no message of its own")
    func streamFailsWhileStuck() async throws {
        let app = try App()
        defer { app.remove() }
        let gate = hold(app, at: .startingCapture)
        defer { gate.release() }
        let start = Task { await app.viewModel.startRecording() }
        await waitUntil("the start to be held") { gate.isWaiting }
        await passTheLimit(app)
        app.capture.simulateStreamError("stream died")
        gate.release()
        await start.value
        #expect(app.messages == [RecorderError.startFailed("").message])
        try await expectNextTakeRecords(app)
    }

    // MARK: - Up to the limit

    @Test("A start that takes a second less than the limit records, and hears nothing of it later",
          arguments: [Step.checkingSource, .setup, .startingCapture], sources)
    func justInTime(step: Step, source: AudioSource) async throws {
        let app = try App(source: source)
        defer { app.remove() }
        let gate = hold(app, at: step)
        defer { gate.release() }
        let start = Task { await app.viewModel.startRecording() }
        await waitUntil("the start to be timed") { gate.isWaiting && app.pollClock.pendingWaits == 1 }
        app.pollClock.advance(by: 29)
        await settle()
        gate.release()
        await start.value
        try #require(app.viewModel.state == .recording)
        let url = try #require(app.controller.recordingURL)
        app.play()
        await waitUntil("its timer to be gone") { app.pollClock.pendingWaits == 0 }
        app.pollClock.advance(by: 60)
        await settle()
        #expect(app.viewModel.state == .recording)
        #expect(app.viewModel.statusText.hasPrefix("Recording"))
        #expect(app.viewModel.longWaitMessage == nil)
        app.play()
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(app.spoken.isEmpty && app.messages.isEmpty)
        #expect(try AVAudioFile(forReading: url).length == 2_048)
        app.expectLastRecording(RecordingDrag(url: url))
    }

    /// Either is right. Both, a recording under "can't start", is not.
    @Test("A start that succeeds just as the limit passes is a recording or a failure, never both",
          arguments: 0..<8, [false, true])
    func atTheLimit(turnsBetween: Int, limitFirst: Bool) async throws {
        let app = try App()
        defer { app.remove() }
        let gate = hold(app, at: .startingCapture)
        defer { gate.release() }
        let start = Task { await app.viewModel.startRecording() }
        await waitUntil("the start to be timed") { gate.isWaiting && app.pollClock.pendingWaits == 1 }
        if limitFirst { app.pollClock.advance(by: 30) } else { gate.release() }
        for _ in 0..<turnsBetween { await Task.yield() }
        if limitFirst { gate.release() } else { app.pollClock.advance(by: 30) }
        await start.value
        await settle()
        #expect(!app.viewModel.isStartStuck)
        #expect(app.spoken.isEmpty == (app.viewModel.state == .recording), "\(app.viewModel.state)")
        #expect((app.controller.recordingURL != nil) == (app.viewModel.state == .recording))
        #expect(app.capture.capturing == (app.viewModel.state == .recording))
    }

    // MARK: - What does not count

    @Test("Time the Mac spends asleep does not count, for a start or for a close", arguments: [false, true])
    func asleep(isClose: Bool) async throws {
        let app = try App()
        defer { app.remove() }
        let gate = isClose ? Gate() : hold(app, at: .setup)
        defer { gate.release() }
        if isClose {
            _ = try await app.start(.wav)
            app.play()
            app.capture.onStopCapture = { await gate.wait() }
        }
        let work = Task {
            if isClose { await app.viewModel.stopRecording() } else { await app.viewModel.startRecording() }
        }
        await waitUntil("the wait to be timed") { gate.isWaiting && app.pollClock.pendingWaits == 1 }
        app.pollClock.advance(by: 10)
        app.pollClock.macSleeps(for: 8 * 3_600)
        app.pollClock.advance(by: 19)
        await settle()
        #expect(app.spoken.isEmpty && app.viewModel.longWaitMessage == nil, "told after 29 s awake")
        app.pollClock.advance(by: 1)
        await waitUntil("the user to be told") { app.viewModel.longWaitMessage != nil }
        gate.release()
        await work.value
    }

    @Test("Time at the microphone prompt, or waiting for a failed take to close, does not count",
          arguments: [false, true])
    func waitsBeforeTheStart(forClose: Bool) async throws {
        let app = try App(source: .mic(deviceUID: "usb-mic"))
        defer { app.remove() }
        let before = Gate()
        defer { before.release() }
        if forClose {
            _ = try await app.start(.wav)
            app.capture.onStopCapture = { await before.wait() }
            app.capture.simulateStreamError("stream died")
            await waitUntil("the failed take's close to be held") { before.isWaiting }
        } else {
            app.permissions.onRequest = { await before.wait() }
        }
        let gate = hold(app, at: .setup)
        defer { gate.release() }
        let start = Task { await app.viewModel.startRecording() }
        await waitUntil("the wait before the start") { before.isWaiting && app.viewModel.state == .starting }
        #expect(app.pollClock.pendingWaits == (forClose ? 1 : 0), "only a close is timed here")
        app.pollClock.advance(by: 20)
        before.release()
        await waitUntil("the start to be held") { gate.isWaiting }
        await passTheLimit(app)
        gate.release()
        await start.value
        #expect(app.viewModel.state != .recording)
    }

    // MARK: - Quit

    /// The coordinator's own limit is what ends the app, before and after ours.
    @Test("Quit is answered within its own limit, and a start that then succeeds does not record",
          arguments: Step.allCases)
    func quit(step: Step) async throws {
        let app = try App()
        defer { app.remove() }
        let gate = hold(app, at: step)
        defer { gate.release() }
        let start = Task { await app.viewModel.startRecording() }
        await waitUntil("the start to be held") { gate.isWaiting }
        await passTheLimit(app)
        var replies: [Bool] = []
        let coordinator = TerminationCoordinator(
            timeout: .milliseconds(50),
            isSafeToQuit: { app.viewModel.allowsProcessTermination },
            drain: { await app.viewModel.finishForTermination() },
            reply: { replies.append($0) }
        )
        #expect(coordinator.shouldTerminate() == .terminateLater)
        await waitUntil("the reply to macOS") { !replies.isEmpty }
        #expect(gate.isWaiting && app.viewModel.state == .starting, "still held, so the limit answered")
        gate.release()
        await start.value
        await settle()
        #expect(replies == [true])
        #expect(!app.capture.capturing)
        #expect(app.controller.recordingURL == nil)
    }
}

//
//  GivenUpStartTests.swift
//  HomeRecTests
//
//  After 30 s Home Rec says that it can't start recording and to quit it. From
//  then on nothing may be recorded, and the file must be finished, since the
//  start itself may never end (BL-199, review). So the limit and the clean-up
//  both finish the same file: here in every order in which that could close,
//  remove or claim it twice. Real encoders and real files; only the sound is
//  fake.
//

import AppKit
import AVFoundation
import Foundation
import os
import Testing
@testable import HomeRec

/// `.serialized` because `M4AEncoder.finalize()` blocks a thread while it waits.
@Suite(.serialized)
@MainActor
struct GivenUpStartTests {
    private typealias App = EmptyTakeTests.App

    private static let couldNotStart =
        "Home Rec couldn't start recording. Make sure some audio is playing, then try again."
    private static let kept = "\(couldNotStart) The sound captured so far is in your save folder."

    private static let twentyBuffers: AVAudioFramePosition = 20 * 1_024

    private struct Refused: Error {}

    /// A real encoder that counts how often it is closed.
    private final class Counted: AudioFileEncoder {
        nonisolated static func factory(
            _ closes: OSAllocatedUnfairLock<Int>, finish: M4AEncoderTests.HeldFinish? = nil
        ) -> (AudioFormat) throws -> any AudioFileEncoder {
            { format in
                let real: any AudioFileEncoder = if format == .m4a, let finish {
                    M4AEncoder(finalizeWait: 0.1, deliverFinish: finish.hold)
                } else {
                    try format.makeEncoder()
                }
                return Counted(real, closes)
            }
        }

        nonisolated(unsafe) private let real: any AudioFileEncoder
        nonisolated private let closes: OSAllocatedUnfairLock<Int>
        nonisolated init(_ real: any AudioFileEncoder, _ closes: OSAllocatedUnfairLock<Int>) {
            (self.real, self.closes) = (real, closes)
        }
        nonisolated var createdFile: RecordingDrag? { real.createdFile }
        nonisolated func createFile(at url: URL, sampleRate: Double, channels: Int) throws {
            try real.createFile(at: url, sampleRate: sampleRate, channels: channels)
        }
        nonisolated func writeBuffer(_ buffer: AVAudioPCMBuffer) throws -> AVAudioFrameCount {
            try real.writeBuffer(buffer)
        }
        nonisolated func finalize() throws {
            closes.withLock { $0 += 1 }
            try real.finalize()
        }
    }

    /// Where macOS keeps the start waiting when the limit passes.
    enum Held: CaseIterable {
        case setup, startCapture
        /// The start has failed, and macOS doesn't end the capture.
        case cleanup
    }

    /// How the start ends once it is let go.
    enum End: CaseIterable {
        case success, failure
    }

    /// A start held where `held` says, with its file open.
    private func hold(_ app: App, _ held: Held, _ format: AudioFormat) async throws
        -> (start: Task<Void, Never>, gate: Gate, url: URL) {
        let gate = Gate()
        switch held {
        case .setup: app.capture.onSetup = { await gate.wait() }
        case .startCapture: app.capture.onStartCapture = { await gate.wait() }
        case .cleanup:
            app.capture.startCaptureError = Refused()
            app.capture.onStartCapture = { for _ in 0..<20 { app.play() } }
            app.capture.onCleanup = { await gate.wait() }
        }
        app.viewModel.setFormat(format)
        let start = Task { await app.viewModel.startRecording() }
        await waitUntil("the start to be held") { gate.isWaiting && app.pollClock.longestWait == 30 }
        return (start, gate, try #require(app.controller.recordingURL))
    }

    private func passTheLimit(_ app: App) async {
        app.pollClock.advance(by: 30)
        await waitUntil("the user to be told") { app.viewModel.isStartStuck }
    }

    /// Lets go of all that a start can be held by, for the next one.
    private func letGo(_ app: App) {
        app.capture.onSetup = nil
        app.capture.onStartCapture = nil
        app.capture.onCleanup = nil
        app.capture.setupError = nil
        app.capture.startCaptureError = nil
    }

    private func size(_ url: URL) -> Int? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
    }

    private func frames(_ url: URL) -> AVAudioFramePosition? { try? AVAudioFile(forReading: url).length }

    private func expectNextTakeRecords(_ app: App, _ closes: OSAllocatedUnfairLock<Int>) async throws {
        letGo(app)
        let before = closes.withLock { $0 }
        let url = try await app.start(.wav)
        app.play()
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(frames(url) == 1_024)
        #expect(closes.withLock { $0 } == before + 1)
        app.expectLastRecording(RecordingDrag(url: url))
    }

    // MARK: - The limit first (2, 3, 5)

    @Test("Nothing is written once the user was told, and the file plays before the start has ended",
          arguments: Held.allCases, AudioFormat.available)
    func finishedAtTheLimit(held: Held, format: AudioFormat) async throws {
        for end in End.allCases {
            let closes = OSAllocatedUnfairLock(initialState: 0)
            let app = try App(encoder: Counted.factory(closes))
            defer { app.remove() }
            let ordinary = try await app.start(format)
            for _ in 0..<20 { app.play() }
            await app.viewModel.stopRecording()
            let earlier = try #require(app.viewModel.recordingDrag)

            let (start, gate, url) = try await hold(app, held, format)
            defer { gate.release() }
            if held != .cleanup { for _ in 0..<20 { app.play() } }
            await passTheLimit(app)
            for _ in 0..<2_000 { app.play() }
            await waitUntil("the file to be finished") { !app.recorder.recording }

            // As it is if the user now quits, as they were told to.
            #expect(frames(url) != nil && frames(url) == frames(ordinary))
            let finished = size(url)
            #expect(closes.withLock { $0 } == 2)
            // Still this start's: no other can begin, and nothing offers its file.
            #expect(app.viewModel.state == .starting && app.viewModel.isStartStuck)
            #expect(app.controller.recordingURL == url)
            #expect(!app.viewModel.allowsProcessTermination)
            await #expect(throws: RecordingControllerError.self) {
                _ = try await app.controller.startRecording(format: .wav)
            }
            #expect(app.messages.isEmpty)
            #expect(app.viewModel.lastRecordingURL == earlier.url)

            if end == .failure {
                app.capture.setupError = Refused()
                app.capture.startCaptureError = Refused()
            }
            gate.release()
            for _ in 0..<50 { app.play() }
            await start.value
            #expect(app.messages == [Self.kept])
            #expect(size(url) == finished)
            #expect(closes.withLock { $0 } == 2, "closed twice")
            #expect(!app.capture.capturing)
            #expect(app.offeredForRecovery().isEmpty)
            app.expectLastRecording(earlier)
            try await expectNextTakeRecords(app, closes)
        }
    }

    @Test("From the moment a start has failed, no sound is written while macOS is still ending the capture",
          arguments: AudioFormat.available)
    func nothingDuringCleanup(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        let ordinary = try await app.start(format)
        for _ in 0..<20 { app.play() }
        await app.viewModel.stopRecording()
        let (start, gate, url) = try await hold(app, .cleanup, format)
        defer { gate.release() }
        for _ in 0..<2_000 { app.play() }
        gate.release()
        await start.value
        #expect(app.spoken.isEmpty, "the limit had no part in this")
        #expect(frames(url) != nil && frames(url) == frames(ordinary))
        #expect(app.messages == [Self.kept])
    }

    @Test("A file without sound goes at the limit, and one put in its place later stays",
          arguments: [Held.setup, .startCapture], AudioFormat.available)
    func emptyGoesAtTheLimit(held: Held, format: AudioFormat) async throws {
        for end in End.allCases {
            let closes = OSAllocatedUnfairLock(initialState: 0)
            let app = try App(encoder: Counted.factory(closes))
            defer { app.remove() }
            let earlier = try await app.earlierTake()
            let (start, gate, url) = try await hold(app, held, format)
            defer { gate.release() }
            #expect(FileManager.default.fileExists(atPath: url.path), "no file to remove, so this proves nothing")
            await passTheLimit(app)
            await waitUntil("the file to go") { !FileManager.default.fileExists(atPath: url.path) }
            #expect(app.offeredForRecovery().isEmpty)
            #expect(app.controller.recordingURL == url, "still this start's")

            let other = Data("somebody else's".utf8)
            try other.write(to: url)
            if end == .failure {
                app.capture.setupError = Refused()
                app.capture.startCaptureError = Refused()
            }
            gate.release()
            await start.value
            #expect(app.messages == [Self.couldNotStart])
            #expect(try Data(contentsOf: url) == other)
            #expect(closes.withLock { $0 } == 2, "closed twice")
            app.expectLastRecording(earlier)
            try await expectNextTakeRecords(app, closes)
        }
    }

    // MARK: - While the file is being closed (4, 6, 10)

    enum First: CaseIterable {
        case limit, cleanup
    }

    /// Only the M4A writer can take long to close. Whoever comes second must
    /// wait for the close that is under way.
    @Test("The start is not over before its slow file is, whoever began to close it",
          arguments: First.allCases, [false, true])
    func slowClose(first: First, streamFails: Bool) async throws {
        let closes = OSAllocatedUnfairLock(initialState: 0)
        let finish = M4AEncoderTests.HeldFinish()
        defer { finish.release() }
        let app = try App(encoder: Counted.factory(closes, finish: finish))
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        let (start, gate, url) = try await hold(app, .startCapture, .m4a)
        defer { gate.release() }
        for _ in 0..<20 { app.play() }
        if first == .limit {
            await passTheLimit(app)
            await waitUntil("the limit to be closing the file") { finish.isHeld }
        } else {
            app.capture.startCaptureError = Refused()
        }
        gate.release()
        await waitUntil("the clean-up to be waiting for the file") { finish.isHeld && app.capture.cleanupCount == 2 }
        if first == .cleanup { await passTheLimit(app) }
        // Answers once the encoder has given up waiting: from here on, only the
        // writer's own callback says that the file has closed.
        #expect(app.recorder.recording)
        if streamFails { app.capture.simulateStreamError("stream died") }
        await settle()
        #expect(app.viewModel.state == .starting && app.viewModel.isStartStuck)
        #expect(app.controller.recordingURL == url)
        #expect(app.messages.isEmpty)

        finish.release()
        await start.value
        #expect(closes.withLock { $0 } == 2, "closed twice")
        #expect(app.messages == [Self.kept])
        #expect((frames(url) ?? 0) > 15 * 1_024)
        app.expectLastRecording(earlier)
        try await expectNextTakeRecords(app, closes)
    }

    @Test("A stream that fails around the limit closes nothing and says nothing", arguments: Held.allCases, [false, true])
    func streamFails(held: Held, beforeTheLimit: Bool) async throws {
        let closes = OSAllocatedUnfairLock(initialState: 0)
        let app = try App(encoder: Counted.factory(closes))
        defer { app.remove() }
        let (start, gate, url) = try await hold(app, held, .wav)
        defer { gate.release() }
        if held != .cleanup { for _ in 0..<20 { app.play() } }
        if beforeTheLimit { app.capture.simulateStreamError("stream died") }
        await passTheLimit(app)
        if !beforeTheLimit { app.capture.simulateStreamError("stream died") }
        gate.release()
        await start.value
        await settle()
        #expect(app.messages == [Self.kept])
        #expect(closes.withLock { $0 } == 1)
        #expect(frames(url) == Self.twentyBuffers)
        try await expectNextTakeRecords(app, closes)
    }

    // MARK: - Between the limit and the end (14)

    @Test("A finished file that is moved or replaced before the start ends is neither claimed nor removed",
          arguments: AudioFormat.available, [false, true])
    func movedAfterTheLimit(format: AudioFormat, isReplaced: Bool) async throws {
        let app = try App()
        defer { app.remove() }
        let (start, gate, url) = try await hold(app, .startCapture, format)
        defer { gate.release() }
        for _ in 0..<20 { app.play() }
        await passTheLimit(app)
        await waitUntil("the file to be finished") { !app.recorder.recording }
        let moved = app.folder.appendingPathComponent("moved.\(format.fileExtension)")
        try FileManager.default.moveItem(at: url, to: moved)
        let other = Data("somebody else's".utf8)
        if isReplaced { try other.write(to: url) }
        gate.release()
        await start.value
        #expect(app.messages == [Self.couldNotStart])
        #expect((frames(moved) ?? 0) > 15 * 1_024)
        #expect((try? Data(contentsOf: url)) == (isReplaced ? other : nil))
    }

    // MARK: - Quit (12, 13)

    @Test("When macOS is told that the app may quit, the file is finished", arguments: Held.allCases, [false, true])
    func quit(held: Held, beforeTheLimit: Bool) async throws {
        let closes = OSAllocatedUnfairLock(initialState: 0)
        let app = try App(encoder: Counted.factory(closes))
        defer { app.remove() }
        let (start, gate, url) = try await hold(app, held, .wav)
        defer { gate.release() }
        if held != .cleanup { for _ in 0..<20 { app.play() } }
        var framesAtReply: [AVAudioFramePosition?] = []
        // Quit's own limit is what answers, and the suite can't step its clock.
        let coordinator = TerminationCoordinator(
            timeout: .milliseconds(500),
            isSafeToQuit: { app.viewModel.allowsProcessTermination },
            drain: { await app.viewModel.finishForTermination() },
            reply: { _ in framesAtReply.append(frames(url)) }
        )
        if beforeTheLimit { #expect(coordinator.shouldTerminate() == .terminateLater) }
        await passTheLimit(app)
        await waitUntil("the file to be finished") { !app.recorder.recording }
        if !beforeTheLimit { #expect(coordinator.shouldTerminate() == .terminateLater) }
        await waitUntil("the reply to macOS") { !framesAtReply.isEmpty }
        #expect(gate.isWaiting && app.viewModel.state == .starting, "still held, so its limit answered")
        #expect(framesAtReply == [Self.twentyBuffers])
        gate.release()
        await start.value
        #expect(app.viewModel.state != .recording)
        #expect(closes.withLock { $0 } == 1)
    }

    // MARK: - What is not a start any more (7, 8, 9)

    @Test("Giving up closes nothing before a start, and nothing of a recording that has begun")
    func tooLateToGiveUp() async throws {
        let closes = OSAllocatedUnfairLock(initialState: 0)
        let app = try App(encoder: Counted.factory(closes))
        defer { app.remove() }
        await app.controller.giveUpStart()
        let url = try await app.start(.wav)
        app.play()
        await app.controller.giveUpStart()
        app.play()
        await settle()
        #expect(closes.withLock { $0 } == 0)
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(frames(url) == 2_048)
        await app.controller.giveUpStart()
        #expect(closes.withLock { $0 } == 1)
        #expect(app.messages.isEmpty)
    }

    @Test("Giving up twice closes once")
    func givenUpTwice() async throws {
        let closes = OSAllocatedUnfairLock(initialState: 0)
        let app = try App(encoder: Counted.factory(closes))
        defer { app.remove() }
        let (start, gate, url) = try await hold(app, .setup, .wav)
        defer { gate.release() }
        app.play()
        await passTheLimit(app)
        await app.controller.giveUpStart()
        await app.controller.giveUpStart()
        #expect(closes.withLock { $0 } == 1)
        gate.release()
        await start.value
        #expect(app.messages == [Self.kept])
        #expect(frames(url) == 1_024)
    }

    /// The limit waits for the last sound to come through. The start may end
    /// meanwhile, and the user may have pressed Record again.
    @Test("A limit that is overtaken by the next start leaves that one alone")
    func overtaken() async throws {
        let closes = OSAllocatedUnfairLock(initialState: 0)
        let app = try App(encoder: Counted.factory(closes))
        defer { app.remove() }
        let (start, gate, _) = try await hold(app, .startCapture, .wav)
        let limit = Gate()
        defer { gate.release(); limit.release() }
        app.play()
        app.capture.onEndDelivery = { [capture = app.capture] in
            capture.onEndDelivery = nil
            await limit.wait()
        }
        await passTheLimit(app)
        await waitUntil("the limit to be held") { limit.isWaiting }
        // Without it the clean-up would be the one to be held, for good.
        try #require(limit.isWaiting)
        gate.release()
        await start.value
        #expect(app.messages == [Self.kept])
        #expect(closes.withLock { $0 } == 1)

        letGo(app)
        let next = try await app.start(.wav)
        app.play()
        limit.release()
        await settle()
        app.play()
        #expect(closes.withLock { $0 } == 1, "the next recording was closed")
        #expect(app.viewModel.state == .recording)
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(frames(next) == 2_048)
    }
}

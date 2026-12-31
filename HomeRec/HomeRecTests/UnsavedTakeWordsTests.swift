//
//  UnsavedTakeWordsTests.swift
//  HomeRecTests
//
//  "What was captured up to that point is still in your save folder" was said
//  of every take that could not be written, also when its drive was out or
//  when nothing had been written at all (BL-199). `EmptyTakeTests` has the
//  second, `DiskImageTakeTests` the first on real drives.
//

import AVFoundation
import Foundation
import Testing
@testable import HomeRec

@Suite(.serialized)
@MainActor
struct UnsavedTakeWordsTests {
    private typealias App = EmptyTakeTests.App

    enum End: CaseIterable {
        case writeFails, writeFailsDuringStop, closeFails
    }

    private func end(_ end: End, in app: App) async throws {
        app.play()
        switch end {
        case .writeFails:
            app.play(sampleRate: 44_100)
            await waitUntil("the failure to end the take") { app.viewModel.state != .recording }
        case .writeFailsDuringStop:
            app.capture.onStopCapture = { [weak app] in app?.play(sampleRate: 44_100) }
            await app.viewModel.stopRecording()
        case .closeFails:
            await app.viewModel.stopRecording()
        }
        await app.teardownEnds()
    }

    private func makeApp(isUnplugged: Bool, _ end: End) throws -> App {
        try App(files: SavedFileCheck { _ in isUnplugged }) { format in
            end == .closeFails ? EmptyTakeTests.UnclosableWAV() : try format.makeEncoder()
        }
    }

    @Test("A take whose drive was pulled out is said to be on the drive, not in the save folder", arguments: End.allCases)
    func driveAway(how: End) async throws {
        let app = try makeApp(isUnplugged: true, how)
        defer { app.remove() }
        _ = try await app.start(.wav)
        try await end(how, in: app)
        #expect(app.messages == [
            "The drive was disconnected before Home Rec finished saving this recording. "
                + "What was saved before that should still be on the drive."
        ])
        #expect(app.viewModel.recoverySuggestion == nil)
    }

    @Test("With its drive here, the words are what they were", arguments: End.allCases)
    func driveHere(how: End) async throws {
        let app = try makeApp(isUnplugged: false, how)
        defer { app.remove() }
        _ = try await app.start(.wav)
        try await end(how, in: app)
        #expect(app.messages == [(how == .closeFails ? RecorderError.stopFailed("") : .writeFailed("")).message])
    }

    @Test("A take with no sound saved says there is no recording, wherever its drive is", arguments: [false, true])
    func nothingSaved(isUnplugged: Bool) async throws {
        let app = try makeApp(isUnplugged: isUnplugged, .writeFails)
        defer { app.remove() }
        _ = try await app.start(.wav)
        app.play(sampleRate: 44_100)
        await waitUntil("the failure to end the take") { app.viewModel.state != .recording }
        await app.teardownEnds()
        #expect(app.messages == [
            "Home Rec couldn't save any of the audio, so there is no recording. "
                + "Check the disk space or choose another save folder."
        ])
    }

    @Test("Other ways to end say nothing of the drive")
    func otherEnds() async throws {
        let app = try makeApp(isUnplugged: true, .writeFails)
        defer { app.remove() }
        _ = try await app.start(.wav)
        app.play()
        app.capture.simulateStreamError("stream died")
        await app.teardownEnds()
        #expect(app.messages == [RecorderError.streamFailed("").message])
    }

    /// Record pressed again is moving on: a write that failed is no news then,
    /// and better words for it must not make it so.
    @Test("Record pressed while the failed take closes still brings no message", arguments: [false, true])
    func retry(isUnplugged: Bool) async throws {
        let app = try makeApp(isUnplugged: isUnplugged, .writeFails)
        defer { app.remove() }
        _ = try await app.start(.wav)
        app.play()
        let gate = Gate()
        defer { gate.release() }
        app.capture.onStopCapture = { await gate.wait() }
        app.play(sampleRate: 44_100)
        await waitUntil("the failed take's close to be held") { gate.isWaiting }
        let retry = Task { await app.viewModel.startRecording() }
        await waitUntil("the retry to wait for it") { app.viewModel.state == .starting }
        gate.release()
        await retry.value
        #expect(app.viewModel.state == .recording)
        await settle()
        #expect(app.messages.isEmpty)
    }
}

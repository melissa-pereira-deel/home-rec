//
//  FailedStartSoundTests.swift
//  HomeRecTests
//
//  macOS may deliver sound before it reports whether the capture started, and
//  a start that fails then used to take that sound with it (BL-199). It stays
//  now, and the message says so; an empty file still goes. Sound that comes
//  after the user was told that nothing records is not let in, see
//  `GivenUpStartTests`. Real encoders and real files; only the sound is fake.
//

import AVFoundation
import Foundation
import ScreenCaptureKit
import Testing
@testable import HomeRec

/// `.serialized` because `M4AEncoder.finalize()` blocks a thread while it waits.
@Suite(.serialized)
@MainActor
struct FailedStartSoundTests {
    private typealias App = EmptyTakeTests.App

    private static let couldNotStart =
        "Home Rec couldn't start recording. Make sure some audio is playing, then try again."
    private static let kept = "The sound captured so far is in your save folder."
    private static let keptOnDesktop =
        "Your save folder isn't available, so the sound captured so far is on your Desktop."

    private struct Refused: Error {}

    enum Failure: CaseIterable {
        case atOnce, late, lateSuccess
    }

    /// Run a start that fails after `sound` has arrived, and return its file's URL.
    /// A late one goes on getting sound after the limit.
    private func failStart(
        _ failure: Failure, _ format: AudioFormat, in app: App, with error: any Error = Refused(),
        after sound: @escaping (URL) throws -> Void
    ) async throws -> URL {
        let gate = Gate()
        defer { gate.release() }
        app.capture.onStartCapture = { await gate.wait() }
        app.capture.startCaptureError = failure == .lateSuccess ? nil : error
        defer {
            app.capture.onStartCapture = nil
            app.capture.startCaptureError = nil
        }
        app.viewModel.setFormat(format)
        let start = Task { await app.viewModel.startRecording() }
        await waitUntil("the start to be timed") { gate.isWaiting && app.pollClock.longestWait == 30 }
        let url = try #require(app.controller.recordingURL)
        try sound(url)
        if failure != .atOnce {
            app.pollClock.advance(by: 30)
            await waitUntil("the user to be told") { app.viewModel.isStartStuck }
            for _ in 0..<50 { app.play() }
        }
        gate.release()
        await start.value
        #expect(app.viewModel.state != .recording)
        #expect(app.viewModel.allowsProcessTermination)
        #expect(app.controller.recordingURL == nil)
        return url
    }

    @Test("Sound that came before a start failed stays, plays, and is mentioned, but is not the last recording",
          arguments: Failure.allCases, AudioFormat.available)
    func soundStays(failure: Failure, format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        // The same sound in an ordinary recording, for its length: AAC's is not
        // the number of frames that went in.
        let ordinary = try await app.start(format)
        for _ in 0..<20 { app.play() }
        await app.viewModel.stopRecording()
        let earlier = try #require(app.viewModel.recordingDrag)
        let url = try await failStart(failure, format, in: app) { _ in for _ in 0..<20 { app.play() } }

        #expect(app.messages == ["\(Self.couldNotStart) \(Self.kept)"])
        #expect(app.viewModel.showError)
        #expect(app.viewModel.recoverySuggestion == .tryAgain)
        let audio = try AVAudioFile(forReading: url)
        #expect(try audio.length == AVAudioFile(forReading: ordinary).length)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 20_480))
        try audio.read(into: buffer)
        #expect(buffer.floatChannelData.map { abs($0[0][10_000]) > 0.1 } == true, "silent")
        #expect(app.offeredForRecovery().isEmpty, "it was closed, so there is nothing to recover")
        app.expectLastRecording(earlier)

        // The next one is an ordinary recording, and says nothing of this.
        let next = try await app.start(format)
        app.play()
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(app.messages.count == 1)
        #expect(FileManager.default.fileExists(atPath: url.path))
        app.expectLastRecording(RecordingDrag(url: next))
    }

    @Test("Without sound the file goes, and nothing is said of any", arguments: Failure.allCases, AudioFormat.available)
    func emptyGoes(failure: Failure, format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        // Sound kept once must not be mentioned again for a later start.
        let kept = try await failStart(.atOnce, format, in: app) { _ in app.play() }
        _ = try await failStart(failure, format, in: app) { url in
            #expect(FileManager.default.fileExists(atPath: url.path), "no file to remove, so this proves nothing")
        }
        #expect(app.messages.last == Self.couldNotStart)
        #expect(try app.files() == [earlier.url.lastPathComponent, kept.lastPathComponent])
        app.expectLastRecording(earlier)
    }

    @Test("A file with nothing in it but a failed write goes too", arguments: AudioFormat.available)
    func onlyWriteFailed(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        _ = try await failStart(.atOnce, format, in: app) { _ in app.play(sampleRate: 44_100) }
        #expect(app.messages == [Self.couldNotStart])
        #expect(try app.files().isEmpty)
    }

    @Test("Sound that is no longer in its place is not said to be there", arguments: AudioFormat.available, [false, true])
    func movedAway(format: AudioFormat, isReplaced: Bool) async throws {
        let app = try App()
        defer { app.remove() }
        let renamed = app.folder.appendingPathComponent("renamed")
        let other = Data("somebody else's".utf8)
        let url = try await failStart(.atOnce, format, in: app) { url in
            app.play()
            try FileManager.default.moveItem(at: url, to: renamed)
            if isReplaced { try other.write(to: url) }
        }
        #expect(app.messages == [Self.couldNotStart])
        #expect(FileManager.default.fileExists(atPath: renamed.path))
        #expect((try? Data(contentsOf: url)) == (isReplaced ? other : nil))
    }

    @Test("Sound whose file could not be closed stays as well")
    func closeFails() async throws {
        let app = try App { _ in EmptyTakeTests.UnclosableWAV() }
        defer { app.remove() }
        let url = try await failStart(.atOnce, .wav, in: app) { _ in app.play() }
        #expect(app.messages == ["\(Self.couldNotStart) \(Self.kept)"])
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    /// A real WAV that stores its first buffer and then reports that it failed.
    private final class FailsAfterStoring: AudioFileEncoder {
        private let wav = WAVWriter()
        private struct DiskGone: Error {}
        var createdFile: RecordingDrag? { wav.createdFile }
        func createFile(at url: URL, sampleRate: Double, channels: Int) throws {
            try wav.createFile(at: url, sampleRate: sampleRate, channels: channels)
        }
        func writeBuffer(_ buffer: AVAudioPCMBuffer) throws -> AVAudioFrameCount {
            _ = try wav.writeBuffer(buffer)
            throw DiskGone()
        }
        func finalize() throws { try wav.finalize() }
    }

    /// The recorder counts none of it, so to it the file is empty.
    @Test("A first write that failed halfway leaves sound, and that is mentioned", arguments: Failure.allCases)
    func partlyStored(failure: Failure) async throws {
        let app = try App { _ in FailsAfterStoring() }
        defer { app.remove() }
        let url = try await failStart(failure, .wav, in: app) { _ in app.play() }
        #expect(app.messages == ["\(Self.couldNotStart) \(Self.kept)"])
        #expect(try AVAudioFile(forReading: url).length == 1_024)
    }

    @Test("The message names the Desktop only when the chosen folder was away, also if it comes back meanwhile",
          arguments: Failure.allCases)
    func place(failure: Failure) async throws {
        let app = try App()
        defer { app.remove() }
        _ = try await failStart(failure, .wav, in: app) { _ in app.play() }
        #expect(app.controller.failedStartSoundPlace == .chosen)
        #expect(app.messages.last == "\(Self.couldNotStart) \(Self.kept)")

        app.location.configuredDirectory = nil
        _ = try await failStart(failure, .wav, in: app) { _ in app.play() }
        #expect(app.controller.failedStartSoundPlace == .chosen, "nobody chose another folder")
        #expect(app.messages.last == "\(Self.couldNotStart) \(Self.kept)")

        app.location.configuredDirectory = URL(fileURLWithPath: "/Volumes/Gone/Takes", isDirectory: true)
        app.location.isConfiguredLocationUnavailable = true
        _ = try await failStart(failure, .wav, in: app) { _ in
            app.play()
            app.location.isConfiguredLocationUnavailable = false
        }
        #expect(app.controller.failedStartSoundPlace == .fallback)
        #expect(app.messages.last == "\(Self.couldNotStart) \(Self.keptOnDesktop)")

        app.capture.startCaptureError = nil
        app.capture.onStartCapture = nil
        _ = try await app.start(.wav)
        #expect(app.controller.failedStartSoundPlace == nil)
        await app.viewModel.stopRecording()
    }

    @Test("Whatever the reason a start failed, the sound is mentioned")
    func otherReasons() async throws {
        let app = try App()
        defer { app.remove() }
        let gone = AudioSourceError.micNotAvailable("usb-mic")
        _ = try await failStart(.atOnce, .wav, in: app, with: gone) { _ in app.play() }
        #expect(app.viewModel.state == .error(.sourceUnavailable(gone)))
        #expect(app.messages.last == "The selected microphone isn't connected. \(Self.kept)")

        // Without access the guidance takes the place of a message, so this is all there is to say.
        let denied = NSError(domain: SCStreamErrorDomain, code: SCStreamError.userDeclined.rawValue)
        _ = try await failStart(.atOnce, .wav, in: app, with: denied) { _ in app.play() }
        #expect(app.viewModel.state == .idle)
        #expect(app.viewModel.permissionStatus == .denied)
        #expect(app.messages.last == Self.kept)
        #expect(app.viewModel.showError)

        app.location.configuredDirectory = URL(fileURLWithPath: "/Volumes/Gone/Takes", isDirectory: true)
        _ = try await failStart(.atOnce, .wav, in: app, with: denied) { _ in app.play() }
        #expect(app.messages.last == Self.keptOnDesktop)

        // Refused before there was a file: the one just kept is not this start's.
        app.source.validateError = gone
        await app.viewModel.startRecording()
        #expect(app.messages.last == "The selected microphone isn't connected.")
    }
}

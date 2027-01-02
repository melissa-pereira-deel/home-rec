//
//  EmptyTakeTests.swift
//  HomeRecTests
//
//  A recording that never got any sound is not a recording (BL-186d). It used
//  to be kept, shown as the last one and offered in Recover Recordings; only
//  FLAC said anything. The other half matters more: a file that holds sound,
//  or may, or is not ours, is never removed. Real encoders and real files
//  throughout. `DiskImageTakeTests` has the same on real drives.
//

import AppKit
import AVFoundation
import Combine
import Foundation
import Testing
@testable import HomeRec

/// `.serialized` because `M4AEncoder.finalize()` blocks a thread while it waits.
@Suite(.serialized)
@MainActor
struct EmptyTakeTests {

    private static let nothingCaptured =
        "No audio was captured for this recording. Check that audio was playing, then record again."

    /// The app from its view model down to the disk. Only the sound is fake.
    @MainActor
    final class App {
        let folder: URL
        let defaults: UserDefaults
        let capture = MockAudioCapturing()
        let source: MockAudioSourceProviding
        let location: MockSaveLocationProviding
        let permissions = MockPermissionProviding(.granted)
        let pollClock = ManualPollClock()
        let recorder: AudioRecorder
        let controller: RecordingController
        let viewModel: RecorderViewModel
        private(set) var messages: [String] = []
        /// What VoiceOver was given to say.
        private(set) var spoken: [String] = []
        private var subscription: AnyCancellable?
        private let domain = "EmptyTakeTests-\(UUID().uuidString)"

        init(source selected: AudioSource = .systemAll, files: SavedFileCheck = SavedFileCheck(),
             encoder: @escaping (AudioFormat) throws -> any AudioFileEncoder = { try $0.makeEncoder() }) throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("EmptyTakeTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defaults = try #require(UserDefaults(suiteName: domain))
            location = MockSaveLocationProviding(directory: folder)
            source = MockAudioSourceProviding(selectedSource: selected)
            recorder = AudioRecorder(encoderFactory: encoder)
            controller = RecordingController(
                captureManager: capture, audioRecorder: recorder,
                saveLocation: location, audioSource: source
            )
            var say: (String) -> Void = { _ in }
            viewModel = RecorderViewModel(
                controller: controller, permissions: permissions,
                clock: ManualClock(), saveLocation: location, audioSource: source,
                installLocation: MockInstallLocationProviding(), defaults: defaults,
                notificationCenter: NotificationCenter(), driveNotifications: NotificationCenter(),
                pollClock: pollClock, lastRecordingStore: LastRecordingStore(defaults: defaults, files: files),
                announce: { say($0) }
            )
            say = { [weak self] in self?.spoken.append($0) }
            subscription = viewModel.$errorMessage.sink { [weak self] in if let text = $0 { self?.messages.append(text) } }
        }

        func remove() {
            capture.onStopCapture = nil
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }

        func start(_ format: AudioFormat) async throws -> URL {
            viewModel.setFormat(format)
            await viewModel.startRecording()
            try #require(viewModel.state == .recording, "\(viewModel.errorMessage ?? "")")
            return try #require(controller.recordingURL)
        }

        func play(_ level: Float = 0.25, frames: Int = 1_024, sampleRate: Double = 48_000) {
            #expect(capture.simulateAudioBuffer(SampleBufferFixtures.makePCMBuffer(
                channels: 2, frames: frames, sampleRate: sampleRate, interleaved: false
            ) { _, _ in level }))
        }

        /// A recording with sound, made before the empty one.
        func earlierTake() async throws -> RecordingDrag {
            _ = try await start(.wav)
            play()
            await viewModel.stopRecording()
            try #require(viewModel.state == .idle)
            return try #require(viewModel.recordingDrag)
        }

        func files() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        }

        /// `earlier` is the last recording: here, after a relaunch, and as a drag.
        func expectLastRecording(_ earlier: RecordingDrag?, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(viewModel.lastRecordingURL == earlier?.url, sourceLocation: sourceLocation)
            #expect(viewModel.recordingDrag == earlier, sourceLocation: sourceLocation)
            if let earlier {
                #expect(viewModel.lastRecordingURL != nil, sourceLocation: sourceLocation)
                #expect(RecordedFileView.pasteboardItem(for: earlier) != nil, sourceLocation: sourceLocation)
            }
            let relaunched = LastRecordingStore(defaults: defaults).load()
            #expect(relaunched?.url == earlier?.url, "after a relaunch", sourceLocation: sourceLocation)
            #expect(relaunched?.drag == earlier, "after a relaunch", sourceLocation: sourceLocation)
        }

        func offeredForRecovery() -> [String] {
            RecoveryScanner(saveLocation: MockSaveLocationProviding(directory: folder)).scan().map(\.displayName)
        }

        func teardownEnds() async {
            await waitUntil("the take to close") { viewModel.allowsProcessTermination }
        }
    }

    // MARK: - No sound at all

    @Test("Stop with no sound says so, removes the file and leaves the earlier recording the last one",
          arguments: AudioFormat.available)
    func noSound(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()

        let url = try await app.start(format)
        #expect(FileManager.default.fileExists(atPath: url.path), "no file to remove, so this proves nothing")
        await app.viewModel.stopRecording()

        #expect(app.messages == [Self.nothingCaptured])
        #expect(app.viewModel.showError)
        #expect(app.viewModel.recoverySuggestion == nil)
        #expect(app.viewModel.allowsProcessTermination)
        #expect(try app.files() == [earlier.url.lastPathComponent])
        #expect(app.offeredForRecovery().isEmpty)
        app.expectLastRecording(earlier)

        // And the next recording is an ordinary one.
        let next = try await app.start(format)
        app.play()
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        app.expectLastRecording(RecordingDrag(url: next))
    }

    @Test("With no earlier recording, an empty one leaves none", arguments: AudioFormat.available)
    func noSoundFirstTime(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        _ = try await app.start(format)
        await app.viewModel.stopRecording()
        #expect(app.messages == [Self.nothingCaptured])
        #expect(try app.files().isEmpty)
        app.expectLastRecording(nil)
    }

    @Test("The words are the ones FLAC already used")
    func words() {
        let flac = FLACEncoderError.noAudioWritten
        #expect(Self.nothingCaptured == "\(flac.errorDescription ?? ""). \(flac.recoverySuggestion ?? "").")
    }

    /// The take is just as empty, so that is still the news.
    @Test("Stop with no sound says so also when ending the capture fails", arguments: AudioFormat.available)
    func captureCannotStop(format: AudioFormat) async throws {
        struct CannotStop: Error {}
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        _ = try await app.start(format)
        app.capture.stopCaptureError = CannotStop()
        await app.viewModel.stopRecording()
        #expect(app.messages == [Self.nothingCaptured])
        #expect(app.viewModel.state == .error(.noAudioCaptured))
        #expect(app.controller.recordingURL == nil)
        #expect(try app.files() == [earlier.url.lastPathComponent])
        app.expectLastRecording(earlier)
    }

    /// The M4A encoder passes over a buffer it cannot convert, without an error.
    /// A count of what was offered to it would call this a recording.
    @Test("Buffers the encoder passed over are not sound")
    func bufferPassedOver() async throws {
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        _ = try await app.start(.m4a)
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: false
        ))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        buffer.frameLength = 512
        #expect(app.capture.simulateAudioBuffer(buffer))
        await app.viewModel.stopRecording()
        #expect(app.messages == [Self.nothingCaptured])
        #expect(try app.files() == [earlier.url.lastPathComponent])
        app.expectLastRecording(earlier)
    }

    // MARK: - Any sound at all

    @Test("One buffer is a recording, also when it is silent", arguments: AudioFormat.available, [Float(0.25), 0])
    func oneBuffer(format: AudioFormat, level: Float) async throws {
        let app = try App()
        defer { app.remove() }
        _ = try await app.earlierTake()
        let url = try await app.start(format)
        app.play(level, frames: 480)
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(app.messages.isEmpty)
        #expect(try AVAudioFile(forReading: url).length > 0)
        app.expectLastRecording(RecordingDrag(url: url))
    }

    @Test("Sound that arrives only while Stop is ending the capture is kept", arguments: AudioFormat.available)
    func lastMomentSound(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        let url = try await app.start(format)
        app.capture.onStopCapture = { [weak app] in app?.play(frames: 1) }
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(FileManager.default.fileExists(atPath: url.path))
        app.expectLastRecording(RecordingDrag(url: url))
    }

    // MARK: - In doubt, the file stays

    /// A buffer at another rate is refused by every real encoder.
    @Test("When the very first write fails, its message is shown and the file stays, but is not remembered",
          arguments: AudioFormat.available, [false, true])
    func firstWriteFails(format: AudioFormat, duringStop: Bool) async throws {
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        let url = try await app.start(format)
        if duringStop {
            app.capture.onStopCapture = { [weak app] in app?.play(sampleRate: 44_100) }
            await app.viewModel.stopRecording()
        } else {
            app.play(sampleRate: 44_100)
            await waitUntil("the failure to end the take") { app.viewModel.state != .recording }
        }
        await app.teardownEnds()

        #expect(app.messages == [RecorderError.nothingSaved("").message])
        #expect(FileManager.default.fileExists(atPath: url.path))
        app.expectLastRecording(earlier)
    }

    /// The view model usually hears of a failed write by itself first. When it
    /// does not, this is all it has to tell the two apart.
    @Test("A take whose only write failed is reported as empty, with the reason", arguments: AudioFormat.available)
    func reasonIsCarried(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        let url = app.folder.appendingPathComponent("take.\(format)")
        try app.recorder.startRecording(to: url, format: format)
        app.recorder.processAudioSample(SampleBufferFixtures.makePCMBuffer(
            channels: 2, frames: 64, sampleRate: 44_100, interleaved: false
        ) { _, _ in 0.25 })
        let error = await #expect(throws: NoAudioCaptured.self) { try await app.recorder.stopRecording() }
        #expect(error?.writeFailure != nil)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("A write that fails after some sound keeps the file and shows it", arguments: AudioFormat.available)
    func laterWriteFails(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        _ = try await app.earlierTake()
        let url = try await app.start(format)
        app.play()
        app.play(sampleRate: 44_100)
        await waitUntil("the failure to end the take") { app.viewModel.state != .recording }
        await app.teardownEnds()
        #expect(app.messages == [RecorderError.writeFailed("").message])
        #expect(app.viewModel.lastRecordingURL == url)
        #expect(LastRecordingStore(defaults: app.defaults).load()?.url == url)
        #expect(try AVAudioFile(forReading: url).length > 0)
    }

    private struct CannotClose: Error {}

    /// A real WAV whose close is reported as failed.
    final class UnclosableWAV: AudioFileEncoder {
        private let wav = WAVWriter()
        var createdFile: RecordingDrag? { wav.createdFile }
        func createFile(at url: URL, sampleRate: Double, channels: Int) throws {
            try wav.createFile(at: url, sampleRate: sampleRate, channels: channels)
        }
        func writeBuffer(_ buffer: AVAudioPCMBuffer) throws -> AVAudioFrameCount { try wav.writeBuffer(buffer) }
        func finalize() throws {
            try wav.finalize()
            throw CannotClose()
        }
    }

    @Test("An empty file that could not be closed stays, and is not remembered")
    func closeFails() async throws {
        var isFirst = true
        let app = try App { format in
            defer { isFirst = false }
            return isFirst ? try format.makeEncoder() : UnclosableWAV()
        }
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        let url = try await app.start(.wav)
        await app.viewModel.stopRecording()
        #expect(app.messages == [Self.nothingCaptured])
        #expect(FileManager.default.fileExists(atPath: url.path))
        app.expectLastRecording(earlier)
    }

    @Test("A file put in the take's place, and the take itself under its new name, both stay",
          arguments: AudioFormat.available)
    func replaced(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        let url = try await app.start(format)
        let renamed = app.folder.appendingPathComponent("renamed.\(format)")
        try FileManager.default.moveItem(at: url, to: renamed)
        let other = Data("somebody else's".utf8)
        try other.write(to: url)
        await app.viewModel.stopRecording()

        #expect(app.messages == [Self.nothingCaptured])
        #expect(try Data(contentsOf: url) == other)
        #expect(FileManager.default.fileExists(atPath: renamed.path))
        app.expectLastRecording(earlier)
    }

    /// Nothing in Home Rec does this. But the count is then wrong about what
    /// the file holds, whoever is to blame, and the file must win.
    @Test("A file that holds more than an empty one can is never removed", arguments: AudioFormat.available)
    func fileHoldsMore(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        let url = try await app.start(format)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seek(toOffset: 8_192)
        try handle.write(contentsOf: Data(repeating: 7, count: 4_096))
        try handle.close()
        await app.viewModel.stopRecording()
        #expect(app.messages == [Self.nothingCaptured])
        #expect(try Data(contentsOf: url).suffix(4_096) == Data(repeating: 7, count: 4_096))
    }

    // MARK: - Other ways to end

    @Test("A take whose capture failed before any sound keeps that message, and nothing else of it stays",
          arguments: AudioFormat.available)
    func captureFails(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        _ = try await app.start(format)
        app.capture.simulateStreamError("stream died")
        await app.teardownEnds()
        #expect(app.messages == [RecorderError.streamFailed("").message])
        #expect(app.viewModel.state == .error(.streamFailed("stream died")))
        #expect(try app.files() == [earlier.url.lastPathComponent])
        app.expectLastRecording(earlier)
    }

    @Test("A capture failure reported while an empty take is stopping is the message shown",
          arguments: AudioFormat.available)
    func captureFailsDuringStop(format: AudioFormat) async throws {
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        _ = try await app.start(format)
        app.capture.onStopCapture = { [weak app] in app?.capture.simulateStreamError("stream died") }
        await app.viewModel.stopRecording()
        #expect(app.messages == [RecorderError.streamFailed("").message])
        #expect(try app.files() == [earlier.url.lastPathComponent])
        app.expectLastRecording(earlier)
    }

    @Test("Record pressed while an empty failed take closes, and that one empty too, still leaves the earlier one")
    func retryAfterEmptyFailure() async throws {
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        _ = try await app.start(.wav)
        app.capture.simulateStreamError("stream died")
        await app.viewModel.startRecording()
        try #require(app.viewModel.state == .recording)
        await app.viewModel.stopRecording()
        #expect(app.messages.last == Self.nothingCaptured)
        #expect(try app.files() == [earlier.url.lastPathComponent])
        app.expectLastRecording(earlier)
    }

    @Test("Quit during a take with no sound waits for its file to go, and the earlier recording stays",
          arguments: AudioFormat.available, [false, true])
    func quit(format: AudioFormat, stopAlreadyPressed: Bool) async throws {
        let app = try App()
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        _ = try await app.start(format)
        let gate = Gate()
        defer { gate.release() }
        app.capture.onStopCapture = { await gate.wait() }
        let stop = stopAlreadyPressed ? Task { await app.viewModel.stopRecording() } : nil
        if stopAlreadyPressed { await waitUntil("the stop to be under way") { gate.isWaiting } }

        var filesAtReply: Set<String>?
        let coordinator = TerminationCoordinator(
            timeout: .seconds(60),
            isSafeToQuit: { app.viewModel.allowsProcessTermination },
            drain: { await app.viewModel.finishForTermination() },
            reply: { _ in filesAtReply = try? app.files() }
        )
        #expect(coordinator.shouldTerminate() == .terminateLater)
        await waitUntil("the capture to be stopping") { gate.isWaiting }
        #expect(filesAtReply == nil)
        gate.release()
        await waitUntil("the reply to macOS") { filesAtReply != nil }
        await stop?.value
        #expect(filesAtReply == [earlier.url.lastPathComponent])
        app.expectLastRecording(earlier)
    }

    /// BL-185: the close of an M4A can outlast the encoder's own wait.
    @Test("An empty M4A that is slow to close still says so after 30 s, and goes only once it has closed")
    func slowClose() async throws {
        let hold = M4AEncoderTests.HeldFinish()
        defer { hold.release() }
        let app = try App { format in
            format == .m4a ? M4AEncoder(finalizeWait: 0.1, deliverFinish: hold.hold) : try format.makeEncoder()
        }
        defer { app.remove() }
        let earlier = try await app.earlierTake()
        let url = try await app.start(.m4a)
        let stop = Task { await app.viewModel.stopRecording() }
        await waitUntil("the writer to reach its held finish") { hold.isHeld && app.pollClock.pendingWaits == 1 }
        // Answers once the encoder has given up waiting: from here on, only the
        // writer's own callback says that the file has closed.
        #expect(app.recorder.recording)
        app.pollClock.advance(by: RecorderViewModel.stillSavingDelay)
        await waitUntil("the user to be told") { app.viewModel.isStillSaving }
        await settle()
        #expect(app.viewModel.statusText == "Still saving…")
        #expect(app.controller.recordingURL == url)
        #expect(!app.viewModel.allowsProcessTermination)
        #expect(FileManager.default.fileExists(atPath: url.path), "removed before it had closed")
        #expect(app.messages.isEmpty)

        hold.release()
        await stop.value
        #expect(!app.viewModel.isStillSaving)
        #expect(app.messages == [Self.nothingCaptured])
        #expect(try app.files() == [earlier.url.lastPathComponent])
        app.expectLastRecording(earlier)
    }
}

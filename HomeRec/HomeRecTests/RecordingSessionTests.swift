import Testing
import Foundation
@testable import HomeRec

@MainActor
struct RecordingSessionTests {
    private struct InjectedFailure: Error {}

    /// Real interrupted bytes make a missing exclusion observable on disk.
    private func writeInterruptedWAV(at url: URL) throws {
        let live = url.deletingLastPathComponent().appendingPathComponent("fixture.wav")
        let writer = WAVWriter()
        defer {
            try? writer.finalize()
            try? FileManager.default.removeItem(at: live)
        }
        try writer.createFile(at: live, sampleRate: 48_000, channels: 2)
        let buffer = SampleBufferFixtures.makePCMBuffer(
            channels: 2, frames: 1_024, sampleRate: 48_000, interleaved: false
        ) { _, _ in 0.25 }
        try writer.writeBuffer(buffer)
        try FileManager.default.copyItem(at: live, to: url)
    }

    /// Only a header, as a take has before its first sound. Recovery lists it too.
    private func writeEmptyWAV(at url: URL) throws {
        let writer = WAVWriter()
        try writer.createFile(at: url, sampleRate: 48_000, channels: 2)
        try writer.finalize()
    }

    @MainActor
    private final class Fixture {
        let directory: URL
        let defaults: UserDefaults
        let defaultsName = "RecordingSessionTests.\(UUID().uuidString)"
        let capture = MockAudioCapturing()
        let writer = MockAudioFileWriting()
        let source = MockAudioSourceProviding()
        let permissions = MockPermissionProviding()
        let controller: RecordingController
        let recorder: RecorderViewModel
        let scanner: RecoveryScanner
        let recovery: RecoveryViewModel

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("session-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defaults = try #require(UserDefaults(suiteName: defaultsName))
            let location = MockSaveLocationProviding(directory: directory)
            controller = RecordingController(
                captureManager: capture, audioRecorder: writer,
                saveLocation: location, audioSource: source
            )
            recorder = RecorderViewModel(
                controller: controller, permissions: permissions,
                clock: ManualClock(), saveLocation: location, audioSource: source,
                installLocation: MockInstallLocationProviding(), defaults: defaults,
                notificationCenter: NotificationCenter()
            )
            scanner = RecoveryScanner(saveLocation: location)
            recovery = RecoveryViewModel(scanner: scanner, inProgressURL: recorder.recordingURLProvider)
        }

        func cleanup() {
            // Test hooks may capture the fixture; release them before teardown.
            writer.onStart = nil
            writer.onStop = nil
            capture.onSetup = nil
            capture.onStartCapture = nil
            capture.onStopCapture = nil
            capture.onCleanup = nil
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }

        func expectProtected(_ url: URL, state: RecordingState) {
            #expect(recorder.state == state)
            #expect(recorder.recordingDrag?.url == nil, "an unfinished recording must not be exported")
            #expect(controller.recordingURL == url)
            #expect(scanner.scan(excluding: nil).count == 1, "fixture must be recoverable without exclusion")
            recovery.refresh()
            #expect(recovery.recordings.isEmpty)
        }
    }

    @Test("A file swapped during capture startup never becomes draggable")
    func replacedBeforeCapture() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let gate = Gate()
        defer { gate.release() }
        f.writer.onStart = { try writeInterruptedWAV(at: $0) }
        f.capture.onSetup = { await gate.wait() }
        let start = Task { await f.recorder.startRecording() }
        await waitUntil("capture setup suspension") { gate.isWaiting }
        let url = try #require(f.controller.recordingURL)
        try FileManager.default.moveItem(at: url, to: f.directory.appendingPathComponent("original.wav"))
        try Data("replacement".utf8).write(to: url)
        gate.release()
        await start.value
        await f.recorder.stopRecording()
        #expect(f.recorder.state == .idle)
        #expect(f.recorder.recordingDrag == nil)
        #expect(f.recorder.lastRecordingURL == nil)
    }

    @Test("A failed start preserves replacements during setup or cleanup", arguments: [false, true])
    func preserveOtherTakeOnRollback(duringCleanup: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let gate = Gate()
        defer { gate.release() }
        f.writer.onStart = { try writeInterruptedWAV(at: $0) }
        if duringCleanup {
            f.capture.onCleanup = { await gate.wait() }
        } else {
            f.capture.onSetup = { await gate.wait() }
        }
        f.capture.setupError = InjectedFailure()
        let start = Task { await f.recorder.startRecording() }
        await waitUntil("failed start suspension") { gate.isWaiting }
        let url = try #require(f.controller.recordingURL)
        try FileManager.default.moveItem(at: url, to: f.directory.appendingPathComponent("original.wav"))
        try Data("replacement".utf8).write(to: url)
        gate.release()
        await start.value
        #expect(f.controller.recordingURL == nil)
        let remaining = try? Data(contentsOf: url)
        #expect(remaining == Data("replacement".utf8))
    }

    @Test("An encoder that fails before claiming a file cannot delete it")
    func unclaimedFileSurvivesFailedStart() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let other = Data("other take".utf8)
        var destination: URL?
        f.writer.onStart = { url in
            destination = url
            try other.write(to: url)
            throw InjectedFailure()
        }
        await f.recorder.startRecording()
        let url = try #require(destination)
        #expect(try Data(contentsOf: url) == other)
    }

    @Test("Ownership precedes file creation and covers both starting awaits", arguments: [false, true])
    func startingExcludesBeforeCapture(holdStartCapture: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let gate = Gate()
        defer { gate.release() }
        let previous = f.directory.appendingPathComponent("previous.wav")
        f.recorder.lastRecordingURL = previous
        f.writer.onStart = { url in
            #expect(f.controller.recordingURL == url, "ownership must precede the writer's first file creation")
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(f.recorder.lastRecordingURL == previous)
            try writeInterruptedWAV(at: url)
            f.expectProtected(url, state: .starting)
        }
        if holdStartCapture {
            f.capture.onStartCapture = { await gate.wait() }
        } else {
            f.capture.onSetup = { await gate.wait() }
        }

        let start = Task { await f.recorder.startRecording() }
        await waitUntil("capture start suspension") { gate.isWaiting }
        let url = try #require(f.controller.recordingURL)
        f.expectProtected(url, state: .starting)
        #expect(!f.capture.capturing)
        #expect(f.recorder.lastRecordingURL == previous)

        // A second caller cannot replace the session across a suspended start.
        await #expect(throws: RecordingControllerError.self) {
            _ = try await f.controller.startRecording(format: .wav)
        }
        #expect(f.writer.startCount == 1)
        #expect(f.controller.recordingURL == url)

        gate.release()
        await start.value
        f.expectProtected(url, state: .recording)
        await f.recorder.stopRecording()
        #expect(f.controller.recordingURL == nil)
        #expect(f.recorder.lastRecordingURL == url)
    }

    @Test("Stopping retains ownership through finalization and cleanup, even on error", arguments: [false, true])
    func stoppingRetainsUntilCleanup(finalizeFails: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let stopGate = Gate()
        let cleanupGate = Gate()
        defer { stopGate.release(); cleanupGate.release() }
        f.writer.onStart = { try writeInterruptedWAV(at: $0) }
        await f.recorder.startRecording()
        let url = try #require(f.controller.recordingURL)
        f.capture.onStopCapture = { await stopGate.wait() }
        f.capture.onCleanup = { await cleanupGate.wait() }
        f.writer.onStop = { f.expectProtected(url, state: .stopping) }
        if finalizeFails { f.writer.stopError = InjectedFailure() }

        let stop = Task { await f.recorder.stopRecording() }
        await waitUntil("stopCapture suspension") { stopGate.isWaiting }
        f.expectProtected(url, state: .stopping)
        stopGate.release()
        await waitUntil("capture cleanup suspension") { cleanupGate.isWaiting }
        #expect(f.writer.stopCount == 0, "the encoder closes after capture stops feeding it")
        f.expectProtected(url, state: .stopping)

        await #expect(throws: RecordingControllerError.self) {
            _ = try await f.controller.startRecording(format: .wav)
        }
        #expect(f.controller.recordingURL == url)
        cleanupGate.release()
        await stop.value
        #expect(f.controller.recordingURL == nil)
        #expect(f.recorder.recordingURLProvider() == nil)
        #expect(f.recorder.lastRecordingURL == url)
        if finalizeFails {
            #expect(f.recorder.recordingDrag?.url == nil)
            guard case .error = f.recorder.state else {
                Issue.record("expected the finalize error to reach the UI")
                return
            }
        } else {
            #expect(f.recorder.state == .idle)
            #expect(f.recorder.recordingDrag?.url == url)
        }
        f.recovery.refresh()
        #expect(f.recovery.recordings.count == 1, "a released file is eligible again")
    }

    @Test("A new take replaces the draggable one")
    func dragAvailabilityAfterStop() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.writer.onStart = { try writeInterruptedWAV(at: $0) }
        await f.recorder.startRecording()
        await f.recorder.stopRecording()
        let url = try #require(f.recorder.recordingDrag?.url)

        await f.recorder.startRecording()
        #expect(f.recorder.recordingDrag?.url == nil)
        await f.recorder.stopRecording()
        let nextURL = try #require(f.recorder.recordingDrag?.url)
        #expect(nextURL != url)
    }

    @Test("A start that fails keeps the previous take draggable")
    func failedStartKeepsDragURL() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.writer.onStart = { try writeInterruptedWAV(at: $0) }
        await f.recorder.startRecording()
        await f.recorder.stopRecording()
        let url = try #require(f.recorder.recordingDrag?.url)

        f.source.setSelectedSource(.mic(deviceUID: "scarlett-2i2"))
        f.permissions.micStatus = .denied
        await f.recorder.startRecording()

        #expect(f.recorder.state == .error(.microphoneDenied))
        #expect(f.recorder.lastRecordingURL == url)
        #expect(f.recorder.recordingDrag?.url == url)
    }

    @Test("Failed starts retain ownership until rollback finalization and cleanup finish",
          arguments: ["creation", "setup", "start"])
    func rollbackRetainsUntilCleanup(stage: String) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cleanupGate = Gate()
        defer { cleanupGate.release() }
        f.writer.onStart = { url in
            #expect(f.controller.recordingURL == url)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            // No sound in it: a file with sound would stay (BL-199).
            try writeEmptyWAV(at: url)
        }
        switch stage {
        case "creation": f.writer.startError = InjectedFailure()
        case "setup": f.capture.setupError = InjectedFailure()
        default: f.capture.startCaptureError = InjectedFailure()
        }
        f.writer.onStop = {
            guard let url = f.controller.recordingURL else {
                Issue.record("rollback released ownership before finalization")
                return
            }
            f.expectProtected(url, state: .starting)
        }
        f.capture.onCleanup = { await cleanupGate.wait() }

        let start = Task { await f.recorder.startRecording() }
        await waitUntil("failed-start cleanup suspension") { cleanupGate.isWaiting }
        let url = try #require(f.controller.recordingURL)
        #expect(f.writer.stopCount == 0)
        f.expectProtected(url, state: .starting)
        cleanupGate.release()
        await start.value
        #expect(f.controller.recordingURL == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        f.recovery.refresh()
        #expect(f.recovery.recordings.isEmpty)
    }

    @Test("Failure teardown keeps ownership even after capture stops")
    func failureTeardownRetainsUntilCleanup() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cleanupGate = Gate()
        defer { cleanupGate.release() }
        f.writer.onStart = { try writeInterruptedWAV(at: $0) }
        _ = try await f.controller.startRecording(format: .wav)
        let url = try #require(f.controller.recordingURL)
        f.writer.stopError = InjectedFailure()
        f.capture.onCleanup = { await cleanupGate.wait() }
        let finish = Task { try await f.controller.finalizeAfterFailure() }
        await waitUntil("failure teardown cleanup") { cleanupGate.isWaiting }
        #expect(!f.controller.isRecording)
        #expect(f.controller.recordingURL == url)
        f.recovery.refresh()
        #expect(f.recovery.recordings.isEmpty)
        cleanupGate.release()
        await #expect(throws: InjectedFailure.self) { try await finish.value }
        #expect(f.controller.recordingURL == nil)
    }

    @Test("Repair and trash refuse a row that became owned after scanning", arguments: [false, true])
    func staleRowsRecheckOwnership(trash: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let url = f.directory.appendingPathComponent("recording_reused.wav")
        let controller = FixedPathController(
            fileURL: url, captureManager: f.capture, audioRecorder: f.writer,
            saveLocation: MockSaveLocationProviding(directory: f.directory),
            audioSource: MockAudioSourceProviding()
        )
        let recovery = RecoveryViewModel(
            scanner: f.scanner,
            inProgressURL: {
                // Equivalent file URL with a different textual spelling.
                controller.recordingURL?.deletingLastPathComponent()
                    .appendingPathComponent("./\(url.lastPathComponent)")
            }
        )
        // The same recovery model scans an older take, then receives the stale
        // action after that path has become a new session's output.
        try writeInterruptedWAV(at: url)
        recovery.refresh()
        let stale = try #require(recovery.recordings.first)
        try FileManager.default.removeItem(at: url)
        f.writer.onStart = { try writeInterruptedWAV(at: $0) }
        _ = try await controller.startRecording(format: .wav)
        let before = try Data(contentsOf: url)
        if trash { recovery.moveToTrash(stale) } else { await recovery.recover(stale) }
        #expect(recovery.errorMessage != nil)
        #expect(recovery.recordings.isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try Data(contentsOf: url) == before, "a stale action modified an owned file")

        try await controller.stopRecording()
        recovery.refresh()
        #expect(recovery.recordings.count == 1, "refusal must not mark the file as handled")
        recovery.errorMessage = nil
        let current = try #require(recovery.recordings.first)
        await recovery.recover(current)
        #expect(recovery.errorMessage == nil)
        #expect(recovery.recordings.isEmpty)
        #expect(try WAVWriter.isUnfinalized(at: url) == false)
    }

    /// BL-170's ceiling is the likeliest way a user meets a draining teardown:
    /// the alert says the take saved complete, so pressing Record again is the
    /// obvious next move, and `finalizeAfterFailure` is still running when they do.
    @Test("A retry during failure teardown waits for it instead of blaming the user")
    func retryDuringTeardownWaitsForIt() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cleanupGate = Gate()
        defer { cleanupGate.release() }
        f.writer.onStart = { try writeInterruptedWAV(at: $0) }
        await f.recorder.startRecording()
        #expect(f.recorder.state == .recording)
        let first = try #require(f.controller.recordingURL)

        f.capture.onCleanup = { await cleanupGate.wait() }
        f.writer.emitWriteError(.sizeLimitReached)
        #expect(f.recorder.state == .error(.sizeLimitReached))
        await waitUntil("failure teardown cleanup") { cleanupGate.isWaiting }

        // The user presses Record for the next take, mid-teardown.
        let retry = Task { await f.recorder.startRecording() }
        await waitUntil("the retry to park in .starting") { f.recorder.state == .starting }
        #expect(f.controller.recordingURL == first, "the draining take still owns its file")

        cleanupGate.release()
        await retry.value

        #expect(f.recorder.state == .recording, "the retry must land once teardown finishes")
        let second = try #require(f.controller.recordingURL)
        #expect(second != first, "the new take must not reuse the finished file")
        #expect(
            f.recorder.errorMessage?.localizedCaseInsensitiveContains("audio is playing") != true,
            "a take still finalizing is not a missing-audio problem"
        )
        await f.recorder.stopRecording()
    }

    /// The refusal still has to read honestly if it is ever reached: the generic
    /// clause would send someone to check their speakers while Home Rec closed
    /// a file.
    @Test("A refused start names the real reason and offers the retry")
    func refusedStartReadsHonestly() {
        let error = RecorderError.stillFinishing
        #expect(error.message.localizedCaseInsensitiveContains("still finishing"))
        #expect(!error.message.localizedCaseInsensitiveContains("audio is playing"))
        #expect(error.recovery == .tryAgain)
    }

    /// `standardizedFileURL` resolves `.` and `..` but not symlinks, so the two
    /// sides of the ownership comparison agree only as long as they spell the
    /// save folder the same way. Today they do — `contentsOfDirectory` keeps the
    /// base URL it was given, and `SaveLocationManager` hands every instance the
    /// same plain path out of `UserDefaults`. Pinned because both of those are
    /// invisible: a move to security-scoped bookmarks would make the spellings
    /// diverge, and the comparison fails *open*, offering a live take for repair.
    @Test("A symlinked save folder does not defeat ownership")
    func symlinkedSaveFolderKeepsOwnership() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-link-\(UUID().uuidString)", isDirectory: true)
        let real = root.appendingPathComponent("real", isDirectory: true)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: root) }

        // One provider, as the app wires it: the save folder is the linked path.
        let location = MockSaveLocationProviding(directory: link)
        let capture = MockAudioCapturing()
        let writer = MockAudioFileWriting()
        let controller = FixedPathController(
            fileURL: link.appendingPathComponent("recording_live.wav"),
            captureManager: capture, audioRecorder: writer,
            saveLocation: location, audioSource: MockAudioSourceProviding()
        )
        let recovery = RecoveryViewModel(
            scanner: RecoveryScanner(saveLocation: location),
            inProgressURL: { controller.recordingURL }
        )
        writer.onStart = { try writeInterruptedWAV(at: $0) }
        defer { writer.onStart = nil }
        _ = try await controller.startRecording(format: .wav)
        let live = try #require(controller.recordingURL)

        recovery.refresh()
        #expect(recovery.recordings.isEmpty, "the scan must exclude the owned file under any spelling")
        if let offered = recovery.recordings.first {
            await recovery.recover(offered)
            #expect(recovery.errorMessage != nil, "repairing an owned file must be refused")
        }
        #expect(try WAVWriter.isUnfinalized(at: live), "an owned file was finalized behind the recorder")

        try await controller.stopRecording()
    }

    // MARK: - A finished take cannot reach the next one (BL-171c)

    /// The layers below report through sinks they were handed when the take
    /// started, and a report already on its way outlives the take: the recorder
    /// snapshots its handler at start and hops to the main actor to deliver.
    /// These call the sinks exactly as take A's layers hold them, after take B
    /// has begun.
    @Test("A late failure report from a finished take cannot stop the next one",
          arguments: ["write", "stream"])
    func lateFailureCannotStopNextTake(kind: String) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        await f.recorder.startRecording()
        #expect(f.recorder.state == .recording)
        let staleWrite = try #require(f.writer.onWriteError)
        let staleStream = try #require(f.capture.onStreamError)
        await f.recorder.stopRecording()
        #expect(f.recorder.state == .idle)

        await f.recorder.startRecording()
        #expect(f.recorder.state == .recording)
        let second = try #require(f.controller.recordingURL)

        if kind == "write" {
            staleWrite(.other("late, from the finished take"))
        } else {
            staleStream("late, from the finished take")
        }
        await settle()

        #expect(f.recorder.state == .recording, "a finished take's report stopped a healthy one")
        #expect(f.controller.recordingURL == second)
        #expect(f.writer.stopCount == 1, "only the first take's own stop may have finalized anything")
        await f.recorder.stopRecording()
    }

    @Test("A late waveform frame from a finished take is not drawn over the next one")
    func lateWaveformIsNotDrawn() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        await f.recorder.startRecording()
        let staleWaveform = try #require(f.writer.onWaveformData)
        await f.recorder.stopRecording()
        await f.recorder.startRecording()
        #expect(f.recorder.state == .recording)

        staleWaveform(Array(repeating: 1, count: 200))
        await settle()

        #expect(f.recorder.waveformSamples.allSatisfy { $0 == 0 })
        await f.recorder.stopRecording()
    }

    /// The other half of the filter: it must not swallow the take it belongs to.
    @Test("The current take's own reports still arrive")
    func currentTakeReportsArrive() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        await f.recorder.startRecording()
        await f.recorder.stopRecording()
        await f.recorder.startRecording()
        #expect(f.recorder.state == .recording)

        let currentWaveform = try #require(f.writer.onWaveformData)
        currentWaveform(Array(repeating: 1, count: 200))
        await waitUntil("the live take's waveform") { f.recorder.waveformSamples.contains(1) }

        f.capture.simulateStreamError("the live stream died")
        guard case .error(.streamFailed) = f.recorder.state else {
            Issue.record("expected .streamFailed, got \(f.recorder.state)")
            return
        }
        await waitUntil("the failed take to release its file") { f.controller.recordingURL == nil }
    }

    /// Pins a filename so a scan-then-own race does not depend on the clock.
    @MainActor
    private final class FixedPathController: RecordingController {
        let fileURL: URL

        init(fileURL: URL, captureManager: AudioCapturing, audioRecorder: AudioFileWriting,
             saveLocation: SaveLocationProviding, audioSource: AudioSourceProviding) {
            self.fileURL = fileURL
            super.init(captureManager: captureManager, audioRecorder: audioRecorder,
                       saveLocation: saveLocation, audioSource: audioSource)
        }

        override func generateFilePath(format: AudioFormat) -> URL { fileURL }
    }
}

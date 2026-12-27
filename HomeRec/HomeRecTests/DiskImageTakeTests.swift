//
//  DiskImageTakeTests.swift
//  HomeRecTests
//
//  A finished take must be recognised on every kind of drive people record
//  to, and another file at its path must not be (BL-192). Everything here
//  runs through the app's own recorder on a real volume.
//

import AVFoundation
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized, .enabled("hdiutil cannot run here, so no test volume can be mounted") {
    await DiskImage.isAvailable()
})
struct DiskImageTakeTests {

    private struct StartFailure: Error {}

    @MainActor
    private final class Finalized {
        var takes: [FinalizedTake] = []
    }

    /// The app from its view model down to the disk. Only the audio is fake.
    @MainActor
    private struct App {
        let viewModel: RecorderViewModel
        let capture = MockAudioCapturing()
        /// What the stems queue is told.
        let finalized = Finalized()

        init(savingTo folder: URL, remembering defaults: UserDefaults) {
            let location = MockSaveLocationProviding(directory: folder)
            let source = MockAudioSourceProviding()
            viewModel = RecorderViewModel(
                controller: RecordingController(
                    captureManager: capture, audioRecorder: AudioRecorder(),
                    saveLocation: location, audioSource: source
                ),
                permissions: MockPermissionProviding(.granted),
                clock: ManualClock(),
                saveLocation: location,
                audioSource: source,
                defaults: defaults,
                lastRecordingStore: LastRecordingStore(defaults: defaults)
            )
            viewModel.onTakeFinalized = { [finalized] in finalized.takes.append($0) }
        }

        func start(_ format: AudioFormat) async throws -> URL {
            viewModel.setFormat(format)
            await viewModel.startRecording()
            try #require(viewModel.state == .recording, "\(viewModel.errorMessage ?? "")")
            return try #require(viewModel.lastRecordingURL)
        }

        func play(buffers: Int = 40) {
            for _ in 0..<buffers {
                capture.simulateAudioBuffer(SampleBufferFixtures.makePCMBuffer(
                    channels: 2, frames: 1_024, interleaved: false
                ) { _, frame in Float(sin(Double(frame) * 0.1)) * 0.25 })
            }
        }
    }

    private func withDefaults(_ body: (UserDefaults) async throws -> Void) async throws {
        let name = "DiskImageTakeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    /// One volume per file system, for everything that depends on it: mounting
    /// takes a second or two. The rest of the suite covers APFS, which a
    /// Mac's temporary folder is on.
    @Test("A take is recognised, and nothing else is taken for it, on each kind of drive",
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus])
    func takes(on fileSystem: DiskImage.FileSystem) async throws {
        try await DiskImage.withVolume(fileSystem) { disk in
            try await withDefaults { defaults in
                let app = App(savingTo: disk.volume, remembering: defaults)
                for format in AudioFormat.available {
                    try await replacedWhileRecording(format, in: app, on: disk)
                    try await failedStarts(format, in: app, on: disk)
                }
                try discardsLateBytes(on: disk)
                try knownWhileItGrows(on: disk)
                let recovered = try recoverTake(on: disk)
                RecoveredRecordingsStore(defaults: defaults).save(recovered)
                for format in AudioFormat.available {
                    try await finishedTake(format, in: app, remembering: defaults)
                }
                let queued = try #require(app.finalized.takes.last?.file, "stems were told of no file")

                // The app still remembers the take, and must not keep the drive busy.
                let drag = try #require(app.viewModel.recordingDrag)
                try await disk.eject()
                #expect(!drag.canStartDrag())
                #expect(throws: Never.self) { try JSONEncoder().encode(queued) }
                try await disk.attach()
                #expect(drag.canStartDrag(), "not recognised once the drive came back")
                #expect(LastRecordingStore(defaults: defaults).load()?.drag == drag)
                #expect(RecoveredRecordingsStore(defaults: defaults).load() == recovered)

                // Another file at the path, though, is not the take.
                try FileManager.default.moveItem(at: drag.url, to: disk.volume.appendingPathComponent("mine"))
                try Data(repeating: 1, count: 4_096).write(to: drag.url)
                #expect(!drag.canStartDrag())
                #expect(!queued.isSameFile(as: try #require(FileIdentity(atPath: drag.url.path))))
                #expect(LastRecordingStore(defaults: defaults).load() == nil)
            }
        }
    }

    private func finishedTake(_ format: AudioFormat, in app: App, remembering defaults: UserDefaults) async throws {
        let url = try await app.start(format)
        app.play()
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(app.viewModel.lastRecordingURL == url, "\(format): the row went away")
        guard let drag = app.viewModel.recordingDrag else {
            Issue.record("\(format): nothing to drag")
            return
        }
        let finalized = try #require(app.finalized.takes.last, "\(format): stems were not told")
        #expect(finalized.url == url)
        let identity = try #require(FileIdentity(atPath: url.path))
        #expect(finalized.file?.isSameFile(as: identity) == true, "\(format): stems would skip it")
        #expect(!isOpen(url), "\(format): still open, so the drive cannot be ejected")
        #expect(RecordedFileView.pasteboardItem(for: drag) != nil, "\(format): the drag was refused")
        #expect(await RecordingDetails.read(url, matching: drag) != nil, "\(format): no tooltip")
        #expect(LastRecordingStore(defaults: defaults).load()?.drag == drag, "\(format): forgotten")
    }

    /// The take is renamed while recording, and an unrelated file put in its place.
    private func replacedWhileRecording(_ format: AudioFormat, in app: App, on disk: DiskImage) async throws {
        let other = Data("somebody else's".utf8)
        let url = try await app.start(format)
        app.play()
        try FileManager.default.moveItem(at: url, to: disk.volume.appendingPathComponent("renamed.\(format)"))
        try other.write(to: url)
        let told = app.finalized.takes.count
        await app.viewModel.stopRecording()
        #expect(app.finalized.takes.count == told, "\(format): stems were given another file")
        #expect(app.viewModel.lastRecordingURL == nil, "\(format): offered another file")
        #expect(app.viewModel.recordingDrag == nil)
        #expect(try Data(contentsOf: url) == other)
    }

    private func failedStarts(_ format: AudioFormat, in app: App, on disk: DiskImage) async throws {
        let files = FileManager.default
        app.capture.startCaptureError = StartFailure()
        defer {
            app.capture.startCaptureError = nil
            app.capture.onStartCapture = nil
        }
        let before = try contents(of: disk)
        app.viewModel.setFormat(format)
        await app.viewModel.startRecording()
        #expect(try contents(of: disk) == before, "\(format): a failed start left its file")

        // The same failure, with the path taken over first. Made at once, so
        // on FAT32 both files carry the same creation time.
        for other in [Data(), Data("somebody else's".utf8)] {
            var taken: URL?
            app.capture.onStartCapture = {
                guard let name = try? contents(of: disk).subtracting(before).first else { return }
                let path = disk.volume.appendingPathComponent(name)
                try? files.removeItem(at: path)
                if files.createFile(atPath: path.path, contents: other) { taken = path }
            }
            await app.viewModel.startRecording()
            let path = try #require(taken, "\(format): the path was never taken over")
            #expect(try Data(contentsOf: path) == other, "\(format): deleted another file")
            try files.removeItem(at: path)
        }
    }

    /// A start that fails before any byte lands must still know its file if the
    /// first bytes, and with them a new file number, arrive afterwards.
    private func discardsLateBytes(on disk: DiskImage) throws {
        let url = disk.volume.appendingPathComponent("late.m4a")
        let handle = try WAVWriter.createOutput(url)
        let drag = try #require(RecordingDrag(createdAt: url))
        drag.fileDidClose()
        try handle.write(contentsOf: Data("late".utf8))
        try handle.close()
        drag.discardUnfinishedFile()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// The first bytes give the file another number. It is still the take.
    private func knownWhileItGrows(on disk: DiskImage) throws {
        let url = disk.volume.appendingPathComponent("grows.wav")
        let handle = try WAVWriter.createOutput(url)
        let drag = try #require(RecordingDrag(createdAt: url, descriptor: handle.fileDescriptor))
        try handle.write(contentsOf: Data("first".utf8))
        try handle.synchronize()
        #expect(drag.isSameFile(as: try #require(FileIdentity(atPath: url.path))))
        try handle.close()
        drag.discardUnfinishedFile()
    }

    /// Recovers what a crash leaves: a WAV whose header was never completed.
    private func recoverTake(on disk: DiskImage) throws -> [String: FileIdentity] {
        let live = disk.volume.appendingPathComponent("live.wav")
        let crashed = disk.volume.appendingPathComponent("recording_crashed.wav")
        let writer = WAVWriter()
        try writer.createFile(at: live, sampleRate: 48_000, channels: 2)
        try writer.writeBuffer(SampleBufferFixtures.makePCMBuffer(
            channels: 2, frames: 1_024, interleaved: false
        ) { _, _ in 0.25 })
        try FileManager.default.copyItem(at: live, to: crashed)
        try writer.finalize()

        let scanner = RecoveryScanner(saveLocation: MockSaveLocationProviding(directory: disk.volume))
        let found = try #require(scanner.scan(excluding: nil).first { $0.displayName == crashed.lastPathComponent })
        let repaired = try WAVWriter.repair(at: crashed, expectedIdentity: found.identity)
        return [crashed.path: try #require(repaired, "the repaired file was not recognised")]
    }

    /// Whether this process still has the file open.
    private func isOpen(_ url: URL) -> Bool {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return (0..<getdtablesize()).contains { descriptor in
            fcntl(descriptor, F_GETPATH, &path) == 0
                && String(cString: path).hasSuffix("/\(url.lastPathComponent)")
        }
    }

    private func contents(of disk: DiskImage) throws -> Set<String> {
        // macOS adds its own hidden files, such as .fseventsd, when it likes.
        Set(try FileManager.default.contentsOfDirectory(atPath: disk.volume.path).filter { !$0.hasPrefix(".") })
    }
}

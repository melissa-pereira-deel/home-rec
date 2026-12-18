import Foundation
import AppKit
import Testing
@testable import HomeRec

@MainActor
struct RecordedFileViewTests {
    @Test("A real encoded file exports a native URL and AppKit provides legacy filenames",
          arguments: AudioFormat.available)
    func exportsFileURL(format: AudioFormat) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording café \(UUID().uuidString).\(format.fileExtension)")
        defer { try? FileManager.default.removeItem(at: url) }
        let encoder = try format.makeEncoder()
        try encoder.createFile(at: url, sampleRate: 48_000, channels: 2)
        let original = RecordingDrag(url: url)
        for _ in 0..<12 {
            try encoder.writeBuffer(SampleBufferFixtures.makePCMBuffer(
                channels: 2, frames: 1_024, sampleRate: 48_000, interleaved: false
            ) { _, frame in Float(sin(Double(frame) * 0.1)) * 0.25 })
        }
        try encoder.finalize()

        let drag = try #require(original)
        let metadata = await RecordingDetails.read(url, matching: drag)
        let details = try #require(metadata)
        let duration = try #require(details.duration)
        #expect(abs(duration - 0.256) < 0.1)
        let bytes = try Data(contentsOf: url).count
        #expect(details.bytes == Int64(bytes))

        let item = try #require(RecordedFileView.pasteboardItem(for: drag))
        #expect(item.types == [.fileURL])
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("RecordedFileViewTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        #expect(pasteboard.writeObjects([item]))
        let representation = try #require(pasteboard.string(forType: .fileURL))
        #expect(URL(string: representation) == url)
        let legacy = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        #expect(pasteboard.propertyList(forType: legacy) as? [String] == [url.path])
    }

    @Test("Replacing a take with another file, a directory or a symlink cannot export it")
    func rejectSubstitutions() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let url = folder.appendingPathComponent("take.wav")
        let moved = folder.appendingPathComponent("moved.wav")
        try Data("take".utf8).write(to: url)
        let drag = try #require(RecordingDrag(url: url))
        #expect(RecordedFileView.pasteboardItem(for: drag) != nil)
        try fm.moveItem(at: url, to: moved)
        #expect(RecordedFileView.pasteboardItem(for: drag) == nil)
        try Data("fake".utf8).write(to: url)
        #expect(RecordedFileView.pasteboardItem(for: drag) == nil)
        try fm.removeItem(at: url)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        #expect(RecordingDrag(url: url) == nil)
        #expect(RecordedFileView.pasteboardItem(for: drag) == nil)
        try fm.removeItem(at: url)
        try fm.createSymbolicLink(at: url, withDestinationURL: moved)
        #expect(RecordingDrag(url: url) == nil)
        #expect(RecordedFileView.pasteboardItem(for: drag) == nil)
    }

    @Test("Only a click inside the Finder button reveals the file")
    func clickOrDrag() throws {
        let view = RecordedFileDragView(frame: NSRect(x: 0, y: 0, width: 120, height: 32))
        var reveals = 0
        view.reveal = { reveals += 1 }
        func mouse(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: 16), modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1
            ))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, x: 12))
        view.mouseDragged(with: try mouse(.leftMouseDragged, x: 14))
        view.mouseUp(with: try mouse(.leftMouseUp, x: 14))
        #expect(reveals == 1)

        // A non-exportable drag still consumes the gesture, even if released inside.
        view.mouseDown(with: try mouse(.leftMouseDown, x: 12))
        view.mouseDragged(with: try mouse(.leftMouseDragged, x: 15))
        view.mouseUp(with: try mouse(.leftMouseUp, x: 12))
        view.mouseDown(with: try mouse(.leftMouseDown, x: 12))
        view.mouseUp(with: try mouse(.leftMouseUp, x: 135))
        #expect(reveals == 1)
    }

    @Test("Tooltip duration handles long recordings and unavailable metadata")
    func durationSummary() {
        let hour = RecordingDetails(duration: 3601.25, bytes: 42)
        #expect(hour.summary.contains("60:01"))
        let invalid = RecordingDetails(duration: .nan, bytes: 42)
        #expect(invalid.summary == RecordingDetails(duration: nil, bytes: 42).summary)
    }

    @Test("The destination for the next take never retargets the completed file")
    func distinctDestinations() async throws {
        let directory = FileManager.default.temporaryDirectory
        let file = directory.appendingPathComponent(UUID().uuidString + ".wav")
        try Data("take".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let controller = MockRecordingControlling()
        controller.fileURL = file
        let location = MockSaveLocationProviding(directory: directory)
        let model = RecorderViewModel(
            controller: controller, permissions: MockPermissionProviding(.granted),
            clock: ManualClock(), saveLocation: location, audioSource: MockAudioSourceProviding(),
            installLocation: MockInstallLocationProviding(), notificationCenter: NotificationCenter()
        )
        #expect(model.showsRecordingControls)
        #expect(model.lastRecordingURL == nil)
        await model.startRecording()
        #expect(!model.showsRecordingControls)
        await model.stopRecording()
        model.resetSaveLocation()
        #expect(model.showsRecordingControls)
        #expect(model.saveLocationName == "Desktop")
        #expect(model.lastRecordingURL == file)
        #expect(model.recordingDrag?.url == file)
    }
}

import Foundation
import AppKit
import SwiftUI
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

    @Test("Standard names and the 36-character boundary fit both surfaces", arguments: [false, true])
    func nameLimits(compact: Bool) {
        let label = RecordingFilename(compact: compact)
        #expect(label.maxWidth == (compact ? 236 : 260))
        #expect(label.font.pointSize == (compact ? 10.5 : 11.5))
        let standard = "recording_2026-12-18_15-09-54.wav"
        #expect(label.displayName(standard) == standard)
        let exact = String(repeating: "i", count: 32) + ".wav"
        #expect(label.displayName(exact) == exact)
        let truncated = label.displayName("i" + exact)
        #expect(truncated.count == 36)
        #expect(truncated.contains("…"))
        #expect(truncated.hasSuffix(".wav"))
    }

    @Test("Keep the time, extension and collision suffix visible", arguments: [false, true])
    func filenameSuffix(compact: Bool) {
        let label = RecordingFilename(compact: compact)
        let name = "Studio rehearsal mix_2026-12-18_15-09-54.wav"
        #expect(label.displayName(name) == "Studio rehearsal mix…15-09-54.wav")
        for ext in ["wav", "flac", "m4a"] {
            let tail = "15-09-54 (2)." + ext
            let display = label.displayName("recording_2026-12-18_" + tail)
            #expect(display.hasSuffix("…" + tail))
            #expect(display.count <= 36)
        }
    }

    @Test("Fit wide names early and keep graphemes intact", arguments: [false, true])
    func wideCharacters(compact: Bool) {
        let label = RecordingFilename(compact: compact)
        for unit in ["W", "🎙️", "👩🏽‍🎤"] {
            let original = String(repeating: unit, count: 31) + ".wav"
            let display = label.displayName(original)
            #expect(display.contains("…"))
            #expect(display.hasSuffix(".wav"))
            #expect(display.allSatisfy { String($0) == unit || "….wav".contains($0) })
            let width = (display as NSString).size(withAttributes: [.font: label.font]).width
            #expect(width <= label.maxWidth)
        }
    }

    @Test("Only draggable filenames show a hand, closing on press and reopening on release")
    func filenameClick() throws {
        let view = RecordedFileDragView(frame: NSRect(x: 0, y: 0, width: 120, height: 28))
        var ended = false
        view.didEndDrag = { ended = true }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: 16), modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1
            ))
        }
        #expect(view.dragCursor == nil)
        view.mouseDown(with: try mouse(.leftMouseDown, 10))
        #expect(view.dragCursor == nil)
        view.mouseUp(with: try mouse(.leftMouseUp, 10))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try Data("take".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        view.drag = RecordingDrag(url: url)
        #expect(view.dragCursor == NSCursor.openHand)
        view.mouseDown(with: try mouse(.leftMouseDown, 10))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 12))
        #expect(view.dragCursor == NSCursor.closedHand)
        view.mouseUp(with: try mouse(.leftMouseUp, 12))
        #expect(view.dragCursor == NSCursor.openHand)
        view.mouseDown(with: try mouse(.leftMouseDown, 10))
        view.drag = nil
        #expect(view.dragCursor == nil)
        #expect(!ended)
    }

    @Test("Tooltip duration handles long recordings and unavailable metadata")
    func durationSummary() {
        let hour = RecordingDetails(duration: 3601.25, bytes: 42)
        let size = ByteCountFormatter.string(fromByteCount: 42, countStyle: .file)
        #expect(hour.summary == "60:01  ·  " + size)
        #expect(RecordingDetails(duration: .nan, bytes: 42).summary == size)
        #expect(RecordingDetails(duration: nil, bytes: 42).summary == size)
    }

    @Test("Permission recovery leaves room for the header when a recording is restored")
    func restoredFileHeight() {
        let model = RecorderViewModel(
            controller: MockRecordingControlling(), permissions: MockPermissionProviding(.denied),
            clock: ManualClock(), audioSource: MockAudioSourceProviding(),
            installLocation: MockInstallLocationProviding(), notificationCenter: NotificationCenter()
        )
        let url = URL(fileURLWithPath: "/tmp/last.wav")
        model.lastRecordingURL = url
        let controls = NSHostingView(rootView: RecordingControls(compact: false)
            .environmentObject(model).frame(width: 370))
        let file = NSHostingView(rootView: RecordedFileView(
            url: url, drag: nil, compact: false, reveal: {}
        ))
        #expect(model.showsRecordingControls)
        #expect(controls.fittingSize.height == file.fittingSize.height)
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

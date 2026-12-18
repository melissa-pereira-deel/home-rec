import Foundation
import AppKit
import Testing
@testable import HomeRec

@MainActor
struct RecordedFileViewTests {
    @Test("A real encoded file exports a native URL and AppKit provides legacy filenames",
          arguments: AudioFormat.available)
    func exportsFileURL(format: AudioFormat) throws {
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
}

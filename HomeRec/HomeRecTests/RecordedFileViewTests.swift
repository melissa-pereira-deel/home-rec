import Foundation
import AppKit
import Testing
@testable import HomeRec

@MainActor
struct RecordedFileViewTests {
    @Test("The drag exports native file URLs and legacy filenames", arguments: ["wav", "flac", "m4a"])
    func exportsFileURL(fileExtension: String) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording café take 1.\(fileExtension)")
        let item = RecordedFileView.pasteboardItem(for: url)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("RecordedFileViewTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        #expect(pasteboard.writeObjects([item]))
        let representation = try #require(pasteboard.string(forType: .fileURL))
        #expect(URL(string: representation) == url)
        #expect(pasteboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] == [url.path])
    }
}

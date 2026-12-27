//
//  StemsStatusLineFinderTests.swift
//  HomeRecTests
//
//  Show in Finder with stems: what Finder is asked to select. Finder itself is
//  never asked.
//

import AppKit
import ObjectiveC
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsStatusLineFinderTests {

    /// What Finder is asked to select while `body` runs. The one AppKit method
    /// is replaced for that long and put back. `body` can't suspend, so nothing
    /// else on the main actor ever finds it replaced.
    private func selection(during body: () -> Void) throws -> [[URL]] {
        let method = try #require(class_getInstanceMethod(
            NSWorkspace.self, #selector(NSWorkspace.activateFileViewerSelecting(_:))))
        var asked: [[URL]] = []
        let replacement: @convention(block) (AnyObject, NSArray) -> Void = { _, urls in
            asked.append(urls as? [URL] ?? [])
        }
        let implementation = imp_implementationWithBlock(replacement)
        let original = method_setImplementation(method, implementation)
        defer {
            method_setImplementation(method, original)
            imp_removeBlock(implementation)
        }
        body()
        return asked
    }

    private func paths(_ urls: [[URL]]) -> [[String]] { urls.map { $0.map { StemPath.canonical($0) } } }

    @Test("Show in Finder selects the recording and its stems folder, on both surfaces",
          arguments: StemsSurface.allCases)
    func selectsBoth(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let take = try await rig.showTake()
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        let button = try #require(shown.showInFinder)
        // Before they are finished there is only the recording.
        #expect(paths(try selection { button.press() }) == [[take.path]])

        let folder = try await rig.finishStems(makingFolder: true)
        await shown.update()
        let sameButton = try #require(shown.showInFinder)
        #expect(paths(try selection { sameButton.press() }) == [[take.path, folder.path]])
        #expect(rig.recorder.lastRecordingURL == take)
    }

    @Test("A stems folder that was moved, deleted or replaced by a file leaves the recording alone, without an error",
          arguments: [false, true])
    func folderIsGone(replacedByAFile: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let take = try await rig.showTake()
        let folder = try await rig.finishStems(makingFolder: true)
        try FileManager.default.removeItem(at: folder)
        if replacedByAFile { try Data("not stems".utf8).write(to: folder) }
        #expect(rig.status.savedFolder != nil)

        #expect(paths(try selection { rig.recorder.revealInFinder(with: rig.status.savedFolder) }) == [[take.path]])
        #expect(rig.recorder.lastRecordingURL == take)
        #expect(!rig.recorder.showError)
    }

    @Test("A recording that has gone still takes its row away, and its stems folder is not opened instead")
    func recordingIsGone() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let take = try await rig.showTake()
        let folder = try await rig.finishStems(makingFolder: true)
        try FileManager.default.removeItem(at: take)
        #expect(try selection { rig.recorder.revealInFinder(with: folder) }.isEmpty)
        #expect(rig.recorder.lastRecordingURL == nil)
    }

    /// Recorded in this launch, so the recorder knows which file it was.
    @Test("A recording replaced by another file takes its row away too")
    func recordingIsReplaced() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let url = try rig.harness.makeTakeFile("take.wav")
        rig.controller.fileURL = url
        await rig.recorder.startRecording()
        await rig.recorder.stopRecording()
        #expect(paths(try selection { rig.recorder.revealInFinder() }) == [[url.path]])

        let folder = rig.harness.saveDirectory.appendingPathComponent("take stems", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: rig.harness.saveDirectory.appendingPathComponent("moved.wav"))
        try Data("another".utf8).write(to: url)
        #expect(try selection { rig.recorder.revealInFinder(with: folder) }.isEmpty)
        #expect(rig.recorder.lastRecordingURL == nil)
    }

    @Test("Dragging the filename still copies the recording alone")
    func dragIsTheRecordingAlone() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let url = try rig.harness.makeTakeFile("take.wav")
        rig.controller.fileURL = url
        await rig.recorder.startRecording()
        await rig.recorder.stopRecording()
        let drag = try #require(rig.recorder.recordingDrag)

        let shown = await UnseenSurface(.window, rig, stems: rig.status)
        defer { shown.close() }
        rig.queue.takeDidFinalize(rig.harness.take(at: url))
        await rig.queue.waitUntilSettled()
        await shown.update()
        let job = try #require(rig.queue.jobs.first)
        let folder = rig.harness.saveDirectory.appendingPathComponent("take stems", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await rig.finish(try #require(rig.queue.beginAttempt(jobID: job.id)), with: .done(folder: folder))
        await shown.update()
        #expect(rig.status.savedFolder != nil)

        func sources(in view: NSView) -> [RecordedFileDragView] {
            (view as? RecordedFileDragView).map { [$0] } ?? view.subviews.flatMap(sources)
        }
        let views = sources(in: shown.hosting)
        #expect(views.map(\.drag) == [drag])
        #expect(RecordedFileView.pasteboardItem(for: drag)?.string(forType: .fileURL) == url.absoluteString)
    }
}

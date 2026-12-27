//
//  StemPathTests.swift
//  HomeRecTests
//
//  Paths are spelled from their characters alone. Whether the disk was asked
//  shows in the answer: Foundation's own tidying gives a different one for a
//  file that exists than for one that doesn't.
//

import Foundation
import Testing
@testable import HomeRec

@MainActor
struct StemPathTests {

    struct Row: Sendable, CustomTestStringConvertible {
        let path: String
        let expected: String
        var testDescription: String { path }
    }

    nonisolated static let rows: [Row] = [
        .init(path: "/Users/me/Desktop/a b.wav", expected: "/Users/me/Desktop/a b.wav"),
        .init(path: "/Users/me//Desktop/./a.wav/", expected: "/Users/me/Desktop/a.wav"),
        .init(path: "/private/var/folders/x", expected: "/var/folders/x"),
        .init(path: "/private/tmp", expected: "/tmp"),
        .init(path: "/tmp/a.wav", expected: "/tmp/a.wav"),
        // Not a link on any Mac, so the two are different places.
        .init(path: "/private/me/a.wav", expected: "/private/me/a.wav"),
        .init(path: "/private", expected: "/private"),
        .init(path: "/Volumes/private/tmp/a", expected: "/Volumes/private/tmp/a"),
        // Only the disk knows where this leads.
        .init(path: "/Users/link/../a.wav", expected: "/Users/link/../a.wav"),
        .init(path: "/", expected: "/"),
        .init(path: "/Users/me/\u{301}a.wav", expected: "/Users/me/\u{301}a.wav"),
    ]

    @Test("One spelling per path", arguments: rows)
    func canonical(_ row: Row) {
        #expect(StemPath.canonical(row.path) == row.expected)
        #expect(StemPath.canonical(row.expected) == row.expected)
        #expect(StemPath.canonical(URL(fileURLWithPath: row.path, isDirectory: false)) == row.expected)
    }

    @Test("A take is hooked, found and laid out under one path, whether or not its file is there")
    func nothingAsksTheDisk() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        #expect(h.root.path.hasPrefix("/var/"))
        let file = h.saveDirectory.appendingPathComponent("recording_a.wav", isDirectory: false)
        let linked = URL(fileURLWithPath: "/private" + file.path, isDirectory: false)
        #expect(linked.standardizedFileURL.path == linked.path, "the disk was asked, and the file isn't there")

        // Not loaded, so nothing but the hook itself has looked at the take.
        let queue = h.makeQueue()
        let made = RecordingDrag(url: try h.makeTakeFile())
        queue.takeDidFinalize(h.take(at: linked, file: made))
        #expect(queue.jobs.map(\.takePath) == [file.path])
        #expect(queue.status(for: linked) == .queued)
        #expect(queue.status(for: file) == .queued)

        let layout = try StemLayout.plan(forMix: linked, stems: StemKind.standardSet, format: .wav)
        #expect(layout.mixURL == file)
        queue.cancel(mix: linked)
        #expect(queue.jobs.isEmpty)
        await queue.waitUntilSettled()
    }
}

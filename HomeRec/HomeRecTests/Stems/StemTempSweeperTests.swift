//
//  StemTempSweeperTests.swift
//  HomeRecTests
//
//  The sweep runs in folders the user owns, so these tests are mostly about
//  what it must NOT remove.
//

import Testing
import Foundation
@testable import HomeRec

struct StemTempSweeperTests {

    private typealias Fixtures = StemLayoutFixtures

    /// Far enough ahead that every folder made by a test counts as idle.
    private let later = Date().addingTimeInterval(StemTempSweeper.defaultMinimumIdle + 3_600)

    private func makeOrphan(in directory: URL, id: UUID = UUID()) throws -> URL {
        let url = directory.appendingPathComponent(".homerec-stems-\(id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 128).write(to: url.appendingPathComponent("recording_x - vocals.wav"))
        return url
    }

    private func setModificationDate(_ date: Date, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @Test func removesOnlyExactPatternDirectoriesAndLeavesEveryLookalike() throws {
        let directory = try Fixtures.makeDirectory("sweep")
        defer { Fixtures.remove(directory) }
        let orphan = try makeOrphan(in: directory)
        let active = try makeOrphan(in: directory)

        let uuid = UUID().uuidString
        let keptFolders = [
            ".homerec-stems-notauuid",
            ".homerec-stems-\(uuid)-mine",
            ".homerec-stems-\(UUID().uuidString.lowercased())",
            ".homerec-repair-\(UUID().uuidString)",
            "recording_x stems",
            "recording_x stems (1)",
            "homerec-stems-\(UUID().uuidString)",
        ]
        for name in keptFolders {
            try Fixtures.makeForeignFolder(at: directory.appendingPathComponent(name))
        }
        // A regular file with an exact temporary-folder name.
        try Data("a file".utf8).write(to: directory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)"))
        // A link with an exact name, pointing at a folder of the user's.
        let target = directory.appendingPathComponent("Linked target", isDirectory: true)
        try Fixtures.makeForeignFolder(at: target)
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)"), withDestinationURL: target
        )
        // Not swept: inside a subfolder, not directly in a swept folder.
        let nested = try makeOrphan(in: directory.appendingPathComponent("recording_x stems"))

        let before = Fixtures.snapshot(of: directory)
        let removed = StemTempSweeper.sweep(in: [directory], excluding: [active], now: later)

        #expect(removed.map(\.lastPathComponent) == [orphan.lastPathComponent])
        var expected = before
        for key in before.keys where key.hasPrefix("/" + orphan.lastPathComponent) { expected[key] = nil }
        #expect(Fixtures.snapshot(of: directory) == expected)
        #expect(FileManager.default.fileExists(atPath: active.path))
        #expect(FileManager.default.fileExists(atPath: nested.path))
    }

    @Test func theFolderAJobIsHoldingForCommitIsNeverRemoved() throws {
        let directory = try Fixtures.makeDirectory("sweep-held")
        defer { Fixtures.remove(directory) }
        let held = try makeOrphan(in: directory)
        // Long finished, so idle by any measure.
        try setModificationDate(.distantPast, of: held.appendingPathComponent("recording_x - vocals.wav"))
        try setModificationDate(.distantPast, of: held)

        // Spelled differently from the listing: through /var rather than /private/var.
        let spelledOtherwise = URL(fileURLWithPath: held.path.replacingOccurrences(of: "/private/var/", with: "/var/"))
        #expect(held.path.hasPrefix("/private/var/"))
        #expect(spelledOtherwise.path != held.path)

        #expect(StemTempSweeper.sweep(in: [directory], excluding: [spelledOtherwise], now: later).isEmpty)
        #expect(FileManager.default.fileExists(atPath: held.path))
    }

    @Test func aRecentlyTouchedFolderIsKeptUntilItHasBeenIdleLongEnough() throws {
        let directory = try Fixtures.makeDirectory("sweep-idle")
        defer { Fixtures.remove(directory) }
        let orphan = try makeOrphan(in: directory)

        #expect(StemTempSweeper.sweep(in: [directory], excluding: []).isEmpty)
        #expect(FileManager.default.fileExists(atPath: orphan.path))

        #expect(StemTempSweeper.sweep(in: [directory], excluding: [], now: later).map(\.path) == [orphan.path])
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }

    /// A writer appends to its files, which does not touch the folder's own
    /// date. The files' dates count.
    @Test func aFileStillBeingWrittenKeepsItsFolder() throws {
        let directory = try Fixtures.makeDirectory("sweep-writing")
        defer { Fixtures.remove(directory) }
        let orphan = try makeOrphan(in: directory)
        let now = Date()
        try setModificationDate(now.addingTimeInterval(-3_600), of: orphan)
        try setModificationDate(now.addingTimeInterval(-5), of: orphan.appendingPathComponent("recording_x - vocals.wav"))

        #expect(StemTempSweeper.sweep(in: [directory], excluding: [], now: now).isEmpty)
        #expect(FileManager.default.fileExists(atPath: orphan.path))

        try setModificationDate(now.addingTimeInterval(-3_600), of: orphan.appendingPathComponent("recording_x - vocals.wav"))
        try setModificationDate(now.addingTimeInterval(-3_600), of: orphan)
        #expect(StemTempSweeper.sweep(in: [directory], excluding: [], now: now).map(\.path) == [orphan.path])
    }

    /// Named one by one, with Stems off: the same rules, and nothing beside
    /// them is even listed.
    @Test func listedFoldersAreRemovedByTheSameRulesAndTheirNeighboursAreNot() throws {
        let directory = try Fixtures.makeDirectory("sweep-listed")
        defer { Fixtures.remove(directory) }
        let listed = try makeOrphan(in: directory)
        let neighbour = try makeOrphan(in: directory)
        let held = try makeOrphan(in: directory)
        let users = directory.appendingPathComponent("My stems", isDirectory: true)
        try Fixtures.makeForeignFolder(at: users)
        let link = directory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: users)
        let gone = directory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)", isDirectory: true)

        #expect(StemTempSweeper.sweep(listed: [listed], excluding: []).isEmpty, "not idle long enough")
        let removed = StemTempSweeper.sweep(listed: [listed, held, users, link, gone], excluding: [held], now: later)

        #expect(removed == [listed])
        #expect(!FileManager.default.fileExists(atPath: listed.path))
        for kept in [neighbour, held, users, link] {
            #expect(FileManager.default.fileExists(atPath: kept.path), "\(kept.lastPathComponent)")
        }
    }

    @Test func sweepsEveryGivenFolderAndSkipsMissingOnes() throws {
        let first = try Fixtures.makeDirectory("sweep-a")
        let second = try Fixtures.makeDirectory("sweep-b")
        defer { Fixtures.remove(first); Fixtures.remove(second) }
        let a = try makeOrphan(in: first)
        let b = try makeOrphan(in: second)
        let missing = first.appendingPathComponent("gone", isDirectory: true)

        let removed = StemTempSweeper.sweep(in: [missing, first, second, first], excluding: [], now: later)

        #expect(Set(removed.map(\.path)) == [a.path, b.path])
        #expect(Fixtures.allNames(in: first).isEmpty)
        #expect(Fixtures.allNames(in: second).isEmpty)
    }
}

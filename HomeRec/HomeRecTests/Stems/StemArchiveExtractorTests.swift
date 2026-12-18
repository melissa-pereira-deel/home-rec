//
//  StemArchiveExtractorTests.swift
//  HomeRecTests
//
//  The installer's archive extractor against archives built to attack it:
//  every hostile entry is refused with its own error, before anything is
//  written for it, and a failed extraction leaves no staging directory behind.
//  The hostile archives are written by `StemFixtures.TestArchive` because
//  AppleArchive's own decoder refuses some of them first, which would hide a
//  missing check here.
//

import Foundation
import Testing
@testable import HomeRec

struct StemArchiveExtractorTests {

    typealias Entry = StemFixtures.TestArchive.Entry
    typealias Failure = StemFixtures.ExtractionError

    private let package = Entry(path: "model.mlpackage", type: "D")
    private let manifest = Entry(path: "model.mlpackage/Manifest.json", type: "F", data: Data("{}".utf8))

    /// Extracts `entries` into `<work>/staging` and returns the error, with
    /// `work` for checks on what was (not) written.
    private func failure(_ entries: [Entry], maxEntryBytes: Int = 1 << 20, maxTotalBytes: Int = 4 << 20,
                         maxEntries: Int = 256, blockBytes: UInt64 = 4 << 20,
                         check: (URL) -> Void = { _ in }) throws -> Failure? {
        let work = try StemFixtures.makeTemporaryDirectory("extract")
        defer { try? FileManager.default.removeItem(at: work) }
        let archive = work.appendingPathComponent("test.aar")
        try StemFixtures.TestArchive.write(entries, to: archive, blockBytes: blockBytes)
        let staging = work.appendingPathComponent("staging")
        defer { check(work) }
        do {
            _ = try StemFixtures.extract(archive, into: staging, maxEntryBytes: maxEntryBytes,
                                         maxTotalBytes: maxTotalBytes, maxEntries: maxEntries)
            return nil
        } catch let error as Failure {
            // A failed extraction never leaves a half-written staging folder.
            #expect(!FileManager.default.fileExists(atPath: staging.path))
            return error
        }
    }

    @Test func theCommittedTraversalFixtureIsRefusedByThePathCheck() throws {
        let work = try StemFixtures.makeTemporaryDirectory("traversal")
        defer { try? FileManager.default.removeItem(at: work) }
        let staging = work.appendingPathComponent("staging")

        #expect(throws: Failure.unsafePath("../escape.txt")) {
            _ = try StemFixtures.extract(try StemFixtures.url(of: "standin-traversal.aar"), into: staging)
        }
        #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("escape.txt").path))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    @Test(arguments: ["../escape.txt", "model.mlpackage/../../escape.txt", "/tmp/homerec-escape.txt",
                      "model.mlpackage/./Manifest.json", "model.mlpackage//Manifest.json", ""])
    func unsafePathsAreRefused(path: String) throws {
        let entries = [package, Entry(path: path, type: "F", data: Data("x".utf8))]
        let error = try failure(entries) { work in
            #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("escape.txt").path))
        }
        #expect(error == .unsafePath(path))
        #expect(!FileManager.default.fileExists(atPath: "/tmp/homerec-escape.txt"))
    }

    /// The component check sees `..` followed by a NUL and passes it; the
    /// file system would see `..`.
    @Test(arguments: ["model.mlpackage/..\0x", "model.mlpackage/a\nb", "model.mlpackage/\u{FFFD}"])
    func pathsThatAreNotPrintableAreRefused(path: String) throws {
        #expect(try failure([package, Entry(path: path, type: "F", data: Data("x".utf8))]) == .unsafePath(path))
    }

    @Test(arguments: ["model.mlpackage/Manifest.json", "model.mlpackage/MANIFEST.JSON"])
    func aSecondEntryForTheSameFileIsRefusedAndNeverOverwrites(path: String) throws {
        let second = Entry(path: path, type: "F", data: Data("replaced".utf8))
        #expect(try failure([package, manifest, second]) == .duplicateEntry(path))
    }

    @Test func twoUnicodeSpellingsOfOneNameAreADuplicate() throws {
        let composed = Entry(path: "model.mlpackage/caf\u{E9}", type: "F", data: Data("a".utf8))
        let decomposed = Entry(path: "model.mlpackage/cafe\u{301}", type: "F", data: Data("b".utf8))
        #expect(try failure([package, composed, decomposed]) == .duplicateEntry(decomposed.path))
    }

    @Test func aDirectoryListedTwiceOrOverAFileIsRefused() throws {
        #expect(try failure([package, package]) == .duplicateEntry("model.mlpackage"))
        let over = Entry(path: "model.mlpackage/manifest.json", type: "D")
        #expect(try failure([package, manifest, over]) == .duplicateEntry("model.mlpackage/manifest.json"))
    }

    @Test(arguments: ["B", "C", "P", "S", "M", "W"])
    func devicesPipesAndOtherTypesAreNeverCreated(type: String) throws {
        let entry = Entry(path: "model.mlpackage/node", type: Character(type))
        #expect(try failure([package, entry]) == .unsupportedEntry("model.mlpackage/node"))
    }

    @Test func moreEntriesThanTheCapAreRefused() throws {
        let files = (0..<5).map { Entry(path: "model.mlpackage/f\($0)", type: "F", data: Data()) }
        #expect(try failure([package] + files, maxEntries: 5) == .tooManyEntries)
        #expect(try failure([package] + files, maxEntries: 6) == nil)
    }

    @Test(arguments: [.max, 1 << 40, (64 << 20) + 1, 0] as [UInt64])
    func aHostileBlockSizeIsRefusedBeforeDecompression(blockBytes: UInt64) throws {
        #expect(try failure([package, manifest], blockBytes: blockBytes) == .malformed)
    }

    @Test func bytesThatAreNotAnArchiveAreUnreadable() throws {
        let work = try StemFixtures.makeTemporaryDirectory("garbage")
        defer { try? FileManager.default.removeItem(at: work) }
        let archive = work.appendingPathComponent("garbage.aar")
        for bytes in [Data(), Data("pbz".utf8), Data(repeating: 0x41, count: 4096)] {
            try bytes.write(to: archive)
            #expect(throws: Failure.unreadable) {
                _ = try StemFixtures.extract(archive, into: work.appendingPathComponent("staging"))
            }
        }
    }

    /// How a take that starts mid-extraction gets the disk back.
    @Test(arguments: [0, 1, 3])
    func anInterruptedExtractionStopsThereAndLeavesNothing(answersBeforeStop: Int) throws {
        let work = try StemFixtures.makeTemporaryDirectory("interrupt")
        defer { try? FileManager.default.removeItem(at: work) }
        let staging = work.appendingPathComponent("staging")
        var answers = 0
        #expect(throws: Failure.interrupted) {
            _ = try StemArchiveExtractor.extract(
                StemFixtures.url(of: "standin-identity.aar"), into: staging,
                limits: .init(maxEntryBytes: 1 << 20, maxTotalBytes: 4 << 20),
                shouldContinue: { answers += 1; return answers <= answersBeforeStop })
        }
        #expect(answers == answersBeforeStop + 1, "asked again after being told to stop")
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    @Test func aSymlinkIsNeverCreated() throws {
        let entries = [package, Entry(path: "model.mlpackage/link", type: "L", link: "/tmp"),
                       Entry(path: "model.mlpackage/link/escape.txt", type: "F", data: Data("x".utf8))]
        #expect(try failure(entries) == .unsupportedEntry("model.mlpackage/link"))
    }

    @Test func aHardLinkIsNeverCreated() throws {
        let entries = [package, manifest, Entry(path: "model.mlpackage/copy", type: "H",
                                                link: "model.mlpackage/Manifest.json")]
        #expect(try failure(entries) == .unsupportedEntry("model.mlpackage/copy"))
    }

    @Test func oneOversizedEntryIsRefusedBeforeItIsRead() throws {
        let big = Entry(path: "model.mlpackage/weight.bin", type: "F", data: Data(count: 2048))
        #expect(try failure([package, big], maxEntryBytes: 1024) == .entryTooLarge("model.mlpackage/weight.bin"))
    }

    @Test func entriesThatTogetherExceedTheTotalAreRefused() throws {
        let entries = [package] + (0..<3).map {
            Entry(path: "model.mlpackage/part\($0)", type: "F", data: Data(count: 600))
        }
        #expect(try failure(entries, maxEntryBytes: 1024, maxTotalBytes: 1500) == .totalTooLarge)
    }

    @Test func aHostileSixtyFourBitSizeNeitherTrapsNorAllocates() throws {
        let hostile = Entry(path: "model.mlpackage/weight.bin", type: "F", declaredSize: .max)
        #expect(try failure([package, hostile], maxEntryBytes: .max, maxTotalBytes: .max) == .entryTooLarge("model.mlpackage/weight.bin"))
        #expect(try failure([package, hostile]) == .entryTooLarge("model.mlpackage/weight.bin"))
    }

    @Test func aStreamThatEndsInsideAnEntryIsTruncated() throws {
        var short = Entry(path: "model.mlpackage/weight.bin", type: "F", declaredSize: 100)
        short.data = nil
        #expect(try failure([package, short]) == .truncated)
    }

    @Test func anExistingStagingDirectoryIsLeftAlone() throws {
        let work = try StemFixtures.makeTemporaryDirectory("existing")
        defer { try? FileManager.default.removeItem(at: work) }
        let keep = work.appendingPathComponent("keep.txt")
        try Data("mine".utf8).write(to: keep)

        #expect(throws: Failure.stagingExists) {
            _ = try StemFixtures.extract(try StemFixtures.url(of: "standin-identity.aar"), into: work)
        }
        #expect(FileManager.default.fileExists(atPath: keep.path))
    }

    @Test func aGoodArchiveExtractsToItsPackage() throws {
        let work = try StemFixtures.makeTemporaryDirectory("good")
        defer { try? FileManager.default.removeItem(at: work) }

        let package = try StemFixtures.extract(try StemFixtures.url(of: "standin-identity.aar"),
                                               into: work.appendingPathComponent("staging"))

        #expect(package.lastPathComponent == "model.mlpackage")
        for file in ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel"] {
            #expect(FileManager.default.fileExists(atPath: package.appendingPathComponent(file).path), "\(file)")
        }
    }
}

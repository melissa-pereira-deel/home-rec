//
//  StemArchiveExtractorTests.swift
//  HomeRecTests
//
//  The model-archive extractor in `StemFixtures` is meant to be lifted into
//  the installer, so it is tested as production code: every hostile entry is
//  refused with its own error, before anything is written for it, and a
//  failed extraction leaves no staging directory behind. The hostile archives
//  are written by `StemFixtures.TestArchive` because AppleArchive's own
//  decoder refuses some of them first, which would hide a missing check here.
//

import Foundation
import Testing

struct StemArchiveExtractorTests {

    typealias Entry = StemFixtures.TestArchive.Entry
    typealias Failure = StemFixtures.ExtractionError

    private let package = Entry(path: "model.mlpackage", type: "D")
    private let manifest = Entry(path: "model.mlpackage/Manifest.json", type: "F", data: Data("{}".utf8))

    /// Extracts `entries` into `<work>/staging` and returns the error, with
    /// `work` for checks on what was (not) written.
    private func failure(_ entries: [Entry], maxEntryBytes: Int = 1 << 20, maxTotalBytes: Int = 4 << 20,
                         check: (URL) -> Void = { _ in }) throws -> Failure? {
        let work = try StemFixtures.makeTemporaryDirectory("extract")
        defer { try? FileManager.default.removeItem(at: work) }
        let archive = work.appendingPathComponent("test.aar")
        try StemFixtures.TestArchive.write(entries, to: archive)
        let staging = work.appendingPathComponent("staging")
        defer { check(work) }
        do {
            _ = try StemFixtures.extract(archive, into: staging, maxEntryBytes: maxEntryBytes,
                                         maxTotalBytes: maxTotalBytes)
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

//
//  StemFixtureManifestTests.swift
//  HomeRecTests
//
//  The fixture policy for `Fixtures/Stems/` (05 §2, ruling #9), checked rather
//  than trusted: every file is listed in `MANIFEST.sha256` with its hash, the
//  folder holds nothing else and nothing model-shaped that Xcode would
//  compile, it stays inside its size budget, and the traversal fixture really
//  does carry the entry it exists to carry. A fixture regenerated without its
//  manifest, or edited by hand, fails here.
//

import CryptoKit
import Foundation
import Testing

struct StemFixtureManifestTests {

    private func manifest() throws -> [String: String] {
        let text = try String(contentsOf: StemFixtures.url(of: "MANIFEST.sha256"), encoding: .utf8)
        var entries: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            #expect(parts.count == 2, "malformed line: \(line)")
            if parts.count == 2 { entries[String(parts[1])] = String(parts[0]) }
        }
        return entries
    }

    private func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    @Test func everyFixtureMatchesItsManifestHash() throws {
        let entries = try manifest()
        #expect(entries.count == 8)
        for (name, digest) in entries.sorted(by: { $0.key < $1.key }) {
            #expect(try sha256(StemFixtures.url(of: name)) == digest, "\(name)")
        }
    }

    /// Checked on the copies bundled into the test target, which are exactly
    /// the folder's files (synchronized group). Reading the source tree
    /// instead would make the test host touch the developer's folders.
    @Test func theBundleHoldsOnlyListedArchivesWithinBudget() throws {
        let entries = try manifest()
        let bundle = Bundle(for: BundleToken.self)
        let archives = bundle.urls(forResourcesWithExtension: "aar", subdirectory: nil) ?? []
        #expect(Set(archives.map(\.lastPathComponent)) == Set(entries.keys))
        // `.aar` only: a package or compiled model here would be built into the target.
        for ext in ["mlpackage", "mlmodel", "mlmodelc"] {
            #expect((bundle.urls(forResourcesWithExtension: ext, subdirectory: nil) ?? []).isEmpty, "\(ext)")
        }

        var total = try Data(contentsOf: StemFixtures.url(of: "MANIFEST.sha256")).count
        for archive in archives {
            let size = try Data(contentsOf: archive).count
            #expect(size <= 1_600_000, "\(archive.lastPathComponent) is \(size) B")
            total += size
        }
        #expect(total <= 4_000_000, "folder is \(total) B")
    }

    private final class BundleToken {}

    /// Reads the archive's entry paths straight from its bytes: a `pbze`
    /// container of stored blocks around `AA01` entries, as the generator
    /// writes it. AppleArchive's own decoder refuses the entry, so it can't be
    /// used to show the entry is there.
    @Test func theTraversalFixtureCarriesAnEscapingEntry() throws {
        let bytes = [UInt8](try Data(contentsOf: StemFixtures.url(of: "standin-traversal.aar")))
        func bigEndian(_ at: Int) -> Int {
            var value = 0
            for byte in bytes[at..<(at + 8)] { value = value << 8 | Int(byte) }
            return value
        }
        func littleEndian(_ slice: ArraySlice<UInt8>) -> Int {
            var value = 0
            for byte in slice.reversed() { value = value << 8 | Int(byte) }
            return value
        }

        #expect(Array(bytes[0..<4]) == Array("pbze".utf8))
        var payload: [UInt8] = []
        var cursor = 12
        while cursor < bytes.count {
            let raw = bigEndian(cursor), stored = bigEndian(cursor + 8)
            #expect(raw == stored, "the generator writes stored blocks only")
            payload += bytes[(cursor + 16)..<(cursor + 16 + stored)]
            cursor += 16 + stored
        }

        var paths: [String] = []
        var entry = 0
        while entry < payload.count {
            #expect(Array(payload[entry..<(entry + 4)]) == Array("AA01".utf8))
            let headerSize = littleEndian(payload[(entry + 4)..<(entry + 6)])
            var field = entry + 6
            var dataSize = 0
            while field < entry + headerSize {
                let key = String(decoding: payload[field..<(field + 3)], as: UTF8.self)
                let type = payload[field + 3]
                field += 4
                switch (key, type) {
                case ("TYP", UInt8(ascii: "1")): field += 1
                case ("MOD", UInt8(ascii: "2")): field += 2
                case ("PAT", UInt8(ascii: "P")):
                    let length = littleEndian(payload[field..<(field + 2)])
                    paths.append(String(decoding: payload[(field + 2)..<(field + 2 + length)], as: UTF8.self))
                    field += 2 + length
                case ("DAT", UInt8(ascii: "A")):
                    dataSize = littleEndian(payload[field..<(field + 2)])
                    field += 2
                case ("DAT", UInt8(ascii: "B")):
                    dataSize = littleEndian(payload[field..<(field + 4)])
                    field += 4
                default:
                    Issue.record("unexpected field \(key)")
                    return
                }
            }
            entry += headerSize + dataSize
        }

        #expect(paths.contains("../escape.txt"))
        #expect(paths.contains("model.mlpackage/Manifest.json"))
    }

    @Test func theTraversalFixtureIsRefusedAndWritesNothingOutside() throws {
        let work = try StemFixtures.makeTemporaryDirectory("traversal")
        defer { try? FileManager.default.removeItem(at: work) }
        let staging = work.appendingPathComponent("staging", isDirectory: true)

        #expect(throws: (any Error).self) {
            _ = try StemFixtures.extract(try StemFixtures.url(of: "standin-traversal.aar"), into: staging)
        }
        #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("escape.txt").path))
    }
}

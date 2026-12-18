//
//  StemCommitTests.swift
//  HomeRecTests
//
//  The temporary folder, the commit (one exclusive rename), collisions, the
//  "already done" check and discard, all on real temporary directories.
//

import Testing
import Foundation
import AVFoundation
import Darwin
@testable import HomeRec

struct StemCommitTests {

    private typealias Fixtures = StemLayoutFixtures

    /// A save folder holding one finalized take.
    private struct Scene {
        let directory: URL
        let mix: URL
        let layout: StemLayout

        init(_ label: String, mixName: String = "recording_2026-12-17_10-00-00.wav", format: AudioFormat = .wav) async throws {
            directory = try Fixtures.makeDirectory(label)
            mix = directory.appendingPathComponent(mixName)
            try await Fixtures.writeFinalized(format, to: mix)
            layout = try StemLayout.plan(forMix: mix, stems: StemKind.standardSet, format: format)
        }

        /// The layout's files, written completely in its temporary folder.
        func prepare(_ layout: StemLayout? = nil, bufferCount: Int = 8) throws -> PreparedStems {
            let layout = layout ?? self.layout
            let writer = try LayoutDrivenStemWriter(layout: layout)
            for index in 0..<bufferCount {
                let block = Fixtures.buffer(index)
                let channels = (0..<Fixtures.channels).map { channel in
                    Array(UnsafeBufferPointer(start: block.floatChannelData![channel], count: Int(block.frameLength)))
                }
                let samples = Dictionary(uniqueKeysWithValues: layout.stems.map { ($0, channels) })
                try writer.write(try #require(StemBlock(
                    startFrame: Int64(index * Fixtures.framesPerBuffer),
                    sampleRate: Fixtures.sampleRate, samples: samples
                )))
            }
            try writer.finalize()
            return PreparedStems(verifiedLayout: layout)
        }

        var framesPerPreparedStem: Int64 { Int64(8 * Fixtures.framesPerBuffer) }

        func folder(_ suffix: Int) -> URL { layout.folderURL(collisionSuffix: suffix) }

        func remove() { Fixtures.remove(directory) }
    }

    // MARK: - Temporary folder

    @Test func theTemporaryFolderIsCreatedHiddenBesideTheMixAndNothingElse() async throws {
        let scene = try await Scene("create")
        defer { scene.remove() }
        let before = Fixtures.allNames(in: scene.directory)

        try scene.layout.createTemporaryDirectory()

        #expect(Fixtures.allNames(in: scene.directory) == before.union([scene.layout.temporaryDirectory.lastPathComponent]))
        #expect(Fixtures.visibleNames(in: scene.directory) == ["recording_2026-12-17_10-00-00.wav"])
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: scene.layout.temporaryDirectory.path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
    }

    @Test func creatingTheTemporaryFolderIsExclusive() async throws {
        let scene = try await Scene("exclusive")
        defer { scene.remove() }
        try scene.layout.createTemporaryDirectory()
        let marker = scene.layout.temporaryDirectory.appendingPathComponent("already here")
        try Data("x".utf8).write(to: marker)
        let before = Fixtures.snapshot(of: scene.directory)

        #expect(throws: StemLayoutError.temporaryDirectoryUnavailable) { try scene.layout.createTemporaryDirectory() }
        #expect(Fixtures.snapshot(of: scene.directory) == before)
    }

    @Test func aMissingOrReadOnlyParentRefusesTheTemporaryFolder() async throws {
        let scene = try await Scene("readonly")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scene.directory.path)
            scene.remove()
        }
        let gone = try StemLayout.plan(
            forMix: scene.directory.appendingPathComponent("missing/take.wav"),
            stems: StemKind.standardSet, format: .wav
        )
        #expect(throws: StemLayoutError.temporaryDirectoryUnavailable) { try gone.createTemporaryDirectory() }

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: scene.directory.path)
        let before = Fixtures.allNames(in: scene.directory)
        #expect(throws: StemLayoutError.temporaryDirectoryUnavailable) { try scene.layout.createTemporaryDirectory() }
        #expect(Fixtures.allNames(in: scene.directory) == before)
    }

    // MARK: - Commit

    /// The destination appears complete or not at all: the commit is exactly
    /// one rename, the destination does not exist up to that call, and right
    /// after it holds every stem. Nothing else in the save folder changes.
    @Test func commitIsOneRenameAndTheFolderAppearsWhole() async throws {
        let scene = try await Scene("single-rename")
        defer { scene.remove() }
        let prepared = try scene.prepare()
        let visibleBefore = Fixtures.visibleNames(in: scene.directory)
        let expectedFiles = Set(scene.layout.stems.map(scene.layout.fileName(for:)))
        var calls: [(URL, URL)] = []
        var fallbackCalls = 0

        let committed = try StemLayout.commit(
            prepared,
            rename: { source, destination in
                calls.append((source, destination))
                #expect(!FileManager.default.fileExists(atPath: destination.path), "visible before the rename")
                #expect(Fixtures.visibleNames(in: scene.directory) == visibleBefore)
                let result = StemLayout.renameRefusingExisting(source, destination)
                #expect(Fixtures.visibleNames(in: destination) == expectedFiles, "incomplete right after the rename")
                return result
            },
            fallbackMove: { _, _ in fallbackCalls += 1; return EIO }
        )

        #expect(calls.count == 1)
        #expect(calls.first?.0 == scene.layout.temporaryDirectory)
        #expect(calls.first?.1 == scene.folder(0))
        #expect(fallbackCalls == 0)
        #expect(committed == scene.folder(0))
        #expect(Fixtures.visibleNames(in: scene.directory) == visibleBefore.union(["recording_2026-12-17_10-00-00 stems"]))
        #expect(!FileManager.default.fileExists(atPath: scene.layout.temporaryDirectory.path))
        #expect(Fixtures.visibleNames(in: committed) == expectedFiles)
        for stem in scene.layout.stems {
            let file = try AVAudioFile(forReading: committed.appendingPathComponent(scene.layout.fileName(for: stem)))
            #expect(file.length == scene.framesPerPreparedStem)
        }
    }

    @Test func anExistingForeignFolderIsSkippedAndLeftByteForByte() async throws {
        let scene = try await Scene("foreign")
        defer { scene.remove() }
        try Fixtures.makeForeignFolder(at: scene.folder(0))
        let foreign = Fixtures.snapshot(of: scene.folder(0))
        let prepared = try scene.prepare()

        let committed = try StemLayout.commit(prepared)

        // The returned URL is the only record of where the stems went.
        #expect(committed == scene.folder(1))
        #expect(committed.lastPathComponent == "recording_2026-12-17_10-00-00 stems (1)")
        #expect(Fixtures.snapshot(of: scene.folder(0)) == foreign)
        #expect(Fixtures.visibleNames(in: committed).count == 4)
    }

    struct Intruder: Sendable, CustomTestStringConvertible {
        let label: String
        let make: @Sendable (URL) throws -> Void
        var testDescription: String { label }
    }

    static let intruders: [Intruder] = [
        Intruder(label: "a folder with a file") { try StemLayoutFixtures.makeForeignFolder(at: $0) },
        Intruder(label: "an empty folder") { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false) },
        Intruder(label: "a regular file") { try Data("not a folder".utf8).write(to: $0) },
    ]

    /// A destination that appears between any earlier look and the rename
    /// itself: the exclusive rename refuses it (`EEXIST`) instead of replacing
    /// it, and the commit takes the next name.
    @Test(arguments: intruders)
    func aDestinationCreatedJustBeforeTheRenameIsNeverReplaced(_ intruder: Intruder) async throws {
        let scene = try await Scene("race")
        defer { scene.remove() }
        let prepared = try scene.prepare()
        var intruded: [String: String]?
        var attempts = 0

        let committed = try StemLayout.commit(
            prepared,
            rename: { source, destination in
                attempts += 1
                if intruded == nil {
                    try? intruder.make(destination)
                    intruded = Fixtures.snapshot(of: destination)
                }
                return StemLayout.renameRefusingExisting(source, destination)
            },
            fallbackMove: StemLayout.moveRefusingExisting
        )

        #expect(attempts == 2)
        #expect(committed == scene.folder(1))
        #expect(Fixtures.snapshot(of: scene.folder(0)) == intruded)
        #expect(Fixtures.visibleNames(in: committed).count == 4)
    }

    /// On a volume without `RENAME_EXCL`, the fallback also refuses an
    /// existing destination.
    @Test(arguments: intruders)
    func theFallbackForVolumesWithoutExclusiveRenameAlsoRefusesToReplace(_ intruder: Intruder) async throws {
        let scene = try await Scene("enotsup")
        defer { scene.remove() }
        try intruder.make(scene.folder(0))
        let foreign = Fixtures.snapshot(of: scene.folder(0))
        let prepared = try scene.prepare()
        var exclusiveAttempts = 0

        let committed = try StemLayout.commit(
            prepared,
            rename: { _, _ in exclusiveAttempts += 1; return ENOTSUP },
            fallbackMove: StemLayout.moveRefusingExisting
        )

        #expect(exclusiveAttempts == 2)
        #expect(committed == scene.folder(1))
        #expect(Fixtures.snapshot(of: scene.folder(0)) == foreign)
        #expect(Fixtures.visibleNames(in: committed).count == 4)
        #expect(!FileManager.default.fileExists(atPath: scene.layout.temporaryDirectory.path))
    }

    @Test func whenEveryNameIsTakenNothingMovesAndTheStemsStayPrepared() async throws {
        let scene = try await Scene("full")
        defer { scene.remove() }
        for suffix in 0...StemLayout.maximumCollisionSuffix {
            try FileManager.default.createDirectory(at: scene.folder(suffix), withIntermediateDirectories: false)
        }
        let prepared = try scene.prepare()
        let before = Fixtures.snapshot(of: scene.directory)

        #expect(throws: StemLayoutError.noFreeFolderName) { try StemLayout.commit(prepared) }
        #expect(Fixtures.snapshot(of: scene.directory) == before)
    }

    @Test func anyOtherRenameFailureStopsAtOnceAndKeepsTheTemporaryFolder() async throws {
        let scene = try await Scene("eacces")
        defer { scene.remove() }
        let prepared = try scene.prepare()
        let before = Fixtures.snapshot(of: scene.directory)
        var attempts = 0

        #expect(throws: StemLayoutError.commitFailed(errno: EACCES)) {
            try StemLayout.commit(prepared, rename: { _, _ in attempts += 1; return EACCES }, fallbackMove: { _, _ in EIO })
        }
        #expect(attempts == 1)
        #expect(Fixtures.snapshot(of: scene.directory) == before)
    }

    @Test func aMissingTemporaryFolderFailsWithoutCreatingAnything() async throws {
        let scene = try await Scene("missing")
        defer { scene.remove() }
        let before = Fixtures.snapshot(of: scene.directory)

        #expect(throws: StemLayoutError.commitFailed(errno: ENOENT)) {
            try StemLayout.commit(PreparedStems(verifiedLayout: scene.layout))
        }
        #expect(Fixtures.snapshot(of: scene.directory) == before)
    }

    /// The job queue may hold prepared stems while a take records and commit
    /// them afterwards. Whatever appeared in the meantime is respected.
    @Test func aHeldCommitStillWorksLaterAndReportsWhereItWent() async throws {
        let scene = try await Scene("held")
        defer { scene.remove() }
        let prepared = try scene.prepare()
        // Meanwhile, the user made folders with both of the first names.
        try Fixtures.makeForeignFolder(at: scene.folder(0))
        try Fixtures.makeForeignFolder(at: scene.folder(1))

        let committed = try StemLayout.commit(prepared)

        #expect(committed == scene.folder(2))
        #expect(Fixtures.visibleNames(in: committed) == Set(scene.layout.stems.map(scene.layout.fileName(for:))))
    }

    // MARK: - Already done

    @Test func aCompleteEarlierCommitIsFoundAndNothingIsWritten() async throws {
        let scene = try await Scene("done")
        defer { scene.remove() }
        let first = try StemLayout.commit(try scene.prepare())
        // Finder's own hidden file does not make the folder foreign.
        try Data().write(to: first.appendingPathComponent(".DS_Store"))
        let before = Fixtures.snapshot(of: scene.directory)

        let retry = try StemLayout.plan(forMix: scene.mix, stems: StemKind.standardSet, format: .wav)
        let found = retry.existingCommittedFolder(mixFrameCount: scene.framesPerPreparedStem, sampleRate: Fixtures.sampleRate)

        #expect(found == first)
        #expect(Fixtures.snapshot(of: scene.directory) == before)
    }

    @Test func anEarlierCommitUnderACollisionSuffixIsFoundToo() async throws {
        let scene = try await Scene("done-suffix")
        defer { scene.remove() }
        try Fixtures.makeForeignFolder(at: scene.folder(0))
        let first = try StemLayout.commit(try scene.prepare())
        #expect(first == scene.folder(1))

        #expect(scene.layout.existingCommittedFolder(
            mixFrameCount: scene.framesPerPreparedStem, sampleRate: Fixtures.sampleRate
        ) == first)
    }

    struct Damage: Sendable, CustomTestStringConvertible {
        let label: String
        let apply: @Sendable (_ folder: URL, _ layout: StemLayout) throws -> Void
        var testDescription: String { label }
    }

    static let damages: [Damage] = [
        Damage(label: "a stem missing") { folder, layout in
            try FileManager.default.removeItem(at: folder.appendingPathComponent(layout.fileName(for: .bass)))
        },
        Damage(label: "an extra visible file") { folder, _ in
            try Data("mine".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        },
        Damage(label: "a stem truncated") { folder, layout in
            let url = folder.appendingPathComponent(layout.fileName(for: .drums))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 44 + 4 * 100)
            try handle.close()
        },
        Damage(label: "a stem replaced by a folder") { folder, layout in
            let url = folder.appendingPathComponent(layout.fileName(for: .other))
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        },
    ]

    /// An incomplete or foreign folder is not "done": the next commit takes
    /// `" (1)"` and the folder is left exactly as it was.
    @Test(arguments: damages)
    func anIncompleteOrForeignFolderIsNotDoneAndIsLeftAlone(_ damage: Damage) async throws {
        let scene = try await Scene("not-done")
        defer { scene.remove() }
        let first = try StemLayout.commit(try scene.prepare())
        try damage.apply(first, scene.layout)
        let damaged = Fixtures.snapshot(of: first)

        let retry = try StemLayout.plan(forMix: scene.mix, stems: StemKind.standardSet, format: .wav)
        #expect(retry.existingCommittedFolder(mixFrameCount: scene.framesPerPreparedStem, sampleRate: Fixtures.sampleRate) == nil)

        let second = try StemLayout.commit(try scene.prepare(retry))
        #expect(second == scene.folder(1))
        #expect(Fixtures.snapshot(of: first) == damaged)
    }

    @Test func aFolderForADifferentLengthOrRateIsNotDone() async throws {
        let scene = try await Scene("other-length")
        defer { scene.remove() }
        _ = try StemLayout.commit(try scene.prepare())

        #expect(scene.layout.existingCommittedFolder(mixFrameCount: scene.framesPerPreparedStem + 1, sampleRate: Fixtures.sampleRate) == nil)
        #expect(scene.layout.existingCommittedFolder(mixFrameCount: scene.framesPerPreparedStem, sampleRate: 44_100) == nil)
    }

    // MARK: - Discard

    @Test func discardRemovesTheTemporaryFolderAndIsIdempotent() async throws {
        let scene = try await Scene("discard")
        defer { scene.remove() }
        _ = try scene.prepare()
        let before = Fixtures.allNames(in: scene.directory)

        scene.layout.discardTemporaryDirectory()
        scene.layout.discardTemporaryDirectory()

        #expect(Fixtures.allNames(in: scene.directory) == before.subtracting([scene.layout.temporaryDirectory.lastPathComponent]))
    }

    @Test func discardRefusesAnythingNotNamedLikeATemporaryFolder() async throws {
        let scene = try await Scene("discard-refuse")
        defer { scene.remove() }
        let lookalikes = [".homerec-stems-notauuid", ".homerec-stems-\(UUID().uuidString)x", "recording_2026-12-17_10-00-00 stems"]
        for name in lookalikes {
            try Fixtures.makeForeignFolder(at: scene.directory.appendingPathComponent(name))
        }
        let before = Fixtures.snapshot(of: scene.directory)

        for name in lookalikes {
            #expect(!StemLayout.discardTemporaryDirectory(at: scene.directory.appendingPathComponent(name)))
        }
        #expect(!StemLayout.discardTemporaryDirectory(at: scene.directory))
        #expect(Fixtures.snapshot(of: scene.directory) == before)
    }
}

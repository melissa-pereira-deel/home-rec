//
//  StemRecoveryIsolationTests.swift
//  HomeRecTests
//
//  Partial stems must never reach Recovery, and nothing partial may ever be
//  visible in the save folder. These run the REAL `RecoveryScanner` over a
//  real save folder.
//
//  Why the scanner cannot see them today (pinned here so a scanner change
//  cannot silently start offering stems):
//  · `RecoveryScanner.swift:51` lists with `.skipsHiddenFiles` and
//    `.skipsSubdirectoryDescendants`: the hidden temporary folder is skipped,
//    and so is everything inside the stems folder;
//  · `:67-68` rejects the stems folder's own entry, which IS listed, because
//    its name does not start with "recording_" plus an audio extension: its
//    path extension is never an `AudioFormat`;
//  · `candidate(at:)` (`:58-62`) accepts only files directly in the save
//    folder.
//

import Testing
import Foundation
@testable import HomeRec

@MainActor
struct StemRecoveryIsolationTests {

    private typealias Fixtures = StemLayoutFixtures

    private func scanner(for directory: URL) -> RecoveryScanner {
        RecoveryScanner(saveLocation: MockSaveLocationProviding(directory: directory))
    }

    /// The spec's fixture: a finalized take; an unfinalized stem in the hidden
    /// temporary folder; an unfinalized stem inside a committed stems folder;
    /// an empty `"… stems (1)"`. Nothing is offered. The positive control,
    /// the same unfinalized stems copied to the top level, IS offered, so the
    /// empty result is not vacuous.
    @Test func recoveryNeverListsPartialStems() async throws {
        let saveFolder = try Fixtures.makeDirectory("recovery")
        defer { Fixtures.remove(saveFolder) }
        let mix = saveFolder.appendingPathComponent("recording_X.wav")
        try await Fixtures.writeFinalized(.wav, to: mix)

        let wavLayout = try StemLayout.plan(forMix: mix, stems: StemKind.standardSet, format: .wav)
        try wavLayout.createTemporaryDirectory()
        let tempStem = wavLayout.temporaryFileURL(for: .vocals)
        try Fixtures.writeUnfinalized(.wav, to: tempStem)
        #expect(tempStem.lastPathComponent == "recording_X - vocals.wav")

        let flacLayout = try StemLayout.plan(forMix: mix, stems: StemKind.standardSet, format: .flac)
        let committedFolder = flacLayout.folderURL(collisionSuffix: 0)
        try FileManager.default.createDirectory(at: committedFolder, withIntermediateDirectories: false)
        let committedStem = committedFolder.appendingPathComponent(flacLayout.fileName(for: .drums))
        try Fixtures.writeUnfinalized(.flac, to: committedStem)
        #expect(committedStem.path.hasSuffix("recording_X stems/recording_X - drums.flac"))

        let emptyFolder = flacLayout.folderURL(collisionSuffix: 1)
        try FileManager.default.createDirectory(at: emptyFolder, withIntermediateDirectories: false)
        #expect(emptyFolder.lastPathComponent == "recording_X stems (1)")

        let scanner = scanner(for: saveFolder)
        #expect(scanner.scan(excluding: nil).isEmpty)
        for url in [tempStem, committedStem, committedFolder, emptyFolder, wavLayout.temporaryDirectory] {
            #expect(scanner.candidate(at: url, excluding: nil) == nil, "\(url.lastPathComponent)")
        }

        // Positive control: the very same files, one level up, are offered.
        let exposedWAV = saveFolder.appendingPathComponent(tempStem.lastPathComponent)
        let exposedFLAC = saveFolder.appendingPathComponent(committedStem.lastPathComponent)
        try FileManager.default.copyItem(at: tempStem, to: exposedWAV)
        try FileManager.default.copyItem(at: committedStem, to: exposedFLAC)
        let offered = scanner.scan(excluding: nil).map(\.url.lastPathComponent)
        #expect(Set(offered) == [exposedWAV.lastPathComponent, exposedFLAC.lastPathComponent])
        #expect(scanner.candidate(at: exposedWAV, excluding: nil) != nil)
    }

    /// Every folder name a layout can produce is rejected by the real scanner
    /// even when its name starts with "recording_" and the take's name ends in
    /// an audio extension.
    @Test func everyStemsFolderNameIsRejectedByTheRealScanner() throws {
        let saveFolder = try Fixtures.makeDirectory("recovery-names")
        defer { Fixtures.remove(saveFolder) }
        let scanner = scanner(for: saveFolder)

        for mixName in ["recording_X.wav", "recording_X.flac.wav", "recording_X.wav.flac", "recording_X..wav"] {
            let layout = try StemLayout.plan(
                forMix: saveFolder.appendingPathComponent(mixName), stems: StemKind.standardSet, format: .wav
            )
            for suffix in [0, 1, 99] {
                let folder = layout.folderURL(collisionSuffix: suffix)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                #expect(scanner.candidate(at: folder, excluding: nil) == nil, "\(folder.lastPathComponent)")
            }
        }
        #expect(scanner.scan(excluding: nil).isEmpty)
    }

    /// A job abandoned mid-way, as a crash leaves it: the engine parked at
    /// block 3 of 6 and the writer's files open and unfinalized. Recovery
    /// offers nothing, the save folder looks exactly as before the job, and
    /// the sweep then removes the temporary folder.
    @Test(.timeLimit(.minutes(1)))
    func aJobAbandonedMidWayLeavesNothingVisibleAndIsSwept() async throws {
        let saveFolder = try Fixtures.makeDirectory("crash")
        defer { Fixtures.remove(saveFolder) }
        let mix = saveFolder.appendingPathComponent("recording_X.wav")
        try await Fixtures.writeFinalized(.wav, to: mix)
        let visibleBefore = Fixtures.visibleNames(in: saveFolder)
        let everythingBefore = Fixtures.snapshot(of: saveFolder)

        var script = FakeSeparationEngine.Script()
        script.blockFrames = 1_024
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 3)
        let layout = try StemLayout.plan(forMix: mix, stems: engine.stems, format: .wav)
        let request = Fixtures.request(for: mix, frames: 6 * 1_024)

        let job = Task.detached {
            let writer = try LayoutDrivenStemWriter(layout: layout)
            let run = engine.separate(request)
            do {
                for try await event in run {
                    if case .block(let block) = event { try writer.write(block) }
                }
            } catch {
                await run.cancel()
                throw error
            }
            // Never reached: the test abandons the job. No finalize, no discard.
        }

        await waitUntil("the run to park before block 3") { engine.isParked }
        #expect(engine.blocksProduced == 3)
        #expect(Fixtures.visibleNames(in: saveFolder) == visibleBefore)
        #expect(scanner(for: saveFolder).scan(excluding: nil).isEmpty)
        for stem in layout.stems {
            #expect(FileManager.default.fileExists(atPath: layout.temporaryFileURL(for: stem).path))
        }

        job.cancel()
        _ = await job.result
        #expect(engine.ended == [.cancelled])

        // What a relaunch finds.
        #expect(scanner(for: saveFolder).scan(excluding: nil).isEmpty)
        #expect(Fixtures.visibleNames(in: saveFolder) == visibleBefore)
        let swept = StemTempSweeper.sweep(
            in: [saveFolder], excluding: [], now: Date().addingTimeInterval(StemTempSweeper.defaultMinimumIdle + 60)
        )
        #expect(swept.map(\.lastPathComponent) == [layout.temporaryDirectory.lastPathComponent])
        #expect(Fixtures.snapshot(of: saveFolder) == everythingBefore)
    }

    /// During a job the save folder's visible listing never changes; the
    /// commit adds exactly one entry, the stems folder.
    @Test(.timeLimit(.minutes(1)))
    func duringAJobNothingAppearsAndTheCommitAddsExactlyOneFolder() async throws {
        let saveFolder = try Fixtures.makeDirectory("lifecycle")
        defer { Fixtures.remove(saveFolder) }
        let mix = saveFolder.appendingPathComponent("recording_X.wav")
        try await Fixtures.writeFinalized(.wav, to: mix)
        let visibleBefore = Fixtures.visibleNames(in: saveFolder)

        var script = FakeSeparationEngine.Script()
        script.blockFrames = 1_024
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 3)
        let layout = try StemLayout.plan(forMix: mix, stems: engine.stems, format: .wav)
        let frames: Int64 = 6 * 1_024
        let request = Fixtures.request(for: mix, frames: frames)

        let job = Task.detached { () -> PreparedStems in
            let writer = try LayoutDrivenStemWriter(layout: layout)
            let run = engine.separate(request)
            do {
                for try await event in run {
                    if case .block(let block) = event { try writer.write(block) }
                }
            } catch {
                await run.cancel()
                throw error
            }
            try writer.finalize()
            return PreparedStems(verifiedLayout: layout)
        }

        await waitUntil("the run to park before block 3") { engine.isParked }
        #expect(Fixtures.visibleNames(in: saveFolder) == visibleBefore)
        engine.release()
        let prepared = try await job.value
        #expect(Fixtures.visibleNames(in: saveFolder) == visibleBefore)
        #expect(scanner(for: saveFolder).scan(excluding: nil).isEmpty)

        let committed = try StemLayout.commit(prepared)

        #expect(Fixtures.visibleNames(in: saveFolder) == visibleBefore.union(["recording_X stems"]))
        #expect(Fixtures.allNames(in: saveFolder) == visibleBefore.union(["recording_X stems"]))
        #expect(scanner(for: saveFolder).scan(excluding: nil).isEmpty)
        #expect(layout.existingCommittedFolder(mixFrameCount: frames, sampleRate: Fixtures.sampleRate) == committed)
    }
}

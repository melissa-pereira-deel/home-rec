//
//  StemRenderSafetyTests.swift
//  HomeRecTests
//
//  Everything that ends a render early, and what it must leave behind: the
//  caller's temporary folder, still there and empty (the runner owns it and
//  discards it), no stems folder, and an engine that is free the moment the
//  job returns. Covers the disk-reserve guard, encoder and verification
//  failures, malformed engine output, the WAV size limit, cancellation, and
//  the folder rule itself.
//
//  "Free the moment the job returns" is proved with the fake's
//  `holdCleanup()`: while a run's cleanup is held the engine is still busy, so
//  a job that awaited `run.cancel()` cannot have returned yet, and one that
//  just dropped the run would already have.
//

import Testing
import Foundation
import os
@testable import HomeRec

@MainActor
struct StemRenderSafetyTests {

    private typealias Outcome = Result<StemRenderResult, any Error>

    /// Runs `job` with the engine's cleanups held, and checks that the job
    /// does not return before the engine's cleanup has completed. Returns the
    /// job's outcome once the cleanup is released.
    ///
    /// - Parameter trigger: called once the job is running and before
    ///   waiting for a held cleanup, to cause the early exit from outside
    ///   (cancellation). Nil when the job ends early by itself.
    private func expectEngineFreeAtReturn(
        _ engine: FakeSeparationEngine,
        trigger: ((Task<Outcome, Never>) async -> Void)? = nil,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ job: @escaping @Sendable () async throws -> StemRenderResult
    ) async -> Outcome {
        let activeAtReturn = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let task = Task { () -> Outcome in
            let outcome: Outcome
            do { outcome = .success(try await job()) } catch { outcome = .failure(error) }
            activeAtReturn.withLock { $0 = engine.activeRuns }
            return outcome
        }
        if let trigger { await trigger(task) }
        await waitUntil("a run's cleanup is held", sourceLocation: sourceLocation) { engine.cleanupsHeld >= 1 }
        await settle()
        #expect(activeAtReturn.withLock { $0 } == nil, "the job returned before the engine was free", sourceLocation: sourceLocation)

        engine.releaseCleanup()
        let outcome = await task.value
        #expect(activeAtReturn.withLock { $0 } == 0, "a run was still active when the job returned", sourceLocation: sourceLocation)
        #expect(await StemRenderFixtures.engineAcceptsNewRun(engine), sourceLocation: sourceLocation)
        return outcome
    }

    private func error(_ outcome: Outcome) -> (any Error)? {
        if case .failure(let error) = outcome { return error }
        return nil
    }

    private var tenBlocks: FakeSeparationEngine.Script {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 1_000
        return script
    }

    // MARK: Disk reserve

    /// Before any work: exactly the stems' estimate on top of the reserve is
    /// enough, one byte less is not.
    @Test(arguments: [(Int64(0), true), (-1, false)])
    func thePreflightNeedsTheEstimatePlusTheReserve(_ offset: Int64, passes: Bool) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("preflight")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let layout = try StemRenderFixtures.layout(for: request, format: .flac)
        let estimate = layout.estimatedBytes(frames: request.frameCount, channelCount: 2)
        let engine = FakeSeparationEngine()
        let volumes = OSAllocatedUnfairLock(initialState: [URL]())
        let job = StemRenderJob(engine: engine, availableBytes: { url in
            volumes.withLock { $0.append(url) }
            return DiskSpace.stemsReserveBytes + estimate + offset
        })

        do {
            _ = try await job.run(request, layout: layout, ditherSeed: 1)
            #expect(passes)
        } catch {
            #expect(!passes)
            #expect(error as? StemWriterError == .insufficientSpace(requiredBytes: estimate))
            #expect(engine.runsStarted == 0)
            #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
        }
        // Measured on the mix's own volume.
        #expect(volumes.withLock { $0.first?.path } == StemPath.canonical(request.mixURL))
    }

    @Test func anUnknownFreeSpaceFailsClosed() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("unknown-space")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let engine = FakeSeparationEngine()
        await #expect(throws: StemWriterError.self) {
            _ = try await StemRenderJob(engine: engine, availableBytes: { _ in nil })
                .run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), ditherSeed: 1)
        }
        #expect(engine.runsStarted == 0)
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
    }

    /// The free space is re-read as output accumulates: here every 40 000
    /// bytes, while each block writes 16 000 (4 stems × 1000 frames × 2
    /// channels × 2 bytes). So after the preflight, the 2nd, 5th and 8th
    /// block boundaries are checked: 4 reads for 10 blocks.
    @Test func freeSpaceIsReReadEveryIntervalOfOutput() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("interval")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        _ = try await StemRenderJob(
            engine: FakeSeparationEngine(script: tenBlocks),
            availableBytes: { _ in reads.withLock { $0 += 1 }; return Int64(1) << 50 },
            diskCheckIntervalBytes: 40_000
        ).run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), ditherSeed: 1)
        #expect(reads.withLock { $0 } == 4)
    }

    /// Another app fills the disk mid-job. The free space reported is what a
    /// real volume would report: a starting figure, less what the job has put
    /// in its folder, less what the other app took. The job stops at the
    /// first check where finishing would cut into the reserve, while the
    /// reserve itself is still intact, and leaves nothing behind.
    @Test func theJobStopsBeforeTheReserveIsBreached() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("reserve")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let layout = try StemRenderFixtures.layout(for: request, format: .wav)
        let estimate = layout.estimatedBytes(frames: request.frameCount, channelCount: 2)
        let start = DiskSpace.stemsReserveBytes + estimate + 50_000
        let reads = OSAllocatedUnfairLock(initialState: [Int64]())
        let temporary = layout.temporaryDirectory
        let engine = FakeSeparationEngine(script: tenBlocks)
        engine.holdCleanup()

        let job = StemRenderJob(engine: engine, availableBytes: { _ in
            let used = (try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: [.fileSizeKey]))?
                .reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) } ?? 0
            return reads.withLock { reads in
                // From the fourth read on, another app has taken 60 000 bytes.
                let other: Int64 = reads.count >= 3 ? 60_000 : 0
                let free = start - used - other
                reads.append(free)
                return free
            }
        }, diskCheckIntervalBytes: 0)

        let outcome = await expectEngineFreeAtReturn(engine) {
            try await job.run(request, layout: layout, ditherSeed: 1)
        }

        #expect(error(outcome) as? StemWriterError == .insufficientSpace(requiredBytes: estimate))
        let free = reads.withLock { $0 }
        #expect(free.count == 4)
        #expect(free.allSatisfy { $0 >= DiskSpace.stemsReserveBytes }, "the reserve was never touched")
        #expect(engine.blocksProduced < 10)
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
    }

    // MARK: Failures leave nothing behind

    enum EncoderFault: String, CaseIterable, Sendable {
        case create, write, finalize
        var script: ScriptedStemEncoder.Script {
            switch self {
            case .create: ScriptedStemEncoder.Script(failCreate: true)
            case .write: ScriptedStemEncoder.Script(failWrite: 3)
            case .finalize: ScriptedStemEncoder.Script(failFinalize: true)
            }
        }
    }

    @Test(arguments: EncoderFault.allCases)
    func anEncoderFailureIsAWriteFailureAndLeavesNothing(_ fault: EncoderFault) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("encoder-\(fault.rawValue)")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let engine = FakeSeparationEngine(script: tenBlocks)
        let job = StemRenderJob(
            engine: engine,
            availableBytes: StemRenderFixtures.plentyOfSpace,
            encoderFactory: ScriptedStemEncoder.factory(firstEncoder: fault.script)
        )
        await #expect(throws: StemWriterError.writeFailed) {
            _ = try await job.run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), ditherSeed: 1)
        }
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
        #expect(await StemRenderFixtures.engineAcceptsNewRun(engine))
        #expect(StemWriterError.writeFailed.failure == .writeFailed)
    }

    @Test func aMidRunEncoderFailureFreesTheEngineBeforeReturning() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("encoder-free")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let engine = FakeSeparationEngine(script: tenBlocks)
        engine.holdCleanup()
        let job = StemRenderJob(
            engine: engine,
            availableBytes: StemRenderFixtures.plentyOfSpace,
            encoderFactory: ScriptedStemEncoder.factory(firstEncoder: .init(failWrite: 3))
        )
        let layout = try StemRenderFixtures.layout(for: request, format: .wav)
        let outcome = await expectEngineFreeAtReturn(engine) {
            try await job.run(request, layout: layout, ditherSeed: 1)
        }
        #expect(error(outcome) as? StemWriterError == .writeFailed)
        // The last ending is the helper's own probe run.
        #expect(engine.ended.dropLast() == [.cancelled])
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
    }

    /// A stem that reads back four bytes short is caught before the stems
    /// are handed over, and nothing is left: an empty temporary folder, no
    /// stems folder.
    @Test func aStemTruncatedBeforeCommitFailsVerification() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("verify")
        defer { StemLayoutFixtures.remove(directory) }
        let (mixURL, request) = try await StemRenderFixtures.makeMix(.wav, in: directory)
        let engine = FakeSeparationEngine()
        let job = StemRenderJob(
            engine: engine,
            availableBytes: StemRenderFixtures.plentyOfSpace,
            encoderFactory: ScriptedStemEncoder.factory(firstEncoder: .init(truncateBytes: 4))
        )
        await #expect(throws: StemWriterError.verificationFailed) {
            _ = try await job.run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav, stems: engine.stems), ditherSeed: 1)
        }
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory, besides: [mixURL.lastPathComponent]))
        #expect(StemWriterError.verificationFailed.failure == .writeFailed)
    }

    @Test func aNonFiniteSampleIsMalformedOutputAndFreesTheEngine() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("nan")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let engine = FakeSeparationEngine(script: tenBlocks) { request, start, frames in
            let mix = FakeSeparationEngine.syntheticMix(request, startFrame: start, frameCount: frames)
            return start >= 4_000 ? mix.map { channel in channel.map { _ in Float.nan } } : mix
        }
        engine.holdCleanup()
        let job = StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
        let layout = try StemRenderFixtures.layout(for: request, format: .flac)
        let outcome = await expectEngineFreeAtReturn(engine) {
            try await job.run(request, layout: layout, ditherSeed: 1)
        }
        #expect(error(outcome) as? StemWriterError == .malformedOutput)
        #expect(StemWriterError.malformedOutput.failure == .engine)
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
    }

    @Test func aLayoutForOtherStemsIsRefusedBeforeAnyWork() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("stems")
        defer { StemLayoutFixtures.remove(directory) }
        var script = FakeSeparationEngine.Script()
        script.stems = [.vocals, .drums]
        let engine = FakeSeparationEngine(script: script)
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        await #expect(throws: StemWriterError.malformedOutput) {
            _ = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
                .run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), ditherSeed: 1)
        }
        #expect(engine.runsStarted == 0)
    }

    /// An M4A take too long for WAV stems is refused before any work; one
    /// frame shorter gets as far as the disk check.
    @Test(arguments: [(Int64(0), false), (1, true)])
    func wavStemsPastTheWAVLimitAreRefusedBeforeAnyWork(_ extraFrames: Int64, refused: Bool) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("wav-limit")
        defer { StemLayoutFixtures.remove(directory) }
        let frames = Int64(WAVWriter.maximumDataBytes) / 4 + extraFrames
        var request = StemRenderFixtures.request(mixIn: directory, frames: frames, rate: 44_100)
        request = SeparationRequest(
            mixURL: directory.appendingPathComponent("recording_X.m4a"),
            frameCount: request.frameCount, sampleRate: request.sampleRate, channelCount: request.channelCount
        )
        let engine = FakeSeparationEngine()
        let layout = try StemRenderFixtures.layout(for: request, format: .m4a)
        #expect(layout.fileFormat == .wav16)
        do {
            _ = try await StemRenderJob(engine: engine, availableBytes: { _ in 0 })
                .run(request, layout: layout, ditherSeed: 1)
            Issue.record("expected a refusal")
        } catch {
            let expected: StemWriterError = refused
                ? .exceedsWAVSizeLimit
                : .insufficientSpace(requiredBytes: layout.estimatedBytes(frames: frames, channelCount: 2))
            #expect(error as? StemWriterError == expected)
        }
        #expect(engine.runsStarted == 0)
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
        // Skipped, not failed: no retry could ever fit.
        #expect(StemWriterError.exceedsWAVSizeLimit.failure == nil)
    }

    // MARK: Cancellation and the clip re-run

    @Test func cancellationMidRunFreesTheEngineAndLeavesNothing() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("cancel")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let engine = FakeSeparationEngine(script: tenBlocks)
        engine.park(beforeBlock: 4)
        let job = StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
        let layout = try StemRenderFixtures.layout(for: request, format: .wav)

        let outcome = await expectEngineFreeAtReturn(engine, trigger: { task in
            await waitUntil("the run parks at block 4") { engine.isParked }
            #expect(FileManager.default.fileExists(atPath: layout.temporaryDirectory.path))
            engine.holdCleanup()
            task.cancel()
        }) {
            try await job.run(request, layout: layout, ditherSeed: 1)
        }

        #expect(error(outcome) is CancellationError)
        // The last ending is the helper's own probe run.
        #expect(engine.ended.dropLast() == [.cancelled])
        #expect(engine.blocksProduced == 4)
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
    }

    /// Pass A is read to its end before the re-run starts, so the re-run's
    /// first pull never meets a busy engine.
    @Test func theReRunStartsOnlyOncePassAIsCleanedUp() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("rerun")
        defer { StemLayoutFixtures.remove(directory) }
        var script = FakeSeparationEngine.Script()
        script.gains = [.drums: 3.2]
        let engine = FakeSeparationEngine(script: script)
        engine.holdCleanup()
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let job = StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
        let layout = try StemRenderFixtures.layout(for: request, format: .wav)

        let outcome = await expectEngineFreeAtReturn(engine) {
            try await job.run(request, layout: layout, ditherSeed: 1)
        }
        let result = try outcome.get()
        #expect(result.engineRuns == 2)
        #expect(engine.ended.dropLast() == [.finished, .finished])
        #expect(engine.maxConcurrentActiveRuns == 1)
    }

    // MARK: The folder is the caller's

    /// The runner creates the folder; a job that finds none fails the write
    /// rather than making one the runner never listed for cleanup.
    @Test func aMissingFolderIsAWriteFailureAndIsNeverCreated() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("no-folder")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let layout = try StemLayout.plan(forMix: request.mixURL, stems: StemKind.standardSet, format: .wav)
        let engine = FakeSeparationEngine(script: tenBlocks)

        await #expect(throws: StemWriterError.writeFailed) {
            _ = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
                .run(request, layout: layout, ditherSeed: 1)
        }
        #expect(StemLayoutFixtures.allNames(in: directory).isEmpty, "no folder was made")
        #expect(engine.blocksProduced == 0)
        #expect(await StemRenderFixtures.engineAcceptsNewRun(engine))
    }

    /// Success after a clip re-run (pass A threw its files away) and a failure
    /// both leave the very folder the caller made: same inode, never removed
    /// and made again. Success holds exactly the stems; failure holds nothing.
    @Test(arguments: [false, true])
    func theCallersFolderIsTheSameFolderAfterTheJob(_ fails: Bool) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("same-folder")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let layout = try StemRenderFixtures.layout(for: request, format: .wav)
        let inode = try #require(StemRenderFixtures.fileNumber(of: layout.temporaryDirectory))
        var script = tenBlocks
        script.gains = [.vocals: 0.4, .drums: 3.2, .bass: 0.2, .other: 0.1]
        let engine = FakeSeparationEngine(script: script)
        // The second run's first encoder fails, so the failure comes after
        // pass A has already discarded its own files.
        let made = OSAllocatedUnfairLock(initialState: 0)
        let factory: StemRenderJob.EncoderFactory = { format in
            let index = made.withLock { count -> Int in
                defer { count += 1 }
                return count
            }
            let inner = StemWriter.defaultEncoder(for: format)
            return fails && index == 4 ? ScriptedStemEncoder(inner: inner, script: .init(failWrite: 2)) : inner
        }

        let outcome: Result<StemRenderResult, any Error>
        do {
            outcome = .success(try await StemRenderJob(
                engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace, encoderFactory: factory
            ).run(request, layout: layout, ditherSeed: 1))
        } catch {
            outcome = .failure(error)
        }

        #expect(engine.runsStarted == 2)
        #expect(StemRenderFixtures.fileNumber(of: layout.temporaryDirectory) == inode)
        let inside = StemLayoutFixtures.allNames(in: layout.temporaryDirectory)
        if fails {
            #expect(error(outcome) as? StemWriterError == .writeFailed)
            #expect(inside.isEmpty)
        } else {
            #expect((try? outcome.get())?.engineRuns == 2)
            #expect(inside == Set(layout.stems.map(layout.fileName(for:))))
        }
        #expect(StemLayoutFixtures.allNames(in: directory) == [layout.temporaryDirectory.lastPathComponent])
    }
}

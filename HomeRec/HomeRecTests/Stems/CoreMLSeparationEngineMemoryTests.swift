//
//  CoreMLSeparationEngineMemoryTests.swift
//  HomeRecTests
//
//  Memory independent of the take's length (P0-class): a 30-second and a
//  5-minute take through the real engine, stand-in model, `.cpuOnly`. The
//  buffers the run sizes are compared exactly; the process's footprint and
//  the bytes it has allocated are sampled through the long run and must not
//  climb with it.
//
//  At 48 kHz, the rate the app records WAV and FLAC at: all five resamplers
//  work, one on the way in and one per stem on the way out. At 44.1 kHz they
//  are bypassed and nothing else differs. Resampling is also most of the time
//  this takes, so the long take is 5 minutes: long enough that a single
//  resampler that kept its output would pass the limit.
//
//  The real model's peak (≤ 1.5 GB on the 8 GB M1) is a manual check; what
//  this proves is the shape: nothing grows with the take.
//

import AVFoundation
import Darwin
import Foundation
import Testing
@testable import HomeRec

@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
final class CoreMLSeparationEngineMemoryTests {

    private let directory: URL

    init() throws {
        directory = try StemFixtures.makeTemporaryDirectory("engine-memory")
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private struct Measured {
        var report: CoreMLSeparationEngine.RunReport
        /// Memory once the run is in steady state (model loaded, rings allocated).
        var baseline: Memory
        /// The highest of each sampled after that.
        var peak: Memory
        /// The highest of each since the run began, the level-measuring pass
        /// included: what that one keeps is already in `baseline`.
        var highest: Memory
        var frames: Int64

        var footprintGrowth: Int64 { peak.footprint - baseline.footprint }
        var allocatedGrowth: Int64 { peak.allocated - baseline.allocated }
    }

    /// Two measures, because each is blind to something. The footprint has
    /// what Core ML holds outside malloc; but memory freed earlier, by this
    /// run or another test, is still in it, and filling that again doesn't
    /// show. The allocated bytes show just that.
    private struct Memory {
        var footprint = EngineFixtures.physicalFootprint()
        var allocated: Int64 = {
            var statistics = malloc_statistics_t()
            malloc_zone_statistics(nil, &statistics) // nil: all the zones together
            return Int64(statistics.size_in_use)
        }()

        mutating func raise(to other: Memory) {
            footprint = max(footprint, other.footprint)
            allocated = max(allocated, other.allocated)
        }
    }

    /// Separates `seconds` of 48 kHz audio without keeping any of it,
    /// sampling the memory every 25 events, and every 25 blocks from the 20th on.
    private func separate(seconds: Int, engine: CoreMLSeparationEngine) async throws -> Measured {
        let rate = 48_000
        let frames = rate * seconds
        // One second of signal, repeated: cheap to write five minutes of.
        let period = (0..<rate).map { EngineFixtures.musicLike(sampleRate: Double(rate), frames: .max)(0, $0) }
        let url = try await EngineFixtures.writeMix(.wav, sampleRate: Double(rate), frames: frames, in: directory) { channel, frame in
            period[(frame + channel * 97) % rate]
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let request = try EngineFixtures.request(for: url)
        let run = engine.separate(request)

        var events = 0
        var blocks = 0
        var baseline = Memory()
        var peak = baseline
        var highest = baseline
        var delivered: Int64 = 0
        do {
            for try await event in run {
                events += 1
                if events % 25 == 0 { highest.raise(to: Memory()) }
                guard case .block(let block) = event else { continue }
                #expect(block.startFrame == delivered)
                delivered = block.endFrame
                blocks += 1
                if blocks == 20 { baseline = Memory(); peak = baseline }
                if blocks > 20 && blocks % 25 == 0 { peak.raise(to: Memory()) }
            }
        } catch {
            await run.cancel()
            throw error
        }
        peak.raise(to: Memory())
        highest.raise(to: peak)
        return Measured(report: try #require(await engine.lastRunReport), baseline: baseline, peak: peak,
                        highest: highest, frames: delivered)
    }

    // Measured on an Apple Silicon Mac, in a run of the whole suite: 0 MB of
    // growth in both measures against 439 MB of stems, in 32 s. Mutations
    // measured: the input resampler keeps every block it converts, 100 MB
    // allocated, of which the footprint shows 10; the first pass keeps every
    // block it measures, 93 MB more than the short take and 0 MB after block 20.
    @Test func memoryDoesNotGrowWithTheTakesLength() async throws {
        let engine = try await EngineFixtures.engine("gains")

        let short = try await separate(seconds: 30, engine: engine)
        let long = try await separate(seconds: 300, engine: engine)

        #expect(long.frames == 300 * 48_000)
        #expect(long.report.inputResamplerIsIdentity == false)
        #expect(long.report.segmentCount > 750)
        // Every buffer the run sizes is sized by the segment, not the take.
        #expect(long.report.inputRingCapacity == short.report.inputRingCapacity)
        #expect(long.report.outputRingCapacity == short.report.outputRingCapacity)
        #expect(long.report.outputRingCapacity == engine.spectrogramConfig.segmentFrames)
        #expect(long.report.spectrogramScratchCapacity == short.report.spectrogramScratchCapacity)
        #expect(long.report.spectrogramScratchGrowth == 0)

        // Against what holding the stems would take (4 stems × 2 channels × Float32).
        let stemsBytes = long.frames * 8 * 4
        // Both runs from their start, so that the first pass counts too.
        let overShort = long.highest.allocated - short.highest.allocated
        print("[f4-metric] growth over 300 s: footprint \(long.footprintGrowth / 1_048_576) MB, allocated \(long.allocatedGrowth / 1_048_576) MB, of \(stemsBytes / 1_048_576) MB stems; over 30 s: \(short.footprintGrowth / 1_048_576) MB, \(short.allocatedGrowth / 1_048_576) MB; highest allocated \(long.highest.allocated / 1_048_576) MB against \(short.highest.allocated / 1_048_576) MB")
        #expect(long.footprintGrowth < 64 << 20, "footprint grew \(long.footprintGrowth / 1_048_576) MB over the 5-minute take")
        #expect(long.allocatedGrowth < 64 << 20, "allocated bytes grew \(long.allocatedGrowth / 1_048_576) MB over the 5-minute take")
        #expect(overShort < 64 << 20, "the 5-minute take allocated \(overShort / 1_048_576) MB more than the 30-second one")
    }
}

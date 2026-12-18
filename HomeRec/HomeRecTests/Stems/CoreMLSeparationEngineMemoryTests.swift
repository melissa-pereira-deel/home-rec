//
//  CoreMLSeparationEngineMemoryTests.swift
//  HomeRecTests
//
//  Memory independent of the take's length (P0-class): a 30-second and a
//  10-minute take through the real engine, stand-in model, `.cpuOnly`. The
//  buffers the run sizes are compared exactly; the process's footprint is
//  sampled through the long run and must not climb with it.
//
//  The real model's peak (≤ 1.5 GB on the 8 GB M1) is a manual check; what
//  this proves is the shape: nothing grows with the take.
//

import AVFoundation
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
        /// Footprint once the run is in steady state (model loaded, rings allocated).
        var baseline: Int64
        /// The highest footprint sampled after that.
        var peak: Int64
        var frames: Int64
    }

    /// Separates `seconds` of 44.1 kHz audio without keeping any of it,
    /// sampling the footprint every 25 blocks from the 20th on.
    private func separate(seconds: Int, engine: CoreMLSeparationEngine) async throws -> Measured {
        let rate = 44_100
        let frames = rate * seconds
        // One second of signal, repeated: cheap to write ten minutes of.
        let period = (0..<rate).map { EngineFixtures.musicLike(sampleRate: Double(rate), frames: .max)(0, $0) }
        let url = try await EngineFixtures.writeMix(.wav, sampleRate: Double(rate), frames: frames, in: directory) { channel, frame in
            period[(frame + channel * 97) % rate]
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let request = try EngineFixtures.request(for: url)
        let run = engine.separate(request)

        var blocks = 0
        var baseline: Int64 = 0
        var peak: Int64 = 0
        var delivered: Int64 = 0
        do {
            for try await event in run {
                guard case .block(let block) = event else { continue }
                #expect(block.startFrame == delivered)
                delivered = block.endFrame
                blocks += 1
                if blocks == 20 { baseline = EngineFixtures.physicalFootprint() }
                if blocks > 20 && blocks % 25 == 0 { peak = max(peak, EngineFixtures.physicalFootprint()) }
            }
        } catch {
            await run.cancel()
            throw error
        }
        peak = max(peak, EngineFixtures.physicalFootprint())
        return Measured(report: try #require(await engine.lastRunReport), baseline: baseline, peak: peak,
                        frames: delivered)
    }

    // Measured on an Apple Silicon Mac: footprint growth over the 10-minute
    // run under 1 MB against 807 MB of stems delivered (ratio 0.0002), 0 MB
    // over the 30-second one, and the same capacities for both lengths.
    // Mutations measured: an input window sized by the take, 118 142 against
    // 93 005 frames; every block kept by the job, 940 MB of growth.
    @Test func memoryDoesNotGrowWithTheTakesLength() async throws {
        let engine = try await EngineFixtures.engine("gains")

        let short = try await separate(seconds: 30, engine: engine)
        let long = try await separate(seconds: 600, engine: engine)

        #expect(long.frames == 600 * 44_100)
        #expect(long.report.segmentCount > 1_500)
        // Every buffer the run sizes is sized by the segment, not the take.
        #expect(long.report.inputRingCapacity == short.report.inputRingCapacity)
        #expect(long.report.outputRingCapacity == short.report.outputRingCapacity)
        #expect(long.report.outputRingCapacity == engine.spectrogramConfig.segmentFrames)
        #expect(long.report.spectrogramScratchCapacity == short.report.spectrogramScratchCapacity)
        #expect(long.report.spectrogramScratchGrowth == 0)

        // The process footprint over the long run, against what holding the
        // stems would take (4 stems × 2 channels × Float32).
        let growth = long.peak - long.baseline
        let stemsBytes = long.frames * 8 * 4
        let ratio = Double(growth) / Double(stemsBytes)
        print("[f4-metric] footprint growth 600 s = \(growth / 1_048_576) MB of \(stemsBytes / 1_048_576) MB stems, ratio \(String(format: "%.4f", ratio)); 30 s growth = \((short.peak - short.baseline) / 1_048_576) MB")
        #expect(growth < 64 << 20, "footprint grew \(growth / 1_048_576) MB over the 10-minute take")
    }
}

//
//  TrackStatisticsTests.swift
//  HomeRecTests
//
//  BL-189f1: streaming whole-track statistics (`demucs/api.py` normalisation)
//  and the silence peak of review ruling #16.
//

import Testing
import Foundation
@testable import HomeRec

struct TrackStatisticsTests {

    private static func stereo(seed: UInt32, length: Int) -> (left: [Float], right: [Float]) {
        let planar = F1Fixtures.signal(channels: 2, length: length, seed: seed)
        return (Array(planar[..<length]), Array(planar[length...]))
    }

    private static func statistics(_ left: [Float], _ right: [Float], blocks: [Int]) -> TrackStatistics.Summary {
        var stats = TrackStatistics()
        var start = 0
        for size in blocks {
            stats.accumulate(left: Array(left[start..<(start + size)]), right: Array(right[start..<(start + size)]))
            start += size
        }
        precondition(start == left.count, "blocks must cover the track")
        return stats.summary
    }

    /// For a model with a loudness target: both channels count, so a side-only
    /// recording has a level, and nothing is subtracted.
    @Test func theLoudnessLevelIsTheRMSOfBothChannelsWhateverTheReads() {
        var (left, right) = Self.stereo(seed: 9, length: 10_000)
        for i in left.indices { left[i] = left[i] * 0.2 + 0.05; right[i] = -left[i] * 0.5 }
        let squares = zip(left, right).reduce(0.0) { $0 + Double($1.0) * Double($1.0) + Double($1.1) * Double($1.1) }
        let expected = (squares / 20_000).squareRoot()

        let summary = Self.statistics(left, right, blocks: [10_000])
        #expect(abs(summary.rootMeanSquare / expected - 1) < 1e-12)
        #expect(Self.statistics(left, right, blocks: [1, 4_095, 5_000, 904]) == summary)

        let level = summary.level(targetRMSDBFS: -20)
        #expect(level.offset == 0)
        #expect(abs(summary.rootMeanSquare / level.scale - 0.1) < 1e-12)
        #expect(TrackStatistics().summary.rootMeanSquare == 0)
    }

    @Test("Mean, unbiased std and peak equal NumPy's (ddof=1) within 1e-9")
    func matchesNumPy() throws {
        let ref = try F1Fixtures.reference().statistics
        let (left, right) = Self.stereo(seed: ref.seed, length: ref.length)
        let summary = Self.statistics(left, right, blocks: [ref.length])
        #expect(abs(summary.mean - ref.mean) <= 1e-9, "mean \(summary.mean) vs \(ref.mean)")
        #expect(abs(summary.standardDeviation - ref.std) <= 1e-9, "std \(summary.standardDeviation) vs \(ref.std)")
        #expect(summary.peak == ref.peak)
        #expect(summary.frameCount == Int64(ref.length))
        #expect(summary.scale == summary.standardDeviation + 1e-8)
        #expect(summary.level(targetRMSDBFS: nil) == (summary.mean, summary.scale))
    }

    @Test("Any chunking gives bit-identical results, peak included")
    func chunkingInvariant() throws {
        let ref = try F1Fixtures.reference().statistics
        var (left, right) = Self.stereo(seed: ref.seed, length: ref.length)
        // Put the peak in a block of its own and in the right channel only.
        right[40_000] = -0.987
        let oneShot = Self.statistics(left, right, blocks: [ref.length])

        let seven = [1, 4095, 4097, 13, 30_000, 17_000, ref.length - 55_206]
        #expect(Self.statistics(left, right, blocks: seven) == oneShot)

        var generator = SplitMix64(seed: 0xF1)
        for _ in 0..<5 {
            var blocks = [Int]()
            var remaining = ref.length
            while remaining > 0 {
                let size = min(remaining, Int(generator.next() % 9000) + 1)
                blocks.append(size)
                remaining -= size
            }
            #expect(Self.statistics(left, right, blocks: blocks) == oneShot, "\(blocks.count) blocks")
        }
        #expect(oneShot.peak == 0.987)
    }

    @Test("Silence threshold boundary: −60.1 dBFS is silent, −59.9 dBFS is not", arguments: [
        (-60.1, true), (-59.9, false),
    ])
    func silenceBoundary(dBFS: Double, silent: Bool) {
        var left = [Float](repeating: 0, count: 10_000)
        let right = [Float](repeating: 0, count: 10_000)
        left[7_777] = -Float(pow(10, dBFS / 20))
        var stats = TrackStatistics()
        stats.accumulate(left: left, right: right)
        #expect(stats.summary.isSilent == silent, "peak \(stats.summary.peakDBFS) dBFS")
    }

    @Test("Channels that cancel in mono are not silence")
    func cancellingChannelsAreNotSilent() {
        let left = (0..<4096).map { Float(sin(Double($0) * 0.01)) * 0.5 }
        var stats = TrackStatistics()
        stats.accumulate(left: left, right: left.map { -$0 })
        let summary = stats.summary
        #expect(summary.standardDeviation == 0)
        #expect(!summary.isSilent)
    }

    @Test("Digital silence: zero mean and std, scale 1e-8, peak −∞ dBFS")
    func digitalSilence() {
        var stats = TrackStatistics()
        stats.accumulate(left: [Float](repeating: 0, count: 5000), right: [Float](repeating: 0, count: 5000))
        let summary = stats.summary
        #expect(summary.mean == 0 && summary.standardDeviation == 0)
        #expect(summary.scale == 1e-8)
        #expect(summary.peakDBFS == -.infinity)
        #expect(summary.isSilent)
    }

    @Test("Fewer than two frames has no unbiased std")
    func tooShortForStd() {
        var stats = TrackStatistics()
        #expect(stats.summary.standardDeviation == 0)
        stats.accumulate(left: [0.5], right: [0.25])
        #expect(stats.summary.mean == 0.375)
        #expect(stats.summary.standardDeviation == 0)
    }
}

// Chunkings come from the shared `SplitMix64` in ResamplerMeasurements.swift
// (same algorithm, same seeds), so the test is unchanged.

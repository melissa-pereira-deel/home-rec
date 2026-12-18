//
//  StemClippingTests.swift
//  HomeRecTests
//
//  Stems never clip, and never stop summing to the mix: a pass A that would
//  clip is re-run once with one gain common to every stem; a re-run that
//  still passes the ceiling is clamped and counted, never run a third time;
//  a gain remembered from an earlier attempt skips pass A.
//

import Testing
import Foundation
import os
@testable import HomeRec

struct StemClippingTests {

    /// Drums at 3.2 × a 0.5 sine: pass A peaks at 1.6.
    private static var clippingScript: FakeSeparationEngine.Script {
        var script = FakeSeparationEngine.Script()
        script.gains = [.vocals: 0.4, .drums: 3.2, .bass: 0.2, .other: 0.1]
        script.blockFrames = 3_000
        return script
    }

    /// A stem file's samples on the scale the writer quantised them at:
    /// 16-bit codes / 32 767, or the decoded 24-bit floats (/ 2²³, the
    /// encoder's own scale).
    private func samples(_ url: URL, _ format: StemFileFormat) throws -> [[Float]] {
        switch format {
        case .wav16:
            let codes = try StemRenderFixtures.pcm16Codes(url)
            return (0..<2).map { channel in
                stride(from: channel, to: codes.count, by: 2).map { Float(codes[$0]) / 32_767 }
            }
        case .flac24:
            return try StemRenderFixtures.read(url)
        }
    }

    // MARK: One re-run, one gain

    @Test(arguments: [(AudioFormat.wav, 75.0), (.flac, 120.0)])
    func aClippingPassAReRunsOnceWithOneGainForEveryStem(_ format: AudioFormat, minimumSNR: Double) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("clip")
        defer { StemLayoutFixtures.remove(directory) }
        let script = Self.clippingScript
        let engine = FakeSeparationEngine(script: script)
        let request = StemRenderFixtures.request(mixIn: directory, frames: 24_000)
        let layout = try StemRenderFixtures.layout(for: request, format: format)
        let ceiling = StemWriter.ceiling(for: layout.fileFormat)
        let chosen = OSAllocatedUnfairLock(initialState: [(gain: Float, runsBefore: Int)]())

        let result = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: layout, ditherSeed: 5, onGainChosen: { gain in
                chosen.withLock { $0.append((gain, engine.runsStarted)) }
            })

        #expect(result.engineRuns == 2)
        #expect(engine.runsStarted == 2)
        #expect(abs(result.outputGain - ceiling / 1.6) < 1e-5)
        #expect(result.clampedSamples == 0)
        // Reported once, before the re-run started, so the queue can keep it.
        let reports = chosen.withLock { $0 }
        #expect(reports.count == 1)
        #expect(reports.first?.gain == result.outputGain)
        #expect(reports.first?.runsBefore == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [layout.temporaryDirectory.lastPathComponent])

        var written: [StemKind: [[Float]]] = [:]
        var peak: Float = 0
        for stem in layout.stems {
            let stemSamples = try samples(layout.temporaryFileURL(for: stem), layout.fileFormat)
            written[stem] = stemSamples
            peak = max(peak, stemSamples.joined().map(abs).max() ?? 0)
        }
        // At most one LSB of dither over the ceiling, never full scale.
        #expect(peak <= ceiling + 1.0001 / 32_767)
        #expect(peak < 1)

        // Every stem is its pass-A self times the same gain: no stem was
        // normalised on its own.
        for stem in layout.stems {
            let passA = StemRenderFixtures.expectedStem(stem, script: script, request: request)
            var dot = 0.0, energy = 0.0
            for channel in 0..<2 {
                for (x, y) in zip(passA[channel], written[stem]![channel]) {
                    dot += Double(x) * Double(y)
                    energy += Double(x) * Double(x)
                }
            }
            #expect(abs(dot / energy - Double(result.outputGain)) < 2e-4, "\(stem): \(dot / energy)")
        }

        // So the stems still sum to the gained mix. Measured 89.0 dB (16-bit)
        // and 141.1 dB (24-bit) against bars of 75 and 120.
        for channel in 0..<2 {
            var reference = [Float](repeating: 0, count: Int(request.frameCount))
            var sum = reference
            for stem in layout.stems {
                let passA = StemRenderFixtures.expectedStem(stem, script: script, request: request)
                for frame in reference.indices {
                    reference[frame] += result.outputGain * passA[channel][frame]
                    sum[frame] += written[stem]![channel][frame]
                }
            }
            let snr = StemRenderFixtures.snr(reference, sum)
            #expect(snr >= minimumSNR, "channel \(channel): \(snr) dB")
        }
    }

    /// The boundary: a peak exactly at the ceiling is not clipping; one step
    /// above it is.
    @Test(arguments: [(false, 1), (true, 2)])
    func onlyAPeakAboveTheCeilingCausesAReRun(_ above: Bool, expectedRuns: Int) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("ceiling")
        defer { StemLayoutFixtures.remove(directory) }
        let ceiling = StemWriter.ceiling(for: .wav16)
        let level = above ? ceiling.nextUp : ceiling
        var script = FakeSeparationEngine.Script()
        script.gains = [.drums: 1]
        let engine = FakeSeparationEngine(script: script) { request, _, frames in
            Array(repeating: Array(repeating: level, count: frames), count: request.channelCount)
        }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 9_000)
        let result = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), ditherSeed: 1)
        #expect(result.engineRuns == expectedRuns)
        #expect(engine.runsStarted == expectedRuns)
    }

    /// Pass A, the rest of pass A after the clip, and the re-run make one
    /// bar that never goes back and reaches 1 only at the very end.
    @Test func progressNeverGoesDownAcrossTheReRun() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("clip-progress")
        defer { StemLayoutFixtures.remove(directory) }
        var script = Self.clippingScript
        script.blockFrames = 1_000
        // Quiet for the first 3000 frames, then the clipping signal: the clip
        // is found a third of the way into pass A.
        let engine = FakeSeparationEngine(script: script) { request, start, frames in
            let mix = FakeSeparationEngine.syntheticMix(request, startFrame: start, frameCount: frames)
            return start < 3_000 ? mix.map { $0.map { $0 * 0.1 } } : mix
        }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 9_000)
        let reports = OSAllocatedUnfairLock(initialState: [(value: Double, runs: Int)]())

        let result = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), ditherSeed: 1,
                 onProgress: { value in reports.withLock { $0.append((value, engine.runsStarted)) } })

        #expect(result.engineRuns == 2)
        let values = reports.withLock { $0.map(\.value) }
        #expect(values == values.sorted())
        #expect(values.last == 1)
        #expect(values.filter { $0 == 1 }.count == 1)
        // The re-run moved the bar too, rather than jumping it to the end.
        let duringReRun = reports.withLock { $0.filter { $0.runs == 2 }.map(\.value) }
        #expect(duringReRun.count >= 9)
        #expect((duringReRun.first ?? 1) < 0.8)
    }

    // MARK: Clamp, never a third run

    /// The re-run comes back a little hotter than pass A (a GPU is not
    /// bit-exact between runs): it is clamped, the clamps are counted, and
    /// there is no third run.
    @Test func aReRunThatStillClipsIsClampedAndCounted() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("clamp")
        defer { StemLayoutFixtures.remove(directory) }
        let script = Self.clippingScript
        let hotter: FakeSeparationEngine.MixSource = { request, start, frames in
            let mix = FakeSeparationEngine.syntheticMix(request, startFrame: start, frameCount: frames)
            return request.outputGain < 1 ? mix.map { $0.map { $0 * 1.001 } } : mix
        }
        let engine = FakeSeparationEngine(script: script, mixSource: hotter)
        let request = StemRenderFixtures.request(mixIn: directory, frames: 24_000)
        let layout = try StemRenderFixtures.layout(for: request, format: .wav)

        let result = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: layout, ditherSeed: 5)

        // Counted exactly as the fake computes pass B.
        var passB = request
        passB.outputGain = result.outputGain
        let mix = hotter(passB, 0, Int(request.frameCount))
        let ceiling = StemWriter.ceiling(for: .wav16)
        var expected = 0
        for stem in layout.stems {
            let gain = (script.gains[stem] ?? 0) * result.outputGain
            expected += mix.joined().filter { abs($0 * gain) > ceiling }.count
        }
        #expect(expected > 0)
        #expect(result.clampedSamples == expected)
        #expect(result.engineRuns == 2)
        #expect(engine.runsStarted == 2)
        let codes = try StemRenderFixtures.pcm16Codes(layout.temporaryFileURL(for: .drums))
        #expect(codes.map { abs(Int($0)) }.max() ?? 0 <= 32_766)
    }

    // MARK: A remembered gain

    @Test func aRememberedGainSkipsPassA() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("remembered")
        defer { StemLayoutFixtures.remove(directory) }
        let script = Self.clippingScript
        let engine = FakeSeparationEngine(script: script)
        let request = StemRenderFixtures.request(mixIn: directory, frames: 12_000)
        let layout = try StemRenderFixtures.layout(for: request, format: .wav)
        let chosen = OSAllocatedUnfairLock(initialState: 0)

        let result = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: layout, persistedGain: 0.5, ditherSeed: 5,
                 onGainChosen: { _ in chosen.withLock { $0 += 1 } })

        #expect(result.engineRuns == 1)
        #expect(engine.runsStarted == 1)
        #expect(result.outputGain == 0.5)
        #expect(result.clampedSamples == 0)
        #expect(chosen.withLock { $0 } == 0)
        let drums = try samples(layout.temporaryFileURL(for: .drums), .wav16)
        let passA = StemRenderFixtures.expectedStem(.drums, script: script, request: request)
        let worst = zip(passA[0], drums[0]).map { abs(0.5 * $0 - $1) }.max() ?? 1
        #expect(worst <= 1.5001 / 32_767)
    }

    /// A remembered gain that still clips is the re-run: clamp, never run
    /// pass A to choose another.
    @Test func aRememberedGainThatStillClipsIsClampedNotReRun() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("remembered-clip")
        defer { StemLayoutFixtures.remove(directory) }
        let engine = FakeSeparationEngine(script: Self.clippingScript)
        let request = StemRenderFixtures.request(mixIn: directory, frames: 12_000)

        let result = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), persistedGain: 0.9, ditherSeed: 5)

        #expect(result.engineRuns == 1)
        #expect(result.outputGain == 0.9)
        #expect(result.clampedSamples > 0)
    }

    @Test(arguments: [Float.nan, 0, -1, .infinity])
    func anUnusableRememberedGainIsIgnored(_ gain: Float) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("bad-gain")
        defer { StemLayoutFixtures.remove(directory) }
        let engine = FakeSeparationEngine(script: Self.clippingScript)
        let request = StemRenderFixtures.request(mixIn: directory, frames: 6_000)

        let result = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), persistedGain: gain, ditherSeed: 5)

        #expect(result.engineRuns == 2)
        #expect(result.outputGain < 1)
    }
}

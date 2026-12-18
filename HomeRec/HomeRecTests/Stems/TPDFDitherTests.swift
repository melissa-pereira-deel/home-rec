//
//  TPDFDitherTests.swift
//  HomeRecTests
//
//  The 16-bit stem path: triangular dither with the right statistics, rounding
//  rather than truncation, codes that survive the take's own `WAVWriter`
//  unchanged, a tone below one LSB that survives as a tone over white noise,
//  and bytes that a seed reproduces exactly.
//

import Testing
import Foundation
import AVFoundation
@testable import HomeRec

struct TPDFDitherTests {

    // MARK: The noise

    @Test func drawsAreTriangularZeroMeanAndWithinOneLSB() {
        var dither = TPDFDither(seed: 42)
        let count = 400_000
        let bins = 20
        var histogram = [Int](repeating: 0, count: bins)
        var sum = 0.0, sumOfSquares = 0.0
        var smallest: Float = 0, largest: Float = 0
        for _ in 0..<count {
            let d = dither.next()
            smallest = min(smallest, d)
            largest = max(largest, d)
            sum += Double(d)
            sumOfSquares += Double(d) * Double(d)
            histogram[min(Int((d + 1) / 2 * Float(bins)), bins - 1)] += 1
        }

        #expect(smallest > -1 && largest < 1)
        let mean = sum / Double(count)
        #expect(abs(mean) < 0.005)
        // A triangle on (−1, 1) has variance 1/6; a uniform one, 1/3.
        let variance = sumOfSquares / Double(count) - mean * mean
        #expect(abs(variance - 1.0 / 6) < 0.005)
        // Each bin holds the triangle's area over it.
        for bin in 0..<bins {
            let low = -1 + 2 * Double(bin) / Double(bins), high = low + 2 / Double(bins)
            func cdf(_ x: Double) -> Double { x < 0 ? (x + 1) * (x + 1) / 2 : 1 - (1 - x) * (1 - x) / 2 }
            let expected = (cdf(high) - cdf(low)) * Double(count)
            let tolerance = 5 * expected.squareRoot() + 20
            #expect(abs(Double(histogram[bin]) - expected) < tolerance, "bin \(bin)")
        }
    }

    @Test func aSeedGivesTheSameNoiseAndEachStemItsOwn() {
        func draws(_ seed: UInt64) -> [Float] {
            var dither = TPDFDither(seed: seed)
            return (0..<64).map { _ in dither.next() }
        }
        let job = TPDFDither.seed(forJob: UUID(uuidString: "6B1F2C3D-4E5F-4071-8293-A4B5C6D7E8F9")!)
        #expect(job == TPDFDither.seed(forJob: UUID(uuidString: "6B1F2C3D-4E5F-4071-8293-A4B5C6D7E8F9")!))
        #expect(job != TPDFDither.seed(forJob: UUID(uuidString: "6B1F2C3D-4E5F-4071-8293-A4B5C6D7E8FA")!))

        let vocals = TPDFDither.seed(job, stem: .vocals)
        #expect(draws(vocals) == draws(TPDFDither.seed(job, stem: .vocals)))
        #expect(draws(vocals) != draws(TPDFDither.seed(job, stem: .drums)))
        #expect(draws(vocals) != draws(TPDFDither.seed(job &+ 1, stem: .vocals)))
    }

    // MARK: Quantisation

    @Test func codesAreRoundedNotTruncatedAndClampedSymmetrically() {
        let lsb: Float = 1 / 32_767
        #expect(TPDFDither.pcm16Code(0.4 * lsb, dither: 0) == 0)
        #expect(TPDFDither.pcm16Code(0.6 * lsb, dither: 0) == 1)
        // Truncation toward zero would give 0 here, and 1 for the next one.
        #expect(TPDFDither.pcm16Code(-0.6 * lsb, dither: 0) == -1)
        #expect(TPDFDither.pcm16Code(1.4 * lsb, dither: 0) == 1)
        #expect(TPDFDither.pcm16Code(0.2 * lsb, dither: 0.5) == 1)
        #expect(TPDFDither.pcm16Code(2, dither: 0) == 32_767)
        #expect(TPDFDither.pcm16Code(-2, dither: -0.9) == -32_767)
        #expect(TPDFDither.pcm16Code(1, dither: 0.9) == 32_767)
    }

    /// Every code the stems can hold goes through the real take writer and
    /// comes back out of the file unchanged.
    @Test func everyCodeSurvivesTheTakeWriterExactly() throws {
        let directory = try StemLayoutFixtures.makeDirectory("codes")
        defer { StemLayoutFixtures.remove(directory) }
        let url = directory.appendingPathComponent("codes.wav")
        let codes = Array(Int16(-32_767)...Int16(32_767))

        let writer = WAVWriter()
        try writer.createFile(at: url, sampleRate: 48_000, channels: 1)
        let buffer = SampleBufferFixtures.makePCMBuffer(
            channels: 1, frames: codes.count, sampleRate: 48_000, interleaved: false
        ) { _, frame in TPDFDither.wavWriterInput(for: codes[frame]) }
        try writer.writeBuffer(buffer)
        try writer.finalize()

        let written = try StemRenderFixtures.pcm16Codes(url)
        #expect(written.count == codes.count)
        let mismatches = zip(codes, written).filter { $0 != $1 }
        #expect(mismatches.isEmpty, "first mismatches: \(mismatches.prefix(5))")
    }

    // MARK: A tone below one LSB

    /// −100 dBFS at 1 kHz: a third of an LSB. Truncated by the take writer it
    /// is gone; rounded with TPDF it is there at its level, over white noise
    /// of the expected power.
    @Test func aToneAtAThirdOfAnLSBSurvivesTheStemPathAndVanishesWhenTruncated() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("tone")
        defer { StemLayoutFixtures.remove(directory) }
        let rate = 48_000.0
        let amplitude = Float(pow(10.0, -100.0 / 20))
        let tone: FakeSeparationEngine.MixSource = { request, start, frames in
            let samples = (0..<frames).map { offset in
                amplitude * Float(sin(2 * .pi * 1_000 * Double(start + Int64(offset)) / rate))
            }
            return Array(repeating: samples, count: request.channelCount)
        }

        // Truncated by the take writer: the dead zone.
        let truncated = directory.appendingPathComponent("truncated.wav")
        let writer = WAVWriter()
        try writer.createFile(at: truncated, sampleRate: rate, channels: 2)
        let request = StemRenderFixtures.request(mixIn: directory, frames: 48_000)
        let mix = tone(request, 0, 48_000)
        try writer.writeBuffer(SampleBufferFixtures.makePCMBuffer(
            channels: 2, frames: 48_000, sampleRate: rate, interleaved: false
        ) { channel, frame in mix[channel][frame] })
        try writer.finalize()
        #expect(try StemRenderFixtures.pcm16Codes(truncated).allSatisfy { $0 == 0 })

        // Through the stem path.
        var script = FakeSeparationEngine.Script()
        script.gains = [.vocals: 1]
        let engine = FakeSeparationEngine(script: script, mixSource: tone)
        let layout = try StemRenderFixtures.layout(for: request, format: .wav)
        let job = StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
        _ = try await job.run(request, layout: layout, ditherSeed: 7)

        let interleaved = try StemRenderFixtures.pcm16Codes(layout.temporaryFileURL(for: .vocals))
        let left = stride(from: 0, to: interleaved.count, by: 2).map { Double(interleaved[$0]) }
        #expect(left.count == 48_000)
        #expect(left.contains { $0 != 0 })

        // The tone's level, from one DFT bin (exactly 1000 cycles in the window).
        let expectedLSB = Double(amplitude) * 32_767
        var re = 0.0, im = 0.0
        for (n, x) in left.enumerated() {
            let phase = 2 * Double.pi * 1_000 * Double(n) / rate
            re += x * cos(phase)
            im -= x * sin(phase)
        }
        let measuredLSB = 2 * (re * re + im * im).squareRoot() / Double(left.count)
        #expect(abs(20 * log10(measuredLSB / expectedLSB)) <= 1)

        // What is left is the dither's white noise: rounding (1/12) plus TPDF
        // (1/6) is 1/4 LSB², with no correlation from one sample to the next.
        let residual = left.enumerated().map { n, x in
            x - expectedLSB * sin(2 * .pi * 1_000 * Double(n) / rate)
        }
        let power = residual.reduce(0) { $0 + $1 * $1 } / Double(residual.count)
        #expect(abs(power - 0.25) < 0.02)
        for lag in 1...8 {
            var correlation = 0.0
            for n in lag..<residual.count { correlation += residual[n] * residual[n - lag] }
            correlation /= Double(residual.count - lag) * power
            #expect(abs(correlation) < 0.03, "lag \(lag)")
        }
    }

    // MARK: Reproducibility

    @Test func theSameSeedWritesTheSameBytesAndAnotherSeedDoesNot() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("seed")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 20_000)

        func render(seed: UInt64) async throws -> [StemKind: Data] {
            let layout = try StemRenderFixtures.layout(for: request, format: .wav)
            defer { layout.discardTemporaryDirectory() }
            let job = StemRenderJob(engine: FakeSeparationEngine(), availableBytes: StemRenderFixtures.plentyOfSpace)
            _ = try await job.run(request, layout: layout, ditherSeed: seed)
            var files: [StemKind: Data] = [:]
            for stem in layout.stems { files[stem] = try Data(contentsOf: layout.temporaryFileURL(for: stem)) }
            return files
        }

        let first = try await render(seed: 99)
        let again = try await render(seed: 99)
        let other = try await render(seed: 100)
        #expect(first == again)
        for stem in StemKind.standardSet {
            #expect(first[stem] != other[stem], "\(stem)")
        }
    }
}

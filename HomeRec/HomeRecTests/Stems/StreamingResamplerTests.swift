//
//  StreamingResamplerTests.swift
//  HomeRecTests
//
//  BL-189f2: stems must come back at the take's rate with exactly the take's
//  length and alignment, so they drop into a DAW at 0:00 and end on the take's
//  last frame.
//
//  Thresholds follow the review's rulings: the gates are alignment, exact
//  length, spurious products, passband flatness and a noise null below 18 kHz
//  (not a single round-trip null, which is ill-posed near the 44.1 kHz
//  transition band), and each threshold sits at least 10 dB inside the value
//  measured on the development Mac and at least 20 dB outside the nearest
//  mutation. Both numbers are written next to each threshold; they will be
//  re-set from a measurement on the reference hardware.
//

import Testing
import AVFoundation
@testable import HomeRec

struct StreamingResamplerTests {

    private typealias M = ResamplerMeasurements

    private static func log(_ name: String, _ value: Double) {
        print("[f2-metric] \(name) = \(String(format: "%.4f", value))")
    }

    // MARK: - Identity bypass

    @Test("Equal rates bypass the converter and are bit-exact", arguments: [44_100.0, 48_000.0])
    func identityIsBitExact(rate: Double) throws {
        let resampler = try StreamingResampler(fromSampleRate: rate, toSampleRate: rate)
        #expect(resampler.isIdentity)

        let input = [M.bandLimitedNoise(seed: 7, frames: 30_011, sampleRate: rate, cutoff: 17_000),
                     M.bandLimitedNoise(seed: 8, frames: 30_011, sampleRate: rate, cutoff: 17_000)]
        let output = try M.run(resampler, input, blockSizes: [1, 4096, 333, 10_000])

        #expect(output[0].count == input[0].count)
        #expect(output[0].map(\.bitPattern) == input[0].map(\.bitPattern))
        #expect(output[1].map(\.bitPattern) == input[1].map(\.bitPattern))
    }

    /// Quality `.min` and the `Normal` algorithm both still measure ≥ 137 dB
    /// below the tone here (−137.6 and −139.2 dBc worst case, against −152.8
    /// for these settings), inside 20 dB of the real value, so no fidelity
    /// threshold can tell them apart. The settings are pinned directly instead.
    @Test("Different rates build one mastering-grade, zero-latency converter")
    func converterSettings() throws {
        for (from, to) in [(48_000.0, 44_100.0), (44_100.0, 48_000.0)] {
            let resampler = try StreamingResampler(fromSampleRate: from, toSampleRate: to)
            #expect(!resampler.isIdentity)
            let settings = try #require(resampler.converterSettings)
            #expect(settings.quality == AVAudioQuality.max.rawValue)
            #expect(settings.algorithm == AVSampleRateConverterAlgorithm_Mastering)
            #expect(settings.primeMethod == .normal)
        }
        #expect(try StreamingResampler(fromSampleRate: 44_100, toSampleRate: 44_100).converterSettings == nil)
    }

    // MARK: - Exact length

    /// Includes lengths shorter than the converter's filter (≈ 600 frames),
    /// awkward ones around the 160:147 ratio, a prime and a long one.
    private static let lengths = [1, 2, 47, 160, 599, 48_000, 104_729, 441_001, 1_440_000]

    @Test("Each leg delivers exactly round(N · to/from) frames", arguments: lengths)
    func legLengthIsExact(frames: Int) throws {
        for (from, to) in [(48_000.0, 44_100.0), (44_100.0, 48_000.0)] {
            let resampler = try StreamingResampler(fromSampleRate: from, toSampleRate: to)
            let input = [M.tone(frequency: 1_000, sampleRate: from, frames: frames, amplitude: 0.5),
                         M.tone(frequency: 1_500, sampleRate: from, frames: frames, amplitude: 0.5)]
            let output = try M.run(resampler, input, blockSizes: [4096, 17])
            let expected = Int((Double(frames) * to / from).rounded())
            #expect(output[0].count == expected, "\(from)→\(to), N = \(frames)")
            #expect(output[1].count == expected)
        }
    }

    @Test("The round trip returns exactly the take's frame count", arguments: lengths)
    func roundTripLengthIsExact(frames: Int) throws {
        let input = [M.tone(frequency: 1_000, sampleRate: 48_000, frames: frames, amplitude: 0.5),
                     M.tone(frequency: 1_500, sampleRate: 48_000, frames: frames, amplitude: 0.5)]
        let (_, back) = try M.roundTrip(input)
        #expect(back[0].count == frames)
        #expect(back[1].count == frames)
    }

    @Test("An explicit output length is honoured even when it is shorter or longer than the ratio")
    func explicitLengthTrimsAndPads() throws {
        let input = [[Float](repeating: 0.25, count: 1_000), [Float](repeating: -0.5, count: 1_000)]

        let shorter = try StreamingResampler(fromSampleRate: 48_000, toSampleRate: 48_000, outputFrameCount: 600)
        let trimmed = try M.run(shorter, input, blockSizes: [512])
        #expect(trimmed[0] == [Float](repeating: 0.25, count: 600))
        #expect(trimmed[1] == [Float](repeating: -0.5, count: 600))

        let longer = try StreamingResampler(fromSampleRate: 48_000, toSampleRate: 48_000, outputFrameCount: 1_003)
        let padded = try M.run(longer, input, blockSizes: [512])
        #expect(padded[0] == [Float](repeating: 0.25, count: 1_000) + [0, 0, 0])
        #expect(padded[1] == [Float](repeating: -0.5, count: 1_000) + [0, 0, 0])
    }

    @Test("finish() drains the converter's tail rather than padding with silence")
    func finishDrainsTail() throws {
        let frames = 48_000
        let resampler = try StreamingResampler(fromSampleRate: 48_000, toSampleRate: 44_100)
        let input = [M.tone(frequency: 1_000, sampleRate: 48_000, frames: frames, amplitude: 0.5),
                     M.tone(frequency: 1_500, sampleRate: 48_000, frames: frames, amplitude: 0.5)]
        let output = try M.run(resampler, input)

        // The last 256 frames sit inside the converter's filter until
        // end-of-stream; a stage that skipped the drain would pad them with
        // zeros. Measured +0.05 dB re the tone's RMS; without the drain,
        // −231 dB (silence). Threshold −10 dB.
        for channel in 0..<2 {
            let tail = output[channel].suffix(256)
            let rms = (tail.map { Double($0 * $0) }.reduce(0, +) / Double(tail.count)).squareRoot()
            let toneRMS = 0.5 / 2.0.squareRoot()
            let level = 20 * log10(max(rms, 1e-12) / toneRMS)
            Self.log("tail level re tone, channel \(channel) (dB)", level)
            #expect(level > -10, "channel \(channel)")
        }
    }

    // MARK: - Chunking independence

    @Test("Block size does not change the output")
    func chunkingIndependence() throws {
        let input = [M.bandLimitedNoise(seed: 11, frames: 48_000, sampleRate: 48_000, cutoff: 17_000),
                     M.bandLimitedNoise(seed: 12, frames: 48_000, sampleRate: 48_000, cutoff: 17_000)]
        let reference = try M.roundTrip(input, blockSizes: [48_000])
        for sizes in [[1], [4096], [7, 1_000, 13], [47_999]] {
            let other = try M.roundTrip(input, blockSizes: sizes)
            #expect(other.model[0].map(\.bitPattern) == reference.model[0].map(\.bitPattern), "\(sizes)")
            #expect(other.model[1].map(\.bitPattern) == reference.model[1].map(\.bitPattern), "\(sizes)")
            #expect(other.back[0].map(\.bitPattern) == reference.back[0].map(\.bitPattern), "\(sizes)")
            #expect(other.back[1].map(\.bitPattern) == reference.back[1].map(\.bitPattern), "\(sizes)")
        }
    }

    // MARK: - Alignment

    /// Each channel gets its impulse at a different frame, so a swapped or
    /// duplicated channel puts a peak in the wrong place.
    @Test("An impulse at frame 123 457 comes back at frame 123 457")
    func impulseKeepsItsPosition() throws {
        let positions = [123_457, 100_003]
        let input = positions.map { M.impulse(at: $0, frames: 240_000) }
        let (model, back) = try M.roundTrip(input)

        // Measured, both channels: peak at exactly the input frame, refined
        // error 0.000 (round trip) and ≤ 0.103 sample (48 → 44.1 leg). With
        // `primeMethod = .none` the impulse lands 1 259 frames late. Channels
        // swapped in the stage: 21 548 frames off on the leg (the round trip
        // swaps twice and hides it, which is why the leg is checked too).
        // Channel 0 copied into both: 23 454 frames off. Threshold 0.5 sample.
        for (channel, position) in positions.enumerated() {
            let returned = M.peakPosition(back[channel])
            let returnedError = abs(returned.refined - Double(position))
            Self.log("round-trip impulse alignment error, channel \(channel) (samples)", returnedError)
            #expect(returned.index == position, "channel \(channel)")
            #expect(returnedError <= 0.5, "channel \(channel)")

            let atModelRate = M.peakPosition(model[channel])
            let modelError = abs(atModelRate.refined - Double(position) * 44_100 / 48_000)
            Self.log("48→44.1 impulse alignment error, channel \(channel) (samples)", modelError)
            #expect(modelError <= 0.5, "channel \(channel)")
        }
    }

    // MARK: - Passband and spurious products

    /// (left, right): a different tone on each channel, so a swapped or
    /// duplicated channel reads as a missing tone and a spurious one.
    private static let tonePairs: [(Double, Double)] = [
        (20, 25), (100, 90), (1_000, 1_250), (5_000, 4_500), (10_000, 11_000), (15_000, 13_500), (18_000, 17_000),
    ]

    @Test("Tones keep their level within ±0.01 dB and carry no spurious products above −90 dB",
          arguments: tonePairs)
    func toneFidelity(left: Double, right: Double) throws {
        let frames = 336_000 // 7 s at 48 kHz: room for a centred 2^18-point FFT at 44.1 kHz.
        let amplitude = pow(10, -1.0 / 20)
        let frequencies = [left, right]
        let input = frequencies.map { M.tone(frequency: $0, sampleRate: 48_000, frames: frames, amplitude: amplitude) }
        let (model, back) = try M.roundTrip(input)

        let interior48 = 24_000..<(frames - 24_000)
        let interior44 = 22_050..<(model[0].count - 22_050)
        for (channel, frequency) in frequencies.enumerated() {
            let reference = M.toneAmplitude(input[channel], frequency: frequency, sampleRate: 48_000, range: interior48)
            let roundTripGain = 20 * log10(
                M.toneAmplitude(back[channel], frequency: frequency, sampleRate: 48_000, range: interior48) / reference)
            let legGain = 20 * log10(
                M.toneAmplitude(model[channel], frequency: frequency, sampleRate: 44_100, range: interior44) / reference)
            let roundTripSpurious = M.spuriousLevel(back[channel], frequency: frequency, sampleRate: 48_000)
            let legSpurious = M.spuriousLevel(model[channel], frequency: frequency, sampleRate: 44_100)
            let label = "\(Int(frequency)) Hz, channel \(channel)"
            Self.log("\(label) round-trip gain (dB)", roundTripGain)
            Self.log("\(label) 48→44.1 gain (dB)", legGain)
            Self.log("\(label) round-trip spurious (dBc)", roundTripSpurious)
            Self.log("\(label) 48→44.1 spurious (dBc)", legSpurious)

            // Measured, all fourteen tones, both directions: |gain| < 0.0001 dB
            // and spurious ≤ −150.3 dBc. A converter reset between blocks
            // reads −28 to −68 dB gain error and spurious products above the
            // tone; swapped or duplicated channels lose the tone entirely
            // (gain ≤ −157 dB) and read the other channel's tone as a spurious
            // product ≥ +157 dBc; a swap shows on the 48 → 44.1 leg, since the
            // round trip swaps twice. Thresholds: ±0.01 dB, −90 dBc.
            #expect(abs(roundTripGain) <= 0.01, "\(label)")
            #expect(abs(legGain) <= 0.01, "\(label)")
            #expect(roundTripSpurious <= -90, "\(label)")
            #expect(legSpurious <= -90, "\(label)")
        }
    }

    // MARK: - Noise null

    @Test("Band-limited noise below 18 kHz nulls against the original")
    func noiseNull() throws {
        let frames = 240_000
        let input = [M.bandLimitedNoise(seed: 189, frames: frames, sampleRate: 48_000, cutoff: 17_000),
                     M.bandLimitedNoise(seed: 190, frames: frames, sampleRate: 48_000, cutoff: 17_000)]
        let (_, back) = try M.roundTrip(input)

        let edge = 2_400 // 50 ms
        for channel in 0..<2 {
            let interior = M.nullDepth(reference: input[channel], measured: back[channel], range: edge..<(frames - edge))
            let whole = M.nullDepth(reference: input[channel], measured: back[channel], range: 0..<frames)
            Self.log("noise null, interior, channel \(channel) (dB)", interior)
            Self.log("noise null, whole take, channel \(channel) (dB)", whole)
            // Measured 143.8 dB inside the first and last 50 ms on both
            // channels, 62.4 / 68.0 dB over the whole take: the abrupt start and end
            // of the noise carry energy above 20 kHz that the 44.1 kHz leg
            // removes, so the edges are excluded from the main gate.
            // Mutations: converter reset per block −2.4 dB, `primeMethod =
            // .none` −3.0 dB, no end-of-stream drain 25.6 dB (whole), channel 0
            // copied into both −3.2 dB on channel 1 (a swap is undone by the
            // second leg; the impulse and tone tests catch it on the first).
            // Thresholds: 60 dB interior, 50 dB whole.
            #expect(interior >= 60, "channel \(channel)")
            #expect(whole >= 50, "channel \(channel)")
        }
    }

    // MARK: - Failure paths

    @Test("Unsupported rates and channel counts are refused at construction")
    func unsupportedFormats() {
        #expect(throws: StreamingResamplerError.unsupportedFormat(sampleRate: 22_050, channels: 2)) {
            try StreamingResampler(fromSampleRate: 22_050, toSampleRate: 44_100)
        }
        #expect(throws: StreamingResamplerError.unsupportedFormat(sampleRate: 96_000, channels: 2)) {
            try StreamingResampler(fromSampleRate: 48_000, toSampleRate: 96_000)
        }
        #expect(throws: StreamingResamplerError.unsupportedFormat(sampleRate: 48_000, channels: 1)) {
            try StreamingResampler(fromSampleRate: 48_000, toSampleRate: 44_100, channels: 1)
        }
        #expect(throws: StreamingResamplerError.invalidOutputFrameCount(-1)) {
            try StreamingResampler(fromSampleRate: 48_000, toSampleRate: 44_100, outputFrameCount: -1)
        }
    }

    @Test("A block in the wrong format is refused")
    func wrongBlockFormat() throws {
        let resampler = try StreamingResampler(fromSampleRate: 48_000, toSampleRate: 44_100)
        let wrongRate = SampleBufferFixtures.makePCMBuffer(
            channels: 2, frames: 64, sampleRate: 44_100, interleaved: false) { _, _ in 0 }
        let mono = SampleBufferFixtures.makePCMBuffer(
            channels: 1, frames: 64, sampleRate: 48_000, interleaved: false) { _, _ in 0 }
        #expect(throws: StreamingResamplerError.formatMismatch) { try resampler.process(wrongRate) }
        #expect(throws: StreamingResamplerError.formatMismatch) { try resampler.process(mono) }
    }

    @Test("Nothing is accepted after finish()")
    func useAfterFinish() throws {
        let resampler = try StreamingResampler(fromSampleRate: 48_000, toSampleRate: 44_100)
        _ = try resampler.finish()
        let block = SampleBufferFixtures.makePCMBuffer(
            channels: 2, frames: 64, sampleRate: 48_000, interleaved: false) { _, _ in 0 }
        #expect(throws: StreamingResamplerError.alreadyFinished) { try resampler.process(block) }
        #expect(throws: StreamingResamplerError.alreadyFinished) { try resampler.finish() }
    }
}

//
//  HTDemucsSpectrogramTests.swift
//  HomeRecTests
//
//  BL-189f1: the STFT/iSTFT and CaC packing against Demucs's own `_spec`,
//  `_magnitude`, `_mask` and `_ispec` (fixtures from
//  `tools/stems/python/f1_make_dsp_fixtures.py`).
//

import Testing
import Foundation
@testable import HomeRec

struct HTDemucsSpectrogramTests {

    /// Gate for agreement with PyTorch, and for the band-limited round trip.
    /// Ruling #10: at least 10 dB below the measured value and at least 20 dB
    /// above the nearest mutation. Measured 2026-12-17 (Apple Silicon, FP32):
    /// forward 135.3–136.8 dB, inverse 133.7–135.1 dB, interior round trip
    /// 137.0 dB. Nearest mutation: a symmetric instead of periodic Hann window,
    /// 71.3 dB at nfft 4096 (41.9 dB at 256). 100 dB sits 33.7 dB under the
    /// lowest measurement and 28.7 dB over that mutation.
    static let parityThresholdDB = 100.0


    // MARK: - Forward

    @Test("Forward STFT matches HTDemucs._spec + _magnitude", arguments: [
        "spec_small", "spec_tiny", "spec_htdemucs_tiny", "spec_htdemucs_short", "spec_htdemucs_segment",
    ])
    func forwardMatchesDemucs(name: String) throws {
        let ref = try #require(try F1Fixtures.reference().spectrograms[name])
        let expected = try F1Fixtures.floats(ref.file)
        let actual = try forwardSelection(ref)
        let snr = F1Fixtures.snrDB(reference: expected, test: actual)
        #expect(snr >= Self.parityThresholdDB, "\(name): \(snr) dB")
    }

    /// Runs the Swift forward transform on the fixture's regenerated input and
    /// picks the same bins and frames the script stored.
    private func forwardSelection(_ ref: F1Fixtures.Spectrogram) throws -> [Float] {
        let config = F1Fixtures.config(nfft: ref.nfft, hop: ref.hop)
        let spectrogram = try HTDemucsSpectrogram(config: config, reservingLength: ref.length)
        let input = F1Fixtures.signal(channels: 2, length: ref.length, seed: ref.seed)
        var cac = [Float](repeating: .nan, count: spectrogram.cacCount(forLength: ref.length))
        input.withUnsafeBufferPointer { x in
            cac.withUnsafeMutableBufferPointer { spectrogram.forward(x, length: ref.length, into: $0) }
        }
        try #require(cac.count == ref.shape.reduce(1, *), "CaC size differs from torch's")
        // Read with torch's own C-order indexing of [2C, F, T], not `CaCLayout`, so a
        // layout bug cannot agree with itself.
        let (bins, frames) = (ref.shape[1], ref.shape[2])
        var out = [Float]()
        for channel in 0..<4 {
            for f in ref.binRanges.map(F1Fixtures.expand) ?? Array(0..<bins) {
                for t in ref.frames ?? Array(0..<frames) {
                    out.append(cac[(channel * bins + f) * frames + t])
                }
            }
        }
        return out
    }

    // MARK: - Inverse

    @Test("Inverse STFT matches HTDemucs._mask + _ispec on arbitrary CaC input", arguments: [
        "ispec_small", "ispec_htdemucs_short", "ispec_htdemucs_segment",
    ])
    func inverseMatchesDemucs(name: String) throws {
        let ref = try #require(try F1Fixtures.reference().spectrograms[name])
        let expected = try F1Fixtures.floats(ref.file)
        let config = F1Fixtures.config(nfft: ref.nfft, hop: ref.hop)
        let spectrogram = try HTDemucsSpectrogram(config: config, reservingLength: ref.length)
        let stems = ref.shape[0]
        let cac = F1Fixtures.lcg(seed: ref.seed, count: ref.shape.reduce(1, *))
        let samples = ref.sampleRanges.map(F1Fixtures.expand) ?? Array(0..<ref.length)

        var actual = [Float]()
        var output = [Float](repeating: .nan, count: 2 * ref.length)
        for stem in ref.stems ?? Array(0..<stems) {
            cac.withUnsafeBufferPointer { spec in
                output.withUnsafeMutableBufferPointer {
                    spectrogram.inverse(spec, stem: stem, length: ref.length, into: $0)
                }
            }
            for c in 0..<2 {
                for n in samples { actual.append(output[c * ref.length + n]) }
            }
        }
        let snr = F1Fixtures.snrDB(reference: expected, test: actual)
        #expect(snr >= Self.parityThresholdDB, "\(name): \(snr) dB")
    }

    // MARK: - Round trip

    /// Demucs's framing is not a perfect-reconstruction pair: it drops the Nyquist
    /// bin and crops two edge frames, so white noise round-trips at only 8.0–33.7 dB
    /// in PyTorch itself. The interior of a band-limited signal must come back
    /// exactly.
    @Test("inverse(forward(x)) is the identity away from the edges", arguments: [20_000, 66_150, 343_980])
    func roundTripInterior(length: Int) throws {
        let spectrogram = try HTDemucsSpectrogram(config: .htdemucs, reservingLength: length)
        let x = Self.bandLimited(length: length)
        let y = roundTrip(spectrogram, x, length: length)
        let edge = SpectrogramConfig.htdemucs.nfft
        var interiorX = [Float](), interiorY = [Float]()
        for c in 0..<2 {
            interiorX += x[(c * length + edge)..<(c * length + length - edge)]
            interiorY += y[(c * length + edge)..<(c * length + length - edge)]
        }
        let snr = F1Fixtures.snrDB(reference: interiorX, test: interiorY)
        #expect(snr >= Self.parityThresholdDB, "length \(length): \(snr) dB")
    }

    /// The whole-signal round trip, edges and lost Nyquist energy included, must
    /// reproduce Demucs's own `_ispec(_spec(x))` sample by sample: the lossy edges
    /// (the first and last 1536 samples) are stored in full. Gate: the parity
    /// threshold. Measured 135.0–138.2 dB; nearest mutation (symmetric Hann)
    /// 73.1 dB, then a reflect pad that repeats the edge sample at 52.7 dB.
    @Test("Whole-signal round trip equals PyTorch's, edges included", arguments: [
        "spec_tiny", "spec_htdemucs_tiny", "spec_htdemucs_segment",
    ])
    func roundTripMatchesTorch(name: String) throws {
        let ref = try #require(try F1Fixtures.reference().spectrograms[name])
        let expected = try F1Fixtures.floats(try #require(ref.roundTripFile))
        let spectrogram = try HTDemucsSpectrogram(config: F1Fixtures.config(nfft: ref.nfft, hop: ref.hop))
        let x = F1Fixtures.signal(channels: 2, length: ref.length, seed: ref.seed)
        let y = roundTrip(spectrogram, x, length: ref.length)
        let ranges = try #require(ref.roundTripRanges)
        let samples = ranges.isEmpty ? Array(0..<ref.length) : F1Fixtures.expand(ranges)
        let actual = (0..<2).flatMap { c in samples.map { y[c * ref.length + $0] } }
        let snr = F1Fixtures.snrDB(reference: expected, test: actual)
        #expect(snr >= Self.parityThresholdDB, "\(name): \(snr) dB")
    }

    private func roundTrip(_ spectrogram: HTDemucsSpectrogram, _ x: [Float], length: Int) -> [Float] {
        var cac = [Float](repeating: .nan, count: spectrogram.cacCount(forLength: length))
        var y = [Float](repeating: .nan, count: x.count)
        x.withUnsafeBufferPointer { input in
            cac.withUnsafeMutableBufferPointer { spectrogram.forward(input, length: length, into: $0) }
        }
        cac.withUnsafeBufferPointer { spec in
            y.withUnsafeMutableBufferPointer { spectrogram.inverse(spec, stem: 0, length: length, into: $0) }
        }
        return y
    }

    /// Stereo sines well below Nyquist (≤ 15 kHz at 44.1 kHz), different per channel.
    static func bandLimited(length: Int) -> [Float] {
        let tones: [[(Double, Double)]] = [
            [(0.30, 997.0), (0.20, 4321.5), (0.10, 15_000.0)],
            [(0.40, 251.3), (0.15, 7777.7), (0.05, 12_345.6)],
        ]
        return tones.flatMap { channel in
            (0..<length).map { n in
                Float(channel.reduce(0.0) { $0 + $1.0 * sin(2 * .pi * $1.1 * Double(n) / 44_100) })
            }
        }
    }

    // MARK: - CaC layout

    @Test("CaC packing and unpacking use torch's channel order (L.re, L.im, R.re, R.im)")
    func cacLayoutMatchesTorch() throws {
        let ref = try F1Fixtures.reference().cacLayout
        let layout = CaCLayout(audioChannels: ref.channels, bins: ref.bins, frames: ref.frames)

        // _magnitude: labelled complex z[c, f, t] = v − (v + 0.5)i, v = 100c + 10f + t.
        for c in 0..<ref.channels {
            for f in 0..<ref.bins {
                for t in 0..<ref.frames {
                    let v = Float(100 * c + 10 * f + t)
                    #expect(ref.packed[layout.index(channel: c, part: .real, bin: f, frame: t)] == v)
                    #expect(ref.packed[layout.index(channel: c, part: .imaginary, bin: f, frame: t)] == -v - 0.5)
                }
            }
        }
        // _mask: a 5-D tensor whose values are their own flat indices, unpacked to
        // complex [S, C, F, T]; the layout must name the same element.
        for s in 0..<ref.sources {
            for c in 0..<ref.channels {
                for f in 0..<ref.bins {
                    for t in 0..<ref.frames {
                        let k = ((s * ref.channels + c) * ref.bins + f) * ref.frames + t
                        #expect(Float(layout.index(source: s, channel: c, part: .real, bin: f, frame: t)) == ref.unpackedReal[k])
                        #expect(Float(layout.index(source: s, channel: c, part: .imaginary, bin: f, frame: t)) == ref.unpackedImag[k])
                    }
                }
            }
        }
    }

    @Test("Packing is a bijection: every element of every source has exactly one slot")
    func cacLayoutIsABijection() {
        let layout = CaCLayout(audioChannels: 2, bins: 5, frames: 3)
        let sources = 4
        var seen = [Int](repeating: 0, count: sources * layout.countPerSource)
        for s in 0..<sources {
            for c in 0..<2 {
                for part in [CaCLayout.Part.real, .imaginary] {
                    for f in 0..<5 {
                        for t in 0..<3 { seen[layout.index(source: s, channel: c, part: part, bin: f, frame: t)] += 1 }
                    }
                }
            }
        }
        #expect(seen.allSatisfy { $0 == 1 })
    }

    @Test("HTDemucs shapes and strides match the model I/O contract (ruling #8)")
    func contractShapes() throws {
        let spectrogram = try HTDemucsSpectrogram(config: .htdemucs)
        let layout = spectrogram.layout(forLength: SpectrogramConfig.htdemucs.segmentFrames)
        #expect(layout.inputShape == [1, 4, 2048, 336])
        #expect(layout.outputShape(sources: 4) == [1, 4, 4, 2048, 336])
        #expect(CaCLayout.contiguousStrides(layout.inputShape) == [4 * 2048 * 336, 2048 * 336, 336, 1])
        #expect(SpectrogramConfig.htdemucs.segmentSpectrogramFrames == 336)
        #expect(SpectrogramConfig.htdemucs.stride == 257_985)
    }

    // MARK: - Allocation

    @Test("No scratch grows after the first segment")
    func noScratchGrowthPerSegment() throws {
        let length = SpectrogramConfig.htdemucs.segmentFrames
        // Reserve less than a segment so the first call has to grow, proving the counter works.
        let spectrogram = try HTDemucsSpectrogram(config: .htdemucs, reservingLength: 1024)
        let x = F1Fixtures.signal(channels: 2, length: length, seed: 5)
        _ = roundTrip(spectrogram, x, length: length)
        let grown = spectrogram.scratchGrowthCount
        let capacity = spectrogram.scratchCapacity
        #expect(grown > 0)

        for _ in 0..<2 { _ = roundTrip(spectrogram, x, length: length) }
        #expect(spectrogram.scratchGrowthCount == grown)
        #expect(spectrogram.scratchCapacity == capacity)
    }

    @Test("Reserving the model's segment up front means even the first segment allocates nothing")
    func defaultReservationCoversASegment() throws {
        let spectrogram = try HTDemucsSpectrogram(config: .htdemucs)
        let length = SpectrogramConfig.htdemucs.segmentFrames
        _ = roundTrip(spectrogram, F1Fixtures.signal(channels: 2, length: length, seed: 6), length: length)
        #expect(spectrogram.scratchGrowthCount == 0)
    }

    // MARK: - Configuration

    @Test("Configurations the DSP cannot run are rejected before any audio")
    func invalidConfigurations() {
        func rejects(_ change: (inout SpectrogramConfig) -> Void, _ expected: SpectrogramConfig.Invalid) {
            var config = SpectrogramConfig.htdemucs
            change(&config)
            #expect(throws: expected) { try HTDemucsSpectrogram(config: config) }
        }
        rejects({ $0.nfft = 1000; $0.hop = 250 }, .unsupportedFFTSize(1000))
        rejects({ $0.hop = 512 }, .hopMustBeQuarterOfFFT(nfft: 4096, hop: 512))
        rejects({ $0.overlap = 1 }, .outOfRange("overlap"))
        rejects({ $0.transitionPower = 0.5 }, .outOfRange("transitionPower"))
        rejects({ $0.segmentFrames = 0 }, .nonPositive("segmentFrames"))
        #expect(throws: Never.self) { try SpectrogramConfig.htdemucs.validate() }
    }
}

//
//  SCFormerSpectrogramTests.swift
//  HomeRecTests
//
//  BL-189n2: SC-Former's STFT and inverse against upstream's own code, on the
//  synthetic inputs of `F1Fixtures`. The expected values are written by
//  `tools/stems/python/scformer_make_dsp_fixtures.py`; no weights are involved.
//

import Foundation
import Testing
@testable import HomeRec

struct SCFormerSpectrogramTests {

    /// Measured 134.1–140.0 dB. A periodic Hann window, the likeliest mistake,
    /// gives 42 dB at worst.
    private static let parityThresholdDB = 100.0

    private struct Reference: Decodable {
        let spectrograms: [String: F1Fixtures.Spectrogram]
    }

    private static func reference(_ name: String) throws -> F1Fixtures.Spectrogram {
        let data = try Data(contentsOf: F1Fixtures.url(of: "scformer_dsp_reference.json"))
        return try #require(JSONDecoder().decode(Reference.self, from: data).spectrograms[name])
    }

    private static func config(_ ref: F1Fixtures.Spectrogram) -> SpectrogramConfig {
        config(nfft: ref.nfft, segmentFrames: ref.length)
    }

    private static func config(nfft: Int, segmentFrames: Int) -> SpectrogramConfig {
        var config = F1Fixtures.config(nfft: nfft, hop: nfft / 4)
        config.segmentFrames = segmentFrames
        config.framing = .scformer
        return config
    }

    private static func forward(_ transform: SCFormerSpectrogram, _ x: [Float]) -> [Float] {
        let config = transform.config
        var cac = [Float](repeating: .nan, count: config.cacChannels * config.frequencyBins * config.segmentSpectrogramFrames)
        x.withUnsafeBufferPointer { input in
            cac.withUnsafeMutableBufferPointer { transform.forward(input, length: config.segmentFrames, into: $0) }
        }
        return cac
    }

    private static func inverse(_ transform: SCFormerSpectrogram, _ cac: [Float], stem: Int) -> [Float] {
        let length = transform.config.segmentFrames
        var y = [Float](repeating: .nan, count: 2 * length)
        cac.withUnsafeBufferPointer { spec in
            y.withUnsafeMutableBufferPointer { transform.inverse(spec, stem: stem, length: length, into: $0) }
        }
        return y
    }

    // MARK: - Parity

    @Test(arguments: ["spec_even", "spec_odd", "spec_tiny", "spec_segment"])
    func forwardMatchesUpstream(name: String) throws {
        let ref = try Self.reference(name)
        let transform = try SCFormerSpectrogram(config: Self.config(ref))
        #expect(transform.config.segmentSpectrogramFrames == ref.shape[2], "the model's T")

        let cac = Self.forward(transform, F1Fixtures.signal(channels: 2, length: ref.length, seed: ref.seed))

        try #require(cac.count == ref.shape.reduce(1, *))
        // Indexed as torch does, not through `CaCLayout`, so a mistake there shows.
        let (bins, frames) = (ref.shape[1], ref.shape[2])
        var actual = [Float]()
        for channel in 0..<4 {
            for bin in ref.binRanges.map(F1Fixtures.expand) ?? Array(0..<bins) {
                for frame in try #require(ref.frames) { actual.append(cac[(channel * bins + bin) * frames + frame]) }
            }
        }
        let snr = F1Fixtures.snrDB(reference: try F1Fixtures.floats(ref.file), test: actual)
        #expect(snr >= Self.parityThresholdDB, "\(name): \(snr) dB")
    }

    @Test(arguments: ["ispec_small", "ispec_segment"])
    func inverseMatchesUpstream(name: String) throws {
        let ref = try Self.reference(name)
        let transform = try SCFormerSpectrogram(config: Self.config(ref))
        try #require(transform.config.segmentSpectrogramFrames == ref.shape[3])
        let cac = F1Fixtures.lcg(seed: ref.seed, count: ref.shape.reduce(1, *))
        let samples = ref.sampleRanges.map(F1Fixtures.expand) ?? Array(0..<ref.length)

        var actual = [Float]()
        for stem in try #require(ref.stems) {
            let y = Self.inverse(transform, cac, stem: stem)
            for channel in 0..<2 { actual += samples.map { y[channel * ref.length + $0] } }
        }
        let snr = F1Fixtures.snrDB(reference: try F1Fixtures.floats(ref.file), test: actual)
        #expect(snr >= Self.parityThresholdDB, "\(name): \(snr) dB")
    }

    /// There and back, edges included. It isn't the identity in PyTorch either:
    /// the Nyquist bin is dropped.
    @Test(arguments: ["spec_even", "spec_odd", "spec_tiny", "spec_segment"])
    func thereAndBackMatchesUpstream(name: String) throws {
        let ref = try Self.reference(name)
        let transform = try SCFormerSpectrogram(config: Self.config(ref))
        let x = F1Fixtures.signal(channels: 2, length: ref.length, seed: ref.seed)

        let y = Self.inverse(transform, Self.forward(transform, x), stem: 0)

        let ranges = try #require(ref.roundTripRanges)
        let samples = ranges.isEmpty ? Array(0..<ref.length) : F1Fixtures.expand(ranges)
        let actual = (0..<2).flatMap { channel in samples.map { y[channel * ref.length + $0] } }
        let snr = F1Fixtures.snrDB(reference: try F1Fixtures.floats(try #require(ref.roundTripFile)), test: actual)
        #expect(snr >= Self.parityThresholdDB, "\(name): \(snr) dB")
    }

    // MARK: - Shapes and scratch

    @Test func eightSecondsMakeTheModelsShapes() {
        let config = Self.config(nfft: 4096, segmentFrames: 352_800)
        let layout = CaCLayout(audioChannels: 2, bins: config.frequencyBins, frames: config.segmentSpectrogramFrames)
        #expect(layout.inputShape == [1, 4, 2048, 348])
        #expect(layout.outputShape(sources: 4) == [1, 4, 4, 2048, 348])
        #expect(SegmentFraming.scformer != .htdemucs)
    }

    /// One instance runs every segment of a recording: nothing of one may reach
    /// the next, and nothing may be allocated on the way.
    @Test func aSecondSegmentFindsNothingOfTheFirst() throws {
        let config = Self.config(nfft: 256, segmentFrames: 1000)
        let first = F1Fixtures.signal(channels: 2, length: 1000, seed: 61)
        let second = F1Fixtures.signal(channels: 2, length: 1000, seed: 62)
        let used = try SCFormerSpectrogram(config: config)
        let capacity = used.scratchCapacity
        _ = Self.inverse(used, Self.forward(used, first), stem: 0)
        let spec = Self.forward(used, second)
        let audio = Self.inverse(used, spec, stem: 0)

        let fresh = try SCFormerSpectrogram(config: config)
        let freshSpec = Self.forward(fresh, second)
        #expect(spec == freshSpec)
        #expect(audio == Self.inverse(fresh, freshSpec, stem: 0))
        #expect(capacity > 0)
        #expect(used.scratchCapacity == capacity)
        #expect(used.scratchGrowthCount == 0)
    }

    @Test func configurationsItCannotRunAreRefused() {
        var config = Self.config(nfft: 4096, segmentFrames: 352_800)
        config.hop = 512
        #expect(throws: SpectrogramConfig.Invalid.hopMustBeQuarterOfFFT(nfft: 4096, hop: 512)) {
            try SCFormerSpectrogram(config: config)
        }
        #expect(throws: SpectrogramConfig.Invalid.unsupportedFFTSize(1000)) {
            try SCFormerSpectrogram(config: Self.config(nfft: 1000, segmentFrames: 352_800))
        }
        #expect(throws: SpectrogramConfig.Invalid.nonPositive("segmentFrames")) {
            try SCFormerSpectrogram(config: Self.config(nfft: 4096, segmentFrames: 0))
        }
    }
}

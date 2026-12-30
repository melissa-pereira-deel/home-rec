//  COPIED VERBATIM from HomeRec/HomeRec/Stems/SpectrogramConfig.swift at 43ed576 (BL-189n2).
//  The spike is a separate SwiftPM package so it never touches the app's
//  Xcode project; it copies rather than imports. Do not edit here: if the
//  app's version changes, re-copy it.
//
//  SpectrogramConfig.swift
//  HomeRec
//
//  The model-specific numbers of the stem engine's DSP, in one value (BL-189f1).
//
//  Every number here comes from the model's metadata (`homerec.sampleRate`,
//  `.segmentFrames`, `.nfft`, `.hop`, `.overlap`, `.sources`, `.framing`), never
//  from a constant inside an algorithm. `.htdemucs` is the preset for the
//  `cac-stft-htdemucs-v1` contract; the synthetic test models use the same
//  `nfft`/`hop` with a shorter segment.
//
//  What no number can say, how a network frames a segment, is `SegmentFraming`.
//

import Foundation

/// The transform between a segment's audio and the spectrogram a network reads
/// and writes, in contiguous CaC tensors (`CaCLayout`).
///
/// Not `Sendable`: an instance owns its scratch and belongs to one run.
nonisolated protocol SegmentSpectrogram: AnyObject {
    /// `chunk` is planar audio, `audioChannels` runs of `length` samples;
    /// every element of `cac` (`[1, 2C, F, T]`) is written.
    func forward(_ chunk: UnsafeBufferPointer<Float>, length: Int, into cac: UnsafeMutableBufferPointer<Float>)
    /// Turns source `stem` of `cac` (`[1, S, 2C, F, T]`) back into planar audio.
    func inverse(_ cac: UnsafeBufferPointer<Float>, stem: Int, length: Int,
                 into output: UnsafeMutableBufferPointer<Float>)
    /// How many times scratch had to grow after it was reserved (must stay 0).
    var scratchGrowthCount: Int { get }
    /// Floats of scratch held.
    var scratchCapacity: Int { get }
}

/// How a network frames a segment into STFT frames and back: the window, the
/// padding and the frame count, under the name the model's metadata gives it
/// (`homerec.framing`). Two framings are equal when their names are.
nonisolated struct SegmentFraming: Equatable, Sendable {
    let name: String
    /// STFT frames for `length` samples. All three arguments are positive.
    let frameCount: @Sendable (_ length: Int, _ nfft: Int, _ hop: Int) -> Int
    /// The transform, for a configuration that passed `validate()`.
    let makeSpectrogram: @Sendable (SpectrogramConfig) throws -> any SegmentSpectrogram

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.name == rhs.name }

    /// `HTDemucs._spec` / `_ispec`: an extra reflect pad of `hop / 2 * 3`,
    /// the Nyquist bin dropped, and only frames `[2, 2 + ceil(n / hop))` kept.
    static let htdemucs = SegmentFraming(
        name: "htdemucs",
        frameCount: { length, _, hop in (length + hop - 1) / hop },
        makeSpectrogram: { try HTDemucsSpectrogram(config: $0) }
    )

    /// `SCFormer.stft` / `istft`: `nfft − hop` zeros before the segment, no
    /// centring, the Nyquist bin dropped, and an even number of frames.
    static let scformer = SegmentFraming(
        name: "scformer",
        frameCount: { length, nfft, hop in
            let frames = (length + hop - 1) / hop + nfft / hop - 1
            return frames + frames % 2
        },
        makeSpectrogram: { try SCFormerSpectrogram(config: $0) }
    )
}

/// The geometry the stem engine's DSP is built for: STFT size and framing,
/// segment length and overlap-add parameters, source and channel counts.
nonisolated struct SpectrogramConfig: Equatable, Sendable {

    /// Why a configuration cannot be run. Reported before any audio is touched.
    enum Invalid: Error, Equatable, Sendable {
        /// vDSP's real DFT needs `f · 2^k` with `f ∈ {1, 3, 5, 15}` and `k ≥ 4`.
        case unsupportedFFTSize(Int)
        /// Demucs's framing only lines the branches up when `hop == nfft / 4`,
        /// and no network the engine is meant for uses another hop.
        case hopMustBeQuarterOfFFT(nfft: Int, hop: Int)
        case nonPositive(String)
        /// Overlap must leave a positive stride, and Demucs rejects powers below 1.
        case outOfRange(String)
    }

    /// Sample rate the model runs at (Hz). Input at another rate is resampled first.
    var sampleRate: Double
    /// The model's fixed segment length `L` in frames (its training length).
    var segmentFrames: Int
    /// Fraction of a segment shared with the next one (`apply_model`'s `overlap`).
    var overlap: Double
    /// Exponent applied to the triangular transition weights.
    var transitionPower: Double
    var nfft: Int
    var hop: Int
    var framing: SegmentFraming
    /// Number of separated sources (stems) the model emits.
    var sourceCount: Int
    /// Audio channels per source; the complex-as-channels layout has twice as many.
    var audioChannels: Int

    /// HTDemucs as converted for `cac-stft-htdemucs-v1`: 7.8 s at 44.1 kHz
    /// (`int(44100 · 39/5)` = 343 980 frames), 25 % overlap, linear transitions,
    /// a 4096-point STFT with a 1024 hop, four stereo sources.
    static let htdemucs = SpectrogramConfig(
        sampleRate: 44_100,
        segmentFrames: 343_980,
        overlap: 0.25,
        transitionPower: 1,
        nfft: 4096,
        hop: 1024,
        framing: .htdemucs,
        sourceCount: 4,
        audioChannels: 2
    )

    /// Frequency bins per frame after the Nyquist bin is dropped.
    var frequencyBins: Int { nfft / 2 }

    /// CaC channels per source: real and imaginary planes of each audio channel.
    var cacChannels: Int { audioChannels * 2 }

    /// STFT frames for `length` samples; `ceil(length / hop)` (`_spec`'s `le`)
    /// for HTDemucs.
    func frameCount(forLength length: Int) -> Int {
        framing.frameCount(length, nfft, hop)
    }

    /// Frames in one segment's spectrogram, which is the model's `T` dimension.
    var segmentSpectrogramFrames: Int { frameCount(forLength: segmentFrames) }

    /// Distance between consecutive segment offsets: `int((1 − overlap) · L)`,
    /// computed in `Double` exactly as Python does.
    var stride: Int { Int((1 - overlap) * Double(segmentFrames)) }

    /// Throws if the DSP cannot run this configuration, so a bad model is rejected
    /// before the first segment rather than trapping mid-job.
    func validate() throws {
        guard nfft > 0 else { throw Invalid.nonPositive("nfft") }
        guard Self.isSupportedRealDFTSize(nfft) else { throw Invalid.unsupportedFFTSize(nfft) }
        guard hop * 4 == nfft else { throw Invalid.hopMustBeQuarterOfFFT(nfft: nfft, hop: hop) }
        guard segmentFrames > 0 else { throw Invalid.nonPositive("segmentFrames") }
        guard sampleRate > 0, sampleRate.isFinite else { throw Invalid.nonPositive("sampleRate") }
        guard sourceCount > 0 else { throw Invalid.nonPositive("sourceCount") }
        guard audioChannels > 0 else { throw Invalid.nonPositive("audioChannels") }
        guard overlap >= 0, overlap < 1, stride > 0 else { throw Invalid.outOfRange("overlap") }
        guard transitionPower >= 1, transitionPower.isFinite else {
            throw Invalid.outOfRange("transitionPower")
        }
    }

    /// The sizes `vDSP_DFT_zrop_CreateSetup` accepts.
    private static func isSupportedRealDFTSize(_ n: Int) -> Bool {
        for f in [1, 3, 5, 15] where n % f == 0 {
            let k = n / f
            if k >= 16, k & (k - 1) == 0 { return true }
        }
        return false
    }
}

/// Index arithmetic for the complex-as-channels (CaC) tensors the model reads
/// and writes, in contiguous C order.
///
/// - Input `spec`: `[1, 2C, F, T]`, from `view_as_real(z).permute(0, 1, 4, 2, 3)`:
///   channel `2c` holds audio channel `c`'s real part, `2c + 1` its imaginary
///   part, so stereo is **L.re, L.im, R.re, R.im**.
/// - Output `spec_out`: `[1, S, 2C, F, T]` (5-D, ruling #8), read back by
///   `view(B, S, −1, 2, F, T)`, the same channel order per source.
///
/// Both directions go through this one function so packing and unpacking
/// cannot disagree.
nonisolated struct CaCLayout: Equatable, Sendable {
    let audioChannels: Int
    let bins: Int
    let frames: Int

    /// Real or imaginary plane.
    enum Part: Int, Sendable { case real = 0, imaginary = 1 }

    /// Floats in one source's block (`2C · F · T`).
    var countPerSource: Int { audioChannels * 2 * bins * frames }

    /// Shape of the model's `spec` input.
    var inputShape: [Int] { [1, audioChannels * 2, bins, frames] }

    /// Shape of the model's `spec_out` output for `sources` stems.
    func outputShape(sources: Int) -> [Int] { [1, sources, audioChannels * 2, bins, frames] }

    /// Element strides of a contiguous tensor of `shape`, as `MLMultiArray` expects.
    static func contiguousStrides(_ shape: [Int]) -> [Int] {
        var strides = [Int](repeating: 1, count: shape.count)
        var running = 1
        for axis in shape.indices.reversed() {
            strides[axis] = running
            running *= shape[axis]
        }
        return strides
    }

    /// Offset of one element; `source` is 0 for the input tensor.
    @inline(__always)
    func index(source: Int = 0, channel: Int, part: Part, bin: Int, frame: Int) -> Int {
        (((source * audioChannels + channel) * 2 + part.rawValue) * bins + bin) * frames + frame
    }
}

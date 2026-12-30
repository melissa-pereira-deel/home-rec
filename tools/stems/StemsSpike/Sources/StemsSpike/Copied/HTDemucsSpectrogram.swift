//  COPIED VERBATIM from HomeRec/HomeRec/Stems/HTDemucsSpectrogram.swift at 43ed576 (BL-189n2).
//  The spike is a separate SwiftPM package so it never touches the app's
//  Xcode project; it copies rather than imports. Do not edit here: if the
//  app's version changes, re-copy it.
//
//  HTDemucsSpectrogram.swift
//  HomeRec
//
//  The STFT and inverse STFT around the separation network, numerically
//  matching Demucs's own `HTDemucs._spec` + `_magnitude` and `_mask` + `_ispec`
//  (BL-189f1). The network itself (f3) only ever sees and returns the
//  complex-as-channels tensors this type writes and reads.
//
//  What "exact" means here, from `demucs/htdemucs.py` and `demucs/spec.py`:
//    · forward: reflect-pad by `hop / 2 · 3`, extended with zeros first when
//      the input is too short to reflect (`pad1d`); `torch.stft` with
//      `center=True` (a further reflect pad of `nfft / 2`, which only ever
//      reaches discarded frames), a periodic Hann window and `normalized=True`
//      (× nfft^-½); drop the Nyquist bin; keep frames `[2, 2 + ceil(n / hop))`.
//    · inverse: a zero Nyquist bin and two zero frames on each side;
//      `torch.istft` (irfft, which ignores the imaginary part of DC; windowed
//      overlap-add divided by the summed squared window); keep
//      `[hop / 2 · 3, hop / 2 · 3 + length)`.
//  Consequence worth knowing: `inverse(forward(x))` is *not* the identity. The
//  dropped Nyquist bin loses that bin's energy everywhere, and the cropped edge
//  frames leave the first and last `hop / 2 · 3` (1536) samples short of a full
//  overlap-add, exactly as Demucs does. The model is trained on that framing.
//  Between segments the transition weights fade those edges out; at the track's
//  own start and end nothing does, in Demucs as here.
//
//  ⚠️ Threading: the vDSP DFT setups are not thread-safe when used with shared
//  scratch, and every call reuses this instance's scratch. One instance belongs
//  to exactly one owner (the engine actor, f4) for its lifetime. It is
//  deliberately not `Sendable`; never share one across tasks or queues.
//

import Accelerate
import Foundation

/// Demucs-exact STFT / iSTFT for one model configuration, with all scratch
/// allocated up front and reused.
///
/// Explicitly `nonisolated`: the app target builds with
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, and this runs inside the engine
/// actor, never on the main actor.
nonisolated final class HTDemucsSpectrogram: SegmentSpectrogram {

    let config: SpectrogramConfig

    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup
    private let window: FloatScratch
    private let frame: FloatScratch
    private let splitInReal: FloatScratch
    private let splitInImag: FloatScratch
    private let splitOutReal: FloatScratch
    private let splitOutImag: FloatScratch
    /// Forward: the doubly padded signal of one channel. Inverse: the overlap-add sum.
    private let signal: FloatScratch
    /// Summed squared window for `envelopeFrames` frames (`istft`'s divisor).
    private let envelope: FloatScratch
    private var envelopeFrames = -1
    /// Input zero-extended for `pad1d` when it is too short to reflect.
    private let shortInput: FloatScratch

    /// How many times any scratch buffer had to grow. After the first segment
    /// of a given length this must stay constant: no per-segment allocation.
    var scratchGrowthCount: Int {
        [signal, envelope, shortInput].reduce(0) { $0 + $1.growthCount }
    }

    /// Total floats of scratch currently held.
    var scratchCapacity: Int {
        [window, frame, splitInReal, splitInImag, splitOutReal, splitOutImag, signal, envelope, shortInput]
            .reduce(0) { $0 + $1.capacity }
    }

    /// `hop / 2 · 3`, Demucs's extra pad that makes frames line up with the time branch.
    private var framingPad: Int { config.hop / 2 * 3 }

    /// - Parameter reservingLength: a segment length to size scratch for now
    ///   (the model's `segmentFrames` by default), so the first segment does not
    ///   allocate either.
    /// - Throws: `SpectrogramConfig.Invalid` for a configuration vDSP or the
    ///   framing cannot run.
    init(config: SpectrogramConfig, reservingLength: Int? = nil) throws {
        try config.validate()
        let n = config.nfft
        guard let forward = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(n), .FORWARD) else {
            throw SpectrogramConfig.Invalid.unsupportedFFTSize(n)
        }
        guard let inverse = vDSP_DFT_zrop_CreateSetup(forward, vDSP_Length(n), .INVERSE) else {
            vDSP_DFT_DestroySetup(forward)
            throw SpectrogramConfig.Invalid.unsupportedFFTSize(n)
        }
        self.config = config
        forwardSetup = forward
        inverseSetup = inverse
        window = FloatScratch(capacity: n)
        frame = FloatScratch(capacity: n)
        splitInReal = FloatScratch(capacity: n / 2)
        splitInImag = FloatScratch(capacity: n / 2)
        splitOutReal = FloatScratch(capacity: n / 2)
        splitOutImag = FloatScratch(capacity: n / 2)
        signal = FloatScratch(capacity: 0)
        envelope = FloatScratch(capacity: 0)
        shortInput = FloatScratch(capacity: config.hop / 2 * 3 + config.hop + 1)

        // torch.hann_window(n) is periodic: 0.5 − 0.5·cos(2πi/n). Computed in
        // Double and rounded once; it differs from torch's by ≤ 2 ulp.
        for i in 0..<n {
            window.pointer[i] = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n)))
        }
        reserve(length: reservingLength ?? config.segmentFrames)
        envelope.growthCount = 0
        signal.growthCount = 0
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    /// Floats in the `spec` tensor for `length` input samples (`2C · F · T`).
    func cacCount(forLength length: Int) -> Int {
        layout(forLength: length).countPerSource
    }

    /// The CaC layout for `length` samples.
    func layout(forLength length: Int) -> CaCLayout {
        CaCLayout(
            audioChannels: config.audioChannels,
            bins: config.frequencyBins,
            frames: config.frameCount(forLength: length)
        )
    }

    // MARK: - Forward

    /// `HTDemucs._spec` followed by `_magnitude` (CaC).
    ///
    /// - Parameters:
    ///   - chunk: planar audio, `audioChannels` runs of `length` samples
    ///     (the same layout as the model's `mix` input, so one buffer serves both).
    ///   - length: samples per channel.
    ///   - cac: receives `[1, 2C, F, T]` in contiguous C order. Every element is written.
    func forward(_ chunk: UnsafeBufferPointer<Float>, length: Int, into cac: UnsafeMutableBufferPointer<Float>) {
        precondition(length > 0, "empty chunk")
        precondition(chunk.count >= config.audioChannels * length, "chunk shorter than channels × length")
        let layout = layout(forLength: length)
        precondition(cac.count >= layout.countPerSource, "CaC buffer too small")
        guard let input = chunk.baseAddress, let out = cac.baseAddress else { return }
        reserve(length: length)

        let n = config.nfft
        let half = n / 2
        let hop = config.hop
        let frames = layout.frames
        let centre = n / 2
        var scale = 1 / (2 * Float(n).squareRoot())  // zrop returns 2·DFT; normalized=True is ×n^-½
        var split = DSPSplitComplex(realp: splitInReal.pointer, imagp: splitInImag.pointer)
        let spectrum = DSPSplitComplex(realp: splitOutReal.pointer, imagp: splitOutImag.pointer)

        for channel in 0..<config.audioChannels {
            // pad1d(x, (pad, pad + le·hl − n), reflect) lands at `centre`, where
            // torch.stft(center=True) would put it after its own reflect pad of n/2.
            // That outer pad is never materialised: with hop = n/4 it only reaches
            // torch frames 0, 1, le + 2 and le + 3, which `_spec` discards. (Kept
            // frame 0 starts at 2·hop = centre; the last one ends exactly where
            // the pad1d output does.)
            padForFraming(input + channel * length, length: length, frames: frames, into: signal.pointer + centre)

            for t in 0..<frames {
                // Kept frame t is torch frame t + 2.
                vDSP_vmul(signal.pointer + (t + 2) * hop, 1, window.pointer, 1, frame.pointer, 1, vDSP_Length(n))
                frame.pointer.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                    vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                }
                vDSP_DFT_Execute(forwardSetup, split.realp, split.imagp, spectrum.realp, spectrum.imagp)
                // zrop packs the (real) Nyquist value into imag[0]; DC's imaginary part is 0.
                spectrum.imagp[0] = 0
                let re = layout.index(channel: channel, part: .real, bin: 0, frame: t)
                let im = layout.index(channel: channel, part: .imaginary, bin: 0, frame: t)
                vDSP_vsmul(spectrum.realp, 1, &scale, out + re, vDSP_Stride(frames), vDSP_Length(half))
                vDSP_vsmul(spectrum.imagp, 1, &scale, out + im, vDSP_Stride(frames), vDSP_Length(half))
            }
        }
    }

    // MARK: - Inverse

    /// `HTDemucs._mask` (CaC) followed by `_ispec`, for one source of `spec_out`.
    ///
    /// - Parameters:
    ///   - cac: `[1, S, 2C, F, T]` in contiguous C order (the model's 5-D `spec_out`);
    ///     a 4-D `[1, 2C, F, T]` buffer is the `S = 1` case.
    ///   - stem: which source to reconstruct.
    ///   - length: samples per channel to produce; `T` must be `ceil(length / hop)`.
    ///   - output: receives `audioChannels` planar runs of `length` samples, the
    ///     same layout as one source of the model's `wave_out`, so the time branch
    ///     can be added in place.
    func inverse(
        _ cac: UnsafeBufferPointer<Float>,
        stem: Int,
        length: Int,
        into output: UnsafeMutableBufferPointer<Float>
    ) {
        precondition(length > 0, "empty output")
        let layout = layout(forLength: length)
        precondition(stem >= 0 && cac.count >= (stem + 1) * layout.countPerSource, "CaC buffer too small for stem")
        precondition(output.count >= config.audioChannels * length, "output shorter than channels × length")
        guard let input = cac.baseAddress, let out = output.baseAddress else { return }
        reserve(length: length)

        let n = config.nfft
        let half = n / 2
        let hop = config.hop
        let frames = layout.frames
        let paddedFrames = frames + 4
        let olaLength = n + hop * (paddedFrames - 1)
        let start = n / 2 + framingPad  // istft's centre trim, then _ispec's slice
        precondition(start + length <= olaLength, "length exceeds the frames' span")
        updateEnvelope(paddedFrames: paddedFrames)

        // istft(normalized=True) is irfft(X·√n) = (vDSP inverse, which is n·irfft) / √n.
        var scale = 1 / Float(n).squareRoot()
        let split = DSPSplitComplex(realp: splitInReal.pointer, imagp: splitInImag.pointer)
        var samples = DSPSplitComplex(realp: splitOutReal.pointer, imagp: splitOutImag.pointer)
        let ola = signal.pointer

        for channel in 0..<config.audioChannels {
            vDSP_vclr(ola, 1, vDSP_Length(olaLength))
            for t in 0..<frames {
                let re = layout.index(source: stem, channel: channel, part: .real, bin: 0, frame: t)
                let im = layout.index(source: stem, channel: channel, part: .imaginary, bin: 0, frame: t)
                vDSP_vsmul(input + re, vDSP_Stride(frames), &scale, split.realp, 1, vDSP_Length(half))
                vDSP_vsmul(input + im, vDSP_Stride(frames), &scale, split.imagp, 1, vDSP_Length(half))
                // imag[0] carries the Nyquist bin in zrop's packing; Demucs pads it
                // with zero, and irfft ignores DC's imaginary part anyway.
                split.imagp[0] = 0
                vDSP_DFT_Execute(inverseSetup, split.realp, split.imagp, samples.realp, samples.imagp)
                frame.pointer.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                    vDSP_ztoc(&samples, 1, $0, 2, vDSP_Length(half))
                }
                // Padded frame t + 2; the four zero frames add nothing but still
                // count in the envelope. (With hop = n/4 the envelope is a constant
                // 1.5 inside the kept slice; it is computed rather than assumed so the
                // division is istft's, whatever the window.)
                let position = ola + (t + 2) * hop
                vDSP_vma(frame.pointer, 1, window.pointer, 1, position, 1, position, 1, vDSP_Length(n))
            }
            vDSP_vdiv(
                envelope.pointer + start, 1,
                ola + start, 1,
                out + channel * length, 1,
                vDSP_Length(length)
            )
        }
    }

    // MARK: - Scratch

    /// Grows scratch for `length` if needed. A no-op for any length already seen.
    private func reserve(length: Int) {
        let frames = config.frameCount(forLength: length)
        // Forward needs nfft/2 + frames·hop + 2·pad; inverse needs nfft + hop·(frames + 3).
        let forwardNeed = config.nfft / 2 + frames * config.hop + 2 * framingPad
        let inverseNeed = config.nfft + config.hop * (frames + 3)
        signal.ensure(max(forwardNeed, inverseNeed))
        envelope.ensure(inverseNeed)
    }

    /// Recomputes the squared-window envelope only when the frame count changes.
    private func updateEnvelope(paddedFrames: Int) {
        guard paddedFrames != envelopeFrames else { return }
        let n = config.nfft
        let total = n + config.hop * (paddedFrames - 1)
        vDSP_vclr(envelope.pointer, 1, vDSP_Length(total))
        for j in 0..<paddedFrames {
            let position = envelope.pointer + j * config.hop
            vDSP_vma(window.pointer, 1, window.pointer, 1, position, 1, position, 1, vDSP_Length(n))
        }
        envelopeFrames = paddedFrames
    }

    /// `pad1d(x, (pad, pad + frames·hop − length), mode="reflect")`, written to `destination`.
    private func padForFraming(
        _ x: UnsafePointer<Float>,
        length: Int,
        frames: Int,
        into destination: UnsafeMutablePointer<Float>
    ) {
        let left = framingPad
        let right = framingPad + frames * config.hop - length
        let maxPad = max(left, right)
        guard length <= maxPad else {
            Self.reflectPad(x, count: length, left: left, right: right, into: destination)
            return
        }
        // Too short to reflect: Demucs first inserts zeros, mostly on the right.
        let extra = maxPad - length + 1
        let extraRight = min(right, extra)
        let extraLeft = extra - extraRight
        let extended = shortInput.pointer
        vDSP_vclr(extended, 1, vDSP_Length(extra + length))
        extended.advanced(by: extraLeft).update(from: x, count: length)
        Self.reflectPad(
            extended, count: length + extra,
            left: left - extraLeft, right: right - extraRight,
            into: destination
        )
    }

    /// `F.pad(x, (left, right), mode="reflect")`: the edge sample is not repeated.
    private static func reflectPad(
        _ x: UnsafePointer<Float>,
        count: Int,
        left: Int,
        right: Int,
        into destination: UnsafeMutablePointer<Float>
    ) {
        precondition(left < count && right < count, "reflect pad must be shorter than the input")
        for i in 0..<left { destination[i] = x[left - i] }
        destination.advanced(by: left).update(from: x, count: count)
        for k in 0..<right { destination[left + count + k] = x[count - 2 - k] }
    }
}

/// A growable, manually managed `Float` buffer, so hot loops get raw pointers
/// without array exclusivity checks or copy-on-write.
nonisolated fileprivate final class FloatScratch {
    private(set) var pointer: UnsafeMutablePointer<Float>
    private(set) var capacity: Int
    var growthCount = 0

    init(capacity: Int) {
        self.capacity = capacity
        pointer = .allocate(capacity: max(capacity, 1))
        pointer.initialize(repeating: 0, count: max(capacity, 1))
    }

    deinit {
        pointer.deallocate()
    }

    /// Grows to at least `count` floats (contents are not preserved).
    func ensure(_ count: Int) {
        guard count > capacity else { return }
        pointer.deallocate()
        pointer = .allocate(capacity: count)
        pointer.initialize(repeating: 0, count: count)
        capacity = count
        growthCount += 1
    }
}

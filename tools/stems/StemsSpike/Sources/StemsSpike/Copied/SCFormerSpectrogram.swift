//  COPIED VERBATIM from HomeRec/HomeRec/Stems/SCFormerSpectrogram.swift at 43ed576 (BL-189n2).
//  The spike is a separate SwiftPM package so it never touches the app's
//  Xcode project; it copies rather than imports. Do not edit here: if the
//  app's version changes, re-copy it.
//
//  SCFormerSpectrogram.swift
//  HomeRec
//
//  The STFT and inverse STFT of models with the contract `cac-stft-scformer-v1`
//  (BL-189n2), numerically matching `SCFormer.stft` and `istft` upstream. It
//  differs from HTDemucs's in every detail that matters:
//    · the segment is padded with zeros, `nfft − hop` before it and up to a
//      whole last frame after it, never reflected, and frames aren't centred;
//    · nothing is scaled;
//    · the window is Hann's with its zeros just outside the frame,
//      `0.5 − 0.5·cos(2π(i + 1)/(n + 1))`;
//    · the frame count is even, because the network transforms over time too.
//  The Nyquist bin is dropped here as well, so there and back loses it.
//
//  ⚠️ Threading: every call reuses this instance's scratch, and the DFT setups
//  go with it. One instance belongs to one run; it is deliberately not
//  `Sendable`.
//

import Accelerate
import Foundation

/// SC-Former-exact STFT / iSTFT for one segment length, with all scratch
/// allocated in `init`.
nonisolated final class SCFormerSpectrogram: SegmentSpectrogram {

    let config: SpectrogramConfig

    /// Always 0: every buffer has its final size from the start.
    let scratchGrowthCount = 0
    var scratchCapacity: Int {
        [window, signal, envelope, frame, inReal, inImag, outReal, outImag].reduce(0) { $0 + $1.count }
    }

    private let frames: Int
    private let layout: CaCLayout
    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup
    private let window: [Float]
    /// One channel's padded segment, or its overlap-add sum on the way back.
    private var signal: [Float]
    /// The summed squared window, which the way back divides by.
    private let envelope: [Float]
    private var frame: [Float]
    private var inReal: [Float], inImag: [Float], outReal: [Float], outImag: [Float]

    /// Zeros before the segment.
    private var padLeft: Int { config.nfft - config.hop }

    /// - Throws: `SpectrogramConfig.Invalid` for a configuration that can't run.
    init(config: SpectrogramConfig) throws {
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
        frames = config.segmentSpectrogramFrames
        layout = CaCLayout(audioChannels: config.audioChannels, bins: config.frequencyBins, frames: frames)
        let window = (0..<n).map { Float(0.5 * (1 - cos(2 * Double.pi * Double($0 + 1) / Double(n + 1)))) }
        let total = (frames - 1) * config.hop + n
        var envelope = [Float](repeating: 0, count: total)
        for t in 0..<frames {
            for i in 0..<n { envelope[t * config.hop + i] += window[i] * window[i] }
        }
        self.window = window
        self.envelope = envelope
        signal = [Float](repeating: 0, count: total)
        frame = [Float](repeating: 0, count: n)
        inReal = [Float](repeating: 0, count: n / 2)
        inImag = inReal
        outReal = inReal
        outImag = inReal
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    func forward(_ chunk: UnsafeBufferPointer<Float>, length: Int, into cac: UnsafeMutableBufferPointer<Float>) {
        precondition(length == config.segmentFrames && chunk.count >= config.audioChannels * length)
        precondition(cac.count >= layout.countPerSource)
        let n = config.nfft, half = n / 2
        var scale: Float = 0.5   // vDSP's real forward transform returns twice the DFT
        for channel in 0..<config.audioChannels {
            signal.withUnsafeMutableBufferPointer { s in
                s.update(repeating: 0)
                (s.baseAddress! + padLeft).update(from: chunk.baseAddress! + channel * length, count: length)
            }
            for t in 0..<frames {
                signal.withUnsafeBufferPointer { s in
                    vDSP_vmul(s.baseAddress! + t * config.hop, 1, window, 1, &frame, 1, vDSP_Length(n))
                }
                withSplit(&inReal, &inImag) { split in
                    frame.withUnsafeBytes { raw in
                        vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_DFT_Execute(forwardSetup, inReal, inImag, &outReal, &outImag)
                outImag[0] = 0   // the packed Nyquist value; the network never sees that bin
                let re = layout.index(channel: channel, part: .real, bin: 0, frame: t)
                let im = layout.index(channel: channel, part: .imaginary, bin: 0, frame: t)
                vDSP_vsmul(outReal, 1, &scale, cac.baseAddress! + re, vDSP_Stride(frames), vDSP_Length(half))
                vDSP_vsmul(outImag, 1, &scale, cac.baseAddress! + im, vDSP_Stride(frames), vDSP_Length(half))
            }
        }
    }

    func inverse(_ cac: UnsafeBufferPointer<Float>, stem: Int, length: Int,
                 into output: UnsafeMutableBufferPointer<Float>) {
        precondition(length == config.segmentFrames && output.count >= config.audioChannels * length)
        precondition(cac.count >= (stem + 1) * layout.countPerSource)
        let n = config.nfft, half = n / 2
        var scale = 1 / Float(n)   // vDSP's real inverse returns n times irfft
        for channel in 0..<config.audioChannels {
            signal.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
            for t in 0..<frames {
                let re = layout.index(source: stem, channel: channel, part: .real, bin: 0, frame: t)
                let im = layout.index(source: stem, channel: channel, part: .imaginary, bin: 0, frame: t)
                vDSP_vsmul(cac.baseAddress! + re, vDSP_Stride(frames), &scale, &inReal, 1, vDSP_Length(half))
                vDSP_vsmul(cac.baseAddress! + im, vDSP_Stride(frames), &scale, &inImag, 1, vDSP_Length(half))
                inImag[0] = 0
                vDSP_DFT_Execute(inverseSetup, inReal, inImag, &outReal, &outImag)
                withSplit(&outReal, &outImag) { split in
                    frame.withUnsafeMutableBytes { raw in
                        vDSP_ztoc(&split, 1, raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(half))
                    }
                }
                signal.withUnsafeMutableBufferPointer { s in
                    let position = s.baseAddress! + t * config.hop
                    vDSP_vma(frame, 1, window, 1, position, 1, position, 1, vDSP_Length(n))
                }
            }
            signal.withUnsafeBufferPointer { s in
                envelope.withUnsafeBufferPointer { e in
                    vDSP_vdiv(e.baseAddress! + padLeft, 1, s.baseAddress! + padLeft, 1,
                              output.baseAddress! + channel * length, 1, vDSP_Length(length))
                }
            }
        }
    }

    private func withSplit(_ real: inout [Float], _ imaginary: inout [Float], _ body: (inout DSPSplitComplex) -> Void) {
        real.withUnsafeMutableBufferPointer { r in
            imaginary.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                body(&split)
            }
        }
    }
}

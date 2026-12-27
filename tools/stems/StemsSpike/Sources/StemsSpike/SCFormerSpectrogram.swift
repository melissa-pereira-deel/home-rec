//
//  SCFormerSpectrogram.swift
//  StemsSpike
//
//  SC-Former's own STFT pair (`SCFormer.stft` / `istft`). It differs from
//  HTDemucs's in every detail that matters: zero padding (nfft − hop on the
//  left) instead of reflection, no scaling, no centring, and a Hann window
//  whose zeros fall just outside the frame, 0.5 − 0.5·cos(2π(i+1)/(n+1)).
//  Checked end to end against PyTorch (`scformer_real.py swift-parity`).
//

import Accelerate
import Foundation

nonisolated final class SCFormerSpectrogram: SegmentSpectrogram {
    private let segmentFrames: Int
    private let frames: Int
    private let layout: CaCLayout
    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup
    private var window: [Float]
    private var signal: [Float]
    private var envelope: [Float]
    private var frame: [Float]
    private var inReal: [Float], inImag: [Float], outReal: [Float], outImag: [Float]

    private static let n = ModelGeometry.nfft
    private static let hop = ModelGeometry.hop
    private static let padLeft = n - hop

    init(segmentFrames: Int, frames: Int) throws {
        let n = Self.n
        guard let forward = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(n), .FORWARD),
              let inverse = vDSP_DFT_zrop_CreateSetup(forward, vDSP_Length(n), .INVERSE)
        else { throw SpectrogramConfig.Invalid.unsupportedFFTSize(n) }
        forwardSetup = forward
        inverseSetup = inverse
        self.segmentFrames = segmentFrames
        self.frames = frames
        layout = CaCLayout(audioChannels: 2, bins: n / 2, frames: frames)
        window = (0..<n).map { Float(0.5 * (1 - cos(2 * Double.pi * Double($0 + 1) / Double(n + 1)))) }
        let total = (frames - 1) * Self.hop + n
        signal = [Float](repeating: 0, count: total)
        envelope = [Float](repeating: 0, count: total)
        frame = [Float](repeating: 0, count: n)
        inReal = [Float](repeating: 0, count: n / 2)
        inImag = inReal
        outReal = inReal
        outImag = inReal
        for t in 0..<frames {
            for i in 0..<n { envelope[t * Self.hop + i] += window[i] * window[i] }
        }
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    func forward(_ chunk: UnsafeBufferPointer<Float>, length: Int, into cac: UnsafeMutableBufferPointer<Float>) {
        precondition(length == segmentFrames && chunk.count >= 2 * length && cac.count >= layout.countPerSource)
        let n = Self.n, half = n / 2
        var scale: Float = 0.5   // vDSP's real forward transform returns twice the DFT
        for channel in 0..<2 {
            signal.withUnsafeMutableBufferPointer { s in
                s.update(repeating: 0)
                (s.baseAddress! + Self.padLeft).update(from: chunk.baseAddress! + channel * length, count: length)
            }
            for t in 0..<frames {
                signal.withUnsafeBufferPointer { s in
                    vDSP_vmul(s.baseAddress! + t * Self.hop, 1, window, 1, &frame, 1, vDSP_Length(n))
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

    func inverse(_ cac: UnsafeBufferPointer<Float>, stem: Int, length: Int, into output: UnsafeMutableBufferPointer<Float>) {
        precondition(length == segmentFrames && output.count >= 2 * length)
        precondition(cac.count >= (stem + 1) * layout.countPerSource)
        let n = Self.n, half = n / 2
        var scale = 1 / Float(n)   // vDSP's real inverse returns n times irfft
        for channel in 0..<2 {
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
                    let position = s.baseAddress! + t * Self.hop
                    vDSP_vma(frame, 1, window, 1, position, 1, position, 1, vDSP_Length(n))
                }
            }
            signal.withUnsafeBufferPointer { s in
                envelope.withUnsafeBufferPointer { e in
                    vDSP_vdiv(e.baseAddress! + Self.padLeft, 1, s.baseAddress! + Self.padLeft, 1,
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

//
//  ResamplerMeasurements.swift
//  HomeRecTests
//
//  Synthetic signals and the measurements used to gate `StreamingResampler`:
//  alignment, passband gain, spurious products and a band-limited noise null.
//  Every signal is generated here, from a seed where it is random, so the
//  numbers are reproducible and no audio file is involved.
//

import Accelerate
import AVFoundation
import Foundation
@testable import HomeRec

enum ResamplerMeasurements {

    // MARK: - Driving the stage

    /// Feed `signal` (one array per channel) through `resampler` in blocks whose
    /// sizes cycle through `blockSizes`, then `finish()`. Returns the
    /// concatenated output, one array per channel.
    static func run(
        _ resampler: StreamingResampler,
        _ signal: [[Float]],
        blockSizes: [Int] = [4096]
    ) throws -> [[Float]] {
        let frames = signal[0].count
        let rate = resampler.inputFormat.sampleRate
        var output: [[Float]] = Array(repeating: [], count: signal.count)
        var position = 0
        var blockIndex = 0
        while position < frames {
            let size = min(blockSizes[blockIndex % blockSizes.count], frames - position)
            blockIndex += 1
            let block = SampleBufferFixtures.makePCMBuffer(
                channels: signal.count,
                frames: size,
                sampleRate: rate,
                interleaved: false
            ) { channel, frame in signal[channel][position + frame] }
            append(try resampler.process(block), to: &output)
            position += size
        }
        append(try resampler.finish(), to: &output)
        return output
    }

    /// 48 kHz → 44.1 kHz → 48 kHz with a fresh stage per leg, the return leg
    /// told the original length, exactly as the engine will run it.
    static func roundTrip(_ signal: [[Float]], blockSizes: [Int] = [4096]) throws -> (model: [[Float]], back: [[Float]]) {
        let down = try StreamingResampler(fromSampleRate: 48_000, toSampleRate: 44_100)
        let model = try run(down, signal, blockSizes: blockSizes)
        let up = try StreamingResampler(
            fromSampleRate: 44_100,
            toSampleRate: 48_000,
            outputFrameCount: Int64(signal[0].count)
        )
        return (model, try run(up, model, blockSizes: blockSizes))
    }

    private static func append(_ buffer: AVAudioPCMBuffer, to output: inout [[Float]]) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let data = buffer.floatChannelData else { return }
        for channel in output.indices {
            output[channel].append(contentsOf: UnsafeBufferPointer(start: data[channel], count: frames))
        }
    }

    // MARK: - Signals

    static func stereo(_ mono: [Float]) -> [[Float]] { [mono, mono] }

    static func tone(frequency: Double, sampleRate: Double, frames: Int, amplitude: Double) -> [Float] {
        (0..<frames).map { Float(amplitude * sin(2 * .pi * frequency * Double($0) / sampleRate)) }
    }

    static func impulse(at index: Int, frames: Int) -> [Float] {
        var signal = [Float](repeating: 0, count: frames)
        signal[index] = 1
        return signal
    }

    /// Seeded white noise, low-passed by a 2047-tap windowed sinc so that
    /// nothing reaches 18 kHz. Content between 18 and 24 kHz is legitimately
    /// removed by the 44.1 kHz leg, so unfiltered noise would fail a null for
    /// a physical reason rather than a defect.
    static func bandLimitedNoise(seed: UInt64, frames: Int, sampleRate: Double, cutoff: Double) -> [Float] {
        var generator = SplitMix64(seed: seed)
        let taps = 2047
        let raw: [Double] = (0..<(frames + taps - 1)).map { _ in generator.nextUniform() * 2 - 1 }
        let kernel = lowPassKernel(taps: taps, cutoff: cutoff / sampleRate)
        var filtered = [Double](repeating: 0, count: frames)
        // vDSP_convD correlates; the kernel is symmetric, so this is the
        // convolution.
        vDSP_convD(raw, 1, kernel, 1, &filtered, 1, vDSP_Length(frames), vDSP_Length(taps))
        let peak = filtered.map(abs).max() ?? 1
        return filtered.map { Float(0.5 * $0 / peak) }
    }

    /// Blackman-Harris (4-term) windowed sinc, normalised to unity DC gain.
    /// Its ~92 dB stopband starts about 4 · fs / taps above `cutoff`.
    private static func lowPassKernel(taps: Int, cutoff: Double) -> [Double] {
        let middle = Double(taps - 1) / 2
        var kernel = (0..<taps).map { index -> Double in
            let x = Double(index) - middle
            let sinc = x == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
            let phase = 2 * .pi * Double(index) / Double(taps - 1)
            let window = 0.35875 - 0.48829 * cos(phase) + 0.14128 * cos(2 * phase) - 0.01168 * cos(3 * phase)
            return sinc * window
        }
        let sum = kernel.reduce(0, +)
        kernel = kernel.map { $0 / sum }
        return kernel
    }

    // MARK: - Metrics

    /// `10·log10(Σx² / Σ(y−x)²)` over `range`.
    static func nullDepth(reference: [Float], measured: [Float], range: Range<Int>) -> Double {
        var signal = 0.0
        var residual = 0.0
        for index in range {
            let x = Double(reference[index])
            let difference = Double(measured[index]) - x
            signal += x * x
            residual += difference * difference
        }
        guard residual > 0 else { return .infinity }
        return 10 * log10(signal / residual)
    }

    /// Position of the largest sample, refined by a parabola through it and
    /// its neighbours.
    static func peakPosition(_ signal: [Float]) -> (index: Int, refined: Double) {
        var best = 0
        for index in signal.indices where abs(signal[index]) > abs(signal[best]) {
            best = index
        }
        guard best > 0, best + 1 < signal.count else { return (best, Double(best)) }
        let left = Double(signal[best - 1])
        let centre = Double(signal[best])
        let right = Double(signal[best + 1])
        let denominator = left - 2 * centre + right
        let offset = denominator == 0 ? 0 : 0.5 * (left - right) / denominator
        return (best, Double(best) + offset)
    }

    /// Amplitude of the `frequency` component over `range`, by a least-squares
    /// fit of `a·sin + b·cos`. Exact for a pure tone whatever the number of
    /// periods in the range, which a plain projection is not.
    static func toneAmplitude(_ signal: [Float], frequency: Double, sampleRate: Double, range: Range<Int>) -> Double {
        var ss = 0.0, cc = 0.0, sc = 0.0, xs = 0.0, xc = 0.0
        for index in range {
            let phase = 2 * .pi * frequency * Double(index) / sampleRate
            let s = sin(phase), c = cos(phase), x = Double(signal[index])
            ss += s * s; cc += c * c; sc += s * c; xs += x * s; xc += x * c
        }
        let determinant = ss * cc - sc * sc
        let a = (xs * cc - xc * sc) / determinant
        let b = (xc * ss - xs * sc) / determinant
        return (a * a + b * b).squareRoot()
    }

    /// The largest spectral component outside the tone's main lobe, in dB
    /// relative to the tone: a 2^18-point FFT of the centre of `signal` with a
    /// 7-term Blackman-Harris window (main lobe ±7 bins, sidelobes far below
    /// anything measured here).
    static func spuriousLevel(_ signal: [Float], frequency: Double, sampleRate: Double) -> Double {
        let log2n = 18
        let size = 1 << log2n
        precondition(signal.count >= size, "need \(size) frames, have \(signal.count)")
        let start = (signal.count - size) / 2
        let coefficients = [0.27105140069342, 0.43329793923448, 0.21812299954311, 0.06592544638803,
                            0.01081174209837, 0.00077658482522, 0.00001388721735]
        var windowed = [Double](repeating: 0, count: size)
        for index in 0..<size {
            let phase = 2 * .pi * Double(index) / Double(size)
            var window = 0.0
            for (term, coefficient) in coefficients.enumerated() {
                window += (term % 2 == 0 ? 1 : -1) * coefficient * cos(Double(term) * phase)
            }
            windowed[index] = Double(signal[start + index]) * window
        }
        let power = powerSpectrum(windowed, log2n: log2n)
        let toneBin = Int((frequency / sampleRate * Double(size)).rounded())
        let lobe = 8
        var tonePower = 0.0
        var spurious = 0.0
        for bin in power.indices {
            if abs(bin - toneBin) <= lobe {
                tonePower = max(tonePower, power[bin])
            } else {
                spurious = max(spurious, power[bin])
            }
        }
        guard spurious > 0 else { return -.infinity }
        return 10 * log10(spurious / tonePower)
    }

    /// |X[k]|² for k in 0...n/2 of a real signal.
    private static func powerSpectrum(_ samples: [Double], log2n: Int) -> [Double] {
        let size = samples.count
        let half = size / 2
        guard let setup = vDSP_create_fftsetupD(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else {
            preconditionFailure("FFT setup failed")
        }
        defer { vDSP_destroy_fftsetupD(setup) }
        var real = [Double](repeating: 0, count: half)
        var imaginary = [Double](repeating: 0, count: half)
        var power = [Double](repeating: 0, count: half + 1)
        real.withUnsafeMutableBufferPointer { realPointer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                var split = DSPDoubleSplitComplex(realp: realPointer.baseAddress!, imagp: imaginaryPointer.baseAddress!)
                samples.withUnsafeBufferPointer { source in
                    source.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: half) { complex in
                        vDSP_ctozD(complex, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zripD(setup, &split, 1, vDSP_Length(log2n), FFTDirection(FFT_FORWARD))
                // Packed format: DC in realp[0], Nyquist in imagp[0].
                power[0] = split.realp[0] * split.realp[0]
                power[half] = split.imagp[0] * split.imagp[0]
                for bin in 1..<half {
                    power[bin] = split.realp[bin] * split.realp[bin] + split.imagp[bin] * split.imagp[bin]
                }
            }
        }
        return power
    }
}

/// A tiny, fully specified PRNG so seeded noise is identical on every machine
/// and every OS release, which `SystemRandomNumberGenerator` is not.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func nextUniform() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}

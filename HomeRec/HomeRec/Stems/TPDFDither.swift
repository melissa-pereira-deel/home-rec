//
//  TPDFDither.swift
//  HomeRec
//
//  Rounding with triangular (TPDF) dither for 16-bit stems, and the exact
//  hand-off of the chosen codes to the take's own `WAVWriter`.
//
//  Why dither at all: a separated stem is often far quieter than the mix (a
//  bass line under a loud vocal, a reverb tail), and `WAVWriter` truncates.
//  Truncation has a dead zone of ±1 LSB around zero, so a quiet passage below
//  one step either vanishes or turns into distortion that follows the signal.
//  Rounding with TPDF noise of ±1 LSB makes the error independent of the
//  signal: a tone at a third of an LSB comes out as that tone plus a flat
//  noise floor.
//
//  Why not change `WAVWriter`: it writes every WAV take, and its bytes are
//  pinned by golden-file tests. So the codes are chosen here and handed to it
//  as floats it truncates back to exactly those codes (`wavWriterInput`). The
//  take path stays byte-identical, and the stems still go through the same
//  encoder.
//
//  Why seeded: a stem job can run twice (a clip re-run, a restart after a
//  pause), and the same job must produce the same bytes each time. The seed is
//  derived from the job's id, and every stem draws from its own stream, so the
//  noise in different stems is uncorrelated and adds as power, not amplitude,
//  when the stems are summed back.
//
//  Threading: plain values with no shared state. One `TPDFDither` belongs to
//  one stem of one writer.
//

import Foundation

/// A TPDF dither source: each draw is `u₁ + u₂ − 1`, with `u₁, u₂` uniform in
/// [0, 1), so it is triangular on (−1, 1) LSB with mean 0.
///
/// The generator is xoshiro256** seeded through SplitMix64: fast, with good
/// statistics in every bit, and fully specified, so a seed gives the same
/// noise on every Mac and every OS release (`SystemRandomNumberGenerator`
/// cannot be seeded, and Swift's `Hasher` is randomised per process).
nonisolated struct TPDFDither: Sendable {

    /// The 16-bit scale. The same 32 767 the take writer uses
    /// (`WAVWriter.writeBuffer`), so stems and mix share one integer grid.
    static let pcm16Scale: Float = 32_767

    /// The largest code. The smallest is its negation: the take writer clamps
    /// to ±1.0 before scaling, so it can never produce −32 768, and stems keep
    /// the same symmetric range.
    static let maximumCode: Int32 = 32_767

    private var state: (UInt64, UInt64, UInt64, UInt64)

    init(seed: UInt64) {
        var splitMix = seed
        state = (Self.splitMix64(&splitMix), Self.splitMix64(&splitMix),
                 Self.splitMix64(&splitMix), Self.splitMix64(&splitMix))
    }

    /// A seed derived from a job's id, so a re-run of the same job dithers
    /// identically.
    static func seed(forJob id: UUID) -> UInt64 {
        let bytes = id.uuid
        let high = [bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5, bytes.6, bytes.7]
        let low = [bytes.8, bytes.9, bytes.10, bytes.11, bytes.12, bytes.13, bytes.14, bytes.15]
        func pack(_ part: [UInt8]) -> UInt64 { part.reduce(0) { $0 << 8 | UInt64($1) } }
        var mixer = pack(high) ^ (pack(low) &* 0x9E37_79B9_7F4A_7C15)
        return splitMix64(&mixer)
    }

    /// The seed of one stem's stream within a job. Keyed by the stem's name
    /// (FNV-1a, stable across processes), not its position, so reordering the
    /// stems never changes a stem's noise.
    static func seed(_ jobSeed: UInt64, stem: StemKind) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in stem.rawValue.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        var mixer = jobSeed ^ hash
        return splitMix64(&mixer)
    }

    /// One TPDF draw in LSB, in (−1, 1).
    mutating func next() -> Float {
        uniform() + uniform() - 1
    }

    /// Uniform in [0, 1), from the top 24 bits so every value is an exact
    /// `Float`.
    private mutating func uniform() -> Float {
        Float(nextBits() >> 40) * 0x1p-24
    }

    private mutating func nextBits() -> UInt64 {
        let result = rotateLeft(state.1 &* 5, 7) &* 9
        let shifted = state.1 << 17
        state.2 ^= state.0
        state.3 ^= state.1
        state.1 ^= state.2
        state.0 ^= state.3
        state.2 ^= shifted
        state.3 = rotateLeft(state.3, 45)
        return result
    }

    private func rotateLeft(_ value: UInt64, _ count: UInt64) -> UInt64 {
        (value << count) | (value >> (64 - count))
    }

    private static func splitMix64(_ state: inout UInt64) -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    // MARK: Quantisation

    /// `clamp(round(x · 32767 + d), −32767, 32767)`: rounding to nearest (ties
    /// to even), never truncation. `x` must be finite.
    static func pcm16Code(_ sample: Float, dither: Float) -> Int16 {
        let rounded = (sample * pcm16Scale + dither).rounded(.toNearestOrEven)
        return Int16(min(max(rounded, -Float(maximumCode)), Float(maximumCode)))
    }

    /// The float that `WAVWriter`, which clamps to ±1, scales by 32 767 and
    /// truncates toward zero, turns back into exactly `code`.
    ///
    /// Half a step further from zero than the code itself, so the truncation
    /// lands on the code with half a step to spare: the divide and the
    /// writer's multiply each round to 24 bits, which near full scale is about
    /// 1/250 of a step in all, far inside that margin. The two end codes
    /// come out just beyond ±1 and are clamped to it, which is exactly ±32 767.
    /// `TPDFDitherTests` checks every code through the real writer. (Without
    /// the nudge the round trip also happens to be exact for every code,
    /// measured; the nudge makes it hold by construction rather than by the
    /// rounding of two particular operations.)
    static func wavWriterInput(for code: Int16) -> Float {
        guard code != 0 else { return 0 }
        let nudge: Float = code > 0 ? 0.5 : -0.5
        return (Float(code) + nudge) / pcm16Scale
    }
}

//
//  SyntheticMusic.swift
//  StemsSpike
//
//  Deterministic, music-like stereo audio of any length, generated on the fly.
//
//  Why synthetic: the repo is public, so no real recordings; and a 60-minute
//  input held in memory (1.3 GB of Float) would swamp the footprint we are
//  measuring. Why music-like and never silent: the spec forbids silence as a
//  benchmark input (denormals slow the CPU path), and the model's work per
//  segment is fixed but its outputs (and so clip incidence) depend on content.
//
//  It is a pure function of the absolute frame index: any window can be
//  rendered independently and twice gives the same bytes. 120 bpm; a kick on
//  every beat, a snare on 2 and 4, hats on eighths, a four-chord progression
//  over a bass line, a vibrato lead with harmonics standing in for a voice, and
//  a −50 dB noise floor. The key changes every 8 bars, so no two segments of a
//  long track are the same.
//
//  `loud` passes the same mix through a tanh limiter (drive 3), the shape of a
//  loudly mastered track: peaks within 0.1 dB of full scale and a high RMS.
//  It exists to measure clip incidence in the separated stems (ruling #15).
//

import Foundation

nonisolated struct SyntheticMusic: Sendable {

    enum Master: String, Codable, Sendable {
        case normal
        case loud
    }

    static let sampleRate = 44_100
    let master: Master

    private static let beatLength = 22_050          // 120 bpm at 44.1 kHz
    private static let roots: [Float] = [55.0, 43.65, 65.41, 49.0, 58.27, 41.2]
    private static let progression: [Float] = [0, 7, 5, 3]   // semitones per bar
    private static let scale: [Float] = [0, 3, 5, 7, 10, 12]
    private static let leadHarmonics: [Float] = [1, 0.5, 0.6, 0.25, 0.15]
    private static let normalGain: Float = 0.42
    private static let loudDrive: Float = 3

    /// Writes `count` frames starting at absolute frame `start` as two planar runs.
    func render(start: Int, count: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        let sr = Float(Self.sampleRate)
        let twoPi = Float.pi * 2
        let loudNorm = tanhf(Self.loudDrive)
        for i in 0..<count {
            let t = start + i
            // Phases come from the frame index wrapped to a whole number of
            // beats, never from a Float of absolute seconds (which loses
            // sample resolution after a few minutes).
            let wrapped64 = Float(t % (64 * Self.sampleRate)) / sr
            let wrapped = Float(t % (16 * Self.sampleRate)) / sr
            let beat = t / Self.beatLength
            let tau = Float(t % Self.beatLength) / sr
            let bar = beat / 4
            let beatInBar = beat % 4
            let section = bar / 8
            let root = Self.roots[section % Self.roots.count]
            let chordRoot = root * powf(2, Self.progression[bar % 4] / 12)

            // Kick: a pitch-swept sine with a fast decay.
            let kickPhase = twoPi * (45 * tau + 110 * 0.035 * (1 - expf(-tau / 0.035)))
            let kick = 0.9 * sinf(kickPhase) * expf(-tau / 0.18)

            // Snare on beats 2 and 4: noise plus a short tone.
            var snare: Float = 0
            if beatInBar == 1 || beatInBar == 3 {
                snare = 0.35 * noise(t, 1) * expf(-tau / 0.09) + 0.25 * sinf(twoPi * 185 * tau) * expf(-tau / 0.05)
            }

            // Hats on eighths: differenced noise is roughly high-passed.
            let tau8 = Float(t % (Self.beatLength / 2)) / sr
            let hat = 0.12 * (noise(t, 2) - noise(t - 1, 2)) * 0.5 * expf(-tau8 / 0.025)

            // Bass: a four-harmonic saw, plucked per beat.
            let bassNote = chordRoot * 2 * (beatInBar == 2 ? 1.5 : 1)
            let bassEnv = min(1, tau / 0.005) * expf(-tau / 0.6)
            var bass: Float = 0
            for h in 1...4 {
                bass += sinf(twoPi * bassNote * Float(h) * wrapped64) / Float(h)
            }
            bass *= 0.35 * bassEnv

            // Chords: a triad two octaves up, slightly detuned between channels.
            let third: Float = section % 2 == 0 ? 3 : 4
            let swell = 0.6 + 0.4 * sinf(twoPi * 0.25 * wrapped)
            var chordL: Float = 0
            var chordR: Float = 0
            for note in 0..<3 {
                let interval: Float = note == 0 ? 0 : (note == 1 ? third : 7)
                let f = chordRoot * 4 * powf(2, interval / 12)
                chordL += sinf(twoPi * f * wrapped) + 0.3 * sinf(twoPi * 2 * f * wrapped)
                chordR += sinf(twoPi * f * 1.003 * wrapped) + 0.3 * sinf(twoPi * 2 * f * 1.003 * wrapped)
            }
            chordL *= 0.06 * swell
            chordR *= 0.06 * swell

            // Lead: a new pentatonic note every half beat, vibrato, voice-like harmonics.
            var lead: Float = 0
            if bar % 8 >= 2 {
                let halfBeat = t / (Self.beatLength / 2)
                let tauH = Float(t % (Self.beatLength / 2)) / sr
                let degree = Self.scale[Int(hash(UInt64(halfBeat), 3) % UInt64(Self.scale.count))]
                let f = chordRoot * 8 * powf(2, degree / 12)
                let vibrato = 0.006 * f / 5.5 * -cosf(twoPi * 5.5 * wrapped)
                let env = min(1, tauH / 0.02) * (0.7 + 0.3 * expf(-tauH / 0.1))
                for (index, weight) in Self.leadHarmonics.enumerated() {
                    let h = Float(index + 1)
                    lead += weight * sinf(twoPi * h * (f * wrapped + vibrato))
                }
                lead = 0.16 * env * lead + 0.01 * noise(t, 4) * env
            }

            let floor = 0.003 * noise(t, 5)
            var l = kick + 0.8 * snare + 0.6 * hat + bass + chordL + lead + floor
            var r = kick + 0.6 * snare + 1.0 * hat + bass + chordR + lead + 0.003 * noise(t, 6)
            l *= Self.normalGain
            r *= Self.normalGain
            if master == .loud {
                l = tanhf(Self.loudDrive * l) / loudNorm * 0.99
                r = tanhf(Self.loudDrive * r) / loudNorm * 0.99
            }
            left[i] = l
            right[i] = r
        }
    }

    /// White noise in [−1, 1), a pure function of (frame, stream).
    @inline(__always)
    private func noise(_ t: Int, _ stream: UInt64) -> Float {
        Float(hash(UInt64(bitPattern: Int64(t)), stream) >> 40) / Float(1 << 23) - 1
    }

    /// splitmix64 of the frame index, salted per stream.
    @inline(__always)
    private func hash(_ value: UInt64, _ stream: UInt64) -> UInt64 {
        var z = value &+ stream &* 0x9E37_79B9_7F4A_7C15 &+ 0x6A09_E667_F3BC_C909
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

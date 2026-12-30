//
//  TrackStatistics.swift
//  HomeRec
//
//  Whole-track statistics from the engine's first pass (BL-189f1).
//
//  Three consumers:
//    · Normalisation, matching `demucs/api.py` `Separator.separate_tensor`:
//      `ref = wav.mean(0)` (mono), `wav = (wav − ref.mean()) / (ref.std() + 1e-8)`,
//      outputs `· (std + 1e-8) + mean`. `std` is torch's default, the unbiased
//      (N − 1) estimator.
//    · A model with a loudness target instead (`homerec.targetRMSDBFS`): the whole
//      track is scaled so that the RMS of its music (`MusicLevel`) over both
//      channels is the target, and nothing is subtracted.
//    · Silence (review ruling #16): a take whose **peak** over every channel and
//      every frame is below −60 dBFS is skipped after pass 1, before any model
//      loads. The peak is taken per channel, not on the mono mix, so a take whose
//      channels cancel (L = −R) is not mistaken for silence.
//
//  Streaming: a 2-hour take never fits in memory, so the mix arrives in blocks of
//  any size. Samples are folded in fixed 4096-frame groups aligned to the start of
//  the track (Welford/Chan merge in `Double`), so the result is bit-for-bit the
//  same however the caller happens to chunk its reads.
//

import Accelerate
import Foundation

/// Running mono mean and unbiased standard deviation, and the RMS and peak of
/// both channels, of a stereo track.
nonisolated struct TrackStatistics: Sendable {

    /// `api.py`'s guard against dividing by a zero standard deviation.
    static let epsilon = 1e-8
    /// A take is silent when its peak is strictly below this (ruling #16).
    static let silenceThresholdDBFS = -60.0
    /// Frames folded together; fixed so the result is independent of read sizes.
    static let groupSize = 4096

    /// What pass 2 needs, and what decides "silent".
    struct Summary: Equatable, Sendable {
        let frameCount: Int64
        /// Mean of the mono mix `(L + R) / 2`.
        let mean: Double
        /// Unbiased (N − 1) standard deviation of the mono mix; 0 for fewer than 2 frames.
        let standardDeviation: Double
        /// Largest absolute sample over both channels.
        let peak: Float
        /// RMS over both channels; 0 for an empty track.
        let rootMeanSquare: Double
        /// RMS of the music alone; nil if there is none, or nobody asked for it
        /// (`init(findsMusicLevel:)`).
        let musicRMS: Double?

        /// The RMS that a loudness target is for.
        var levelRMS: Double { MusicLevel.levelRMS(wholeTrack: rootMeanSquare, music: musicRMS) }

        /// `std + 1e-8`: the divisor for normalising and the factor for restoring.
        var scale: Double { standardDeviation + TrackStatistics.epsilon }

        /// What a model's input is normalised with, `(x − offset) / scale`, and
        /// its stems restored with: the mean and deviation, or, for a model
        /// that asks for a loudness, whatever brings the music's RMS to it.
        ///
        /// A silent track has no level to bring anywhere; it never gets this
        /// far (`isSilent`).
        func level(targetRMSDBFS: Double?) -> (offset: Double, scale: Double) {
            guard let targetRMSDBFS else { return (mean, scale) }
            return (0, levelRMS / pow(10, targetRMSDBFS / 20))
        }

        /// `20 · log10(peak)`; `-infinity` for digital silence.
        var peakDBFS: Double { peak > 0 ? 20 * log10(Double(peak)) : -.infinity }
        /// Ruling #16: peak below −60 dBFS over the whole mix.
        var isSilent: Bool { peakDBFS < TrackStatistics.silenceThresholdDBFS }
    }

    private(set) var frameCount: Int64 = 0
    private(set) var peak: Float = 0
    /// Sum of the squares of both channels, added in the track's order, so it
    /// doesn't depend on read sizes either.
    private var squares = 0.0
    /// Statistics of the completed groups.
    private var foldedCount = 0.0
    private var foldedMean = 0.0
    private var foldedM2 = 0.0
    /// The current, incomplete group of mono samples.
    private var group = [Double](repeating: 0, count: TrackStatistics.groupSize)
    private var groupCount = 0
    /// Only for a model with a loudness target; the others don't pay for it.
    private var music: MusicLevel?

    /// - Parameter findsMusicLevel: Whether the summary will be asked for a level
    ///   with a loudness target.
    init(findsMusicLevel: Bool = false) {
        if findsMusicLevel { music = MusicLevel() }
    }

    /// Adds one block of planar stereo. `left` and `right` must be the same length.
    mutating func accumulate(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) {
        precondition(left.count == right.count, "channels differ in length")
        let count = left.count
        guard count > 0, let l = left.baseAddress, let r = right.baseAddress else { return }

        var leftPeak: Float = 0
        var rightPeak: Float = 0
        vDSP_maxmgv(l, 1, &leftPeak, vDSP_Length(count))
        vDSP_maxmgv(r, 1, &rightPeak, vDSP_Length(count))
        peak = max(peak, leftPeak, rightPeak)
        frameCount += Int64(count)
        music?.accumulate(left: l, right: r, count: count)

        var index = 0
        while index < count {
            let take = min(Self.groupSize - groupCount, count - index)
            let start = groupCount
            var sum = squares
            group.withUnsafeMutableBufferPointer { buffer in
                for i in 0..<take {
                    let (left, right) = (Double(l[index + i]), Double(r[index + i]))
                    buffer[start + i] = (left + right) * 0.5
                    sum += left * left + right * right
                }
            }
            squares = sum
            groupCount += take
            index += take
            if groupCount == Self.groupSize {
                fold(groupCount)
                groupCount = 0
            }
        }
    }

    /// Array convenience for tests and small callers.
    mutating func accumulate(left: [Float], right: [Float]) {
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in accumulate(left: l, right: r) }
        }
    }

    /// The statistics of everything accumulated so far. Does not consume state.
    var summary: Summary {
        var copy = self
        if copy.groupCount > 0 { copy.fold(copy.groupCount) }
        let n = copy.foldedCount
        return Summary(
            frameCount: frameCount,
            mean: n > 0 ? copy.foldedMean : 0,
            standardDeviation: n > 1 ? (copy.foldedM2 / (n - 1)).squareRoot() : 0,
            peak: peak,
            rootMeanSquare: frameCount > 0 ? (squares / Double(2 * frameCount)).squareRoot() : 0,
            musicRMS: music?.rootMeanSquare
        )
    }

    /// Chan et al.'s pairwise merge of the current group into the running totals.
    /// The group's own mean and M2 are taken in two passes, which keeps a DC
    /// offset from costing precision.
    private mutating func fold(_ count: Int) {
        let (groupMean, groupM2): (Double, Double) = group.withUnsafeBufferPointer { buffer in
            var sum = 0.0
            for i in 0..<count { sum += buffer[i] }
            let mean = sum / Double(count)
            var m2 = 0.0
            for i in 0..<count {
                let d = buffer[i] - mean
                m2 += d * d
            }
            return (mean, m2)
        }
        let n = Double(count)
        let total = foldedCount + n
        let delta = groupMean - foldedMean
        foldedMean += delta * n / total
        foldedM2 += groupM2 + delta * delta * foldedCount * n / total
        foldedCount = total
    }
}

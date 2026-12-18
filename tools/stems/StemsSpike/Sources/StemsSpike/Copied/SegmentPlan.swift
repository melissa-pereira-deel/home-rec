//  COPIED VERBATIM from HomeRec/HomeRec/Stems/SegmentPlan.swift at 0189f02 (BL-189a2).
//  The spike is a separate SwiftPM package so it never touches the app's
//  Xcode project; it copies rather than imports. Do not edit here: if the
//  app's version changes, re-copy it.
//
//  SegmentPlan.swift
//  HomeRec
//
//  How a whole track is cut into model-sized segments and stitched back, matching
//  `demucs.apply.apply_model(split=True, shifts=0)` (BL-189f1).
//
//  From `demucs/apply.py`:
//    · `stride = int((1 − overlap) · L)`; offsets are `range(0, N, stride)`.
//    · Each chunk is `TensorChunk(mix, offset, L)`: its valid length is
//      `min(L, N − offset)`, and `padded(L)` centres it in an `L`-frame window
//      starting at `offset − (L − length) // 2`, filled with **real neighbouring
//      samples** where they exist and zeros only outside `[0, N)`.
//    · The model's `L`-frame output is `center_trim`med back to `length`.
//    · `weight = cat(arange(1, L//2 + 1), arange(L − L//2, 0, −1))`, divided by
//      its max, raised to `transition_power`. A chunk contributes
//      `weight[:length] · out` and `weight[:length]` to the running sums; the
//      track is `sum / sum_weight`. Note `weight[:length]`: a short last chunk
//      uses the *start* of the triangle, not a centred slice of it.
//
//  The segment is the model's training length; a smaller window is not an
//  option (review ruling #13).
//

import Foundation

/// The chunking of a `totalFrames`-long track for a model with a fixed segment.
nonisolated struct SegmentPlan: Equatable, Sendable {

    /// One model call.
    struct Chunk: Equatable, Sendable {
        let index: Int
        /// First track frame this chunk's output covers.
        let offset: Int
        /// Valid frames: `min(segmentLength, totalFrames − offset)`.
        let length: Int
        /// Track frame of the padded window's first element. Negative when the
        /// window starts before the track.
        let windowStart: Int
        /// The real track samples inside the window, clipped to `[0, totalFrames)`.
        let sourceRange: Range<Int>
        /// Zeros before and after `sourceRange` in the window (outside the track only).
        let padLeft: Int
        let padRight: Int
        /// `center_trim` of the model's `segmentLength` output back to `length`:
        /// drop `trimLeft` at the start and `trimRight` at the end. `trimLeft`
        /// always equals `offset − windowStart`.
        let trimLeft: Int
        let trimRight: Int
    }

    let totalFrames: Int
    let segmentLength: Int
    let overlap: Double
    let transitionPower: Double
    /// `int((1 − overlap) · segmentLength)`.
    let stride: Int
    let chunkCount: Int
    /// The full transition weight vector (`segmentLength` values); chunk *k* uses
    /// its first `chunk(k).length` entries.
    let weights: [Float]

    /// - Precondition: `segmentLength > 0`, a positive stride, `transitionPower ≥ 1`
    ///   (`SpectrogramConfig.validate()` checks all three for a model).
    init(totalFrames: Int, segmentLength: Int, overlap: Double, transitionPower: Double = 1) {
        precondition(totalFrames >= 0, "negative track length")
        precondition(segmentLength > 0, "segment must be positive")
        precondition(transitionPower >= 1, "apply_model rejects transition_power < 1")
        let stride = Int((1 - overlap) * Double(segmentLength))
        precondition(stride > 0, "overlap leaves no stride")
        self.totalFrames = totalFrames
        self.segmentLength = segmentLength
        self.overlap = overlap
        self.transitionPower = transitionPower
        self.stride = stride
        chunkCount = (totalFrames + stride - 1) / stride
        weights = Self.transitionWeights(segmentLength: segmentLength, power: transitionPower)
    }

    /// The plan for a model described by `config`.
    init(totalFrames: Int, config: SpectrogramConfig) {
        self.init(
            totalFrames: totalFrames,
            segmentLength: config.segmentFrames,
            overlap: config.overlap,
            transitionPower: config.transitionPower
        )
    }

    /// Chunk `index` in `0 ..< chunkCount`.
    func chunk(_ index: Int) -> Chunk {
        precondition(index >= 0 && index < chunkCount, "chunk index out of range")
        let offset = index * stride
        let length = min(segmentLength, totalFrames - offset)
        let delta = segmentLength - length
        let windowStart = offset - delta / 2
        let sourceStart = max(0, windowStart)
        let sourceEnd = min(totalFrames, windowStart + segmentLength)
        return Chunk(
            index: index,
            offset: offset,
            length: length,
            windowStart: windowStart,
            sourceRange: sourceStart..<sourceEnd,
            padLeft: sourceStart - windowStart,
            padRight: windowStart + segmentLength - sourceEnd,
            trimLeft: delta / 2,
            trimRight: delta - delta / 2
        )
    }

    /// The weights chunk's trimmed output is multiplied by, one per valid frame:
    /// `weight[:length]`, the *start* of the triangle even for a short last chunk.
    /// A slice of `weights`, so it allocates nothing.
    func weights(for chunk: Chunk) -> ArraySlice<Float> {
        weights[0..<chunk.length]
    }

    /// Track frames `[0, finalisedThrough(afterChunk: k))` receive no further
    /// contribution once chunk `k` has been added, so they can be normalised and
    /// emitted: `min(totalFrames, (k + 1) · stride)`.
    func finalisedThrough(afterChunk index: Int) -> Int {
        precondition(index >= 0 && index < chunkCount, "chunk index out of range")
        return min(totalFrames, (index + 1) * stride)
    }

    /// The most chunks that can cover one frame: 2 at 25 % overlap. Sizes the
    /// engine's accumulation ring.
    var maximumOverlap: Int { (segmentLength + stride - 1) / stride }

    /// Writes chunk's `segmentLength`-frame model input for one channel:
    /// zeros, then the real samples of `sourceRange`, then zeros.
    ///
    /// - Parameters:
    ///   - source: contiguous track samples of one channel, starting at track
    ///     frame `sourceFirstFrame`, covering at least `chunk.sourceRange`.
    ///   - destination: at least `segmentLength` floats.
    func fillWindow(
        for chunk: Chunk,
        from source: UnsafeBufferPointer<Float>,
        sourceFirstFrame: Int,
        into destination: UnsafeMutableBufferPointer<Float>
    ) {
        precondition(destination.count >= segmentLength, "window buffer too small")
        precondition(
            sourceFirstFrame <= chunk.sourceRange.lowerBound
                && sourceFirstFrame + source.count >= chunk.sourceRange.upperBound,
            "source does not cover the chunk's samples"
        )
        guard let out = destination.baseAddress, let input = source.baseAddress else { return }
        out.update(repeating: 0, count: chunk.padLeft)
        out.advanced(by: chunk.padLeft).update(
            from: input.advanced(by: chunk.sourceRange.lowerBound - sourceFirstFrame),
            count: chunk.sourceRange.count
        )
        out.advanced(by: chunk.padLeft + chunk.sourceRange.count).update(repeating: 0, count: chunk.padRight)
    }

    /// `(cat(arange(1, L//2 + 1), arange(L − L//2, 0, −1)) / max) ** power`, in
    /// Float32 like torch (integers below 2²⁴ convert exactly, so each value is one
    /// correctly rounded division).
    private static func transitionWeights(segmentLength l: Int, power: Double) -> [Float] {
        let half = l / 2
        let peak = Float(l - half)
        return (0..<l).map { i in
            let ramp = Float(i < half ? i + 1 : l - i) / peak
            switch power {
            case 1: return ramp
            case 2: return ramp * ramp
            default: return powf(ramp, Float(power))
            }
        }
    }
}

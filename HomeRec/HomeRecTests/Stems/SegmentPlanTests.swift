//
//  SegmentPlanTests.swift
//  HomeRecTests
//
//  BL-189f1: chunking, padding, trims and transition weights against
//  `demucs.apply.apply_model(split=True, shifts=0)`, recorded by
//  `tools/stems/python/f1_make_dsp_fixtures.py` with a stand-in model.
//

import Testing
import Foundation
@testable import HomeRec

struct SegmentPlanTests {

    /// Every case the script recorded: the HTDemucs segment, a 0.5 s synthetic one
    /// and tiny exhaustive ones (odd and even `L`, transition power 2).
    static let caseIndices = Array(0..<19)

    @Test("The parameterised range covers every recorded plan")
    func everyRecordedPlanIsTested() throws {
        #expect(try F1Fixtures.reference().plans.count == Self.caseIndices.count)
    }

    @Test("Chunks, padding, trims and weights equal apply_model's", arguments: caseIndices)
    func matchesApplyModel(index: Int) throws {
        let ref = try F1Fixtures.reference().plans[index]
        let plan = SegmentPlan(
            totalFrames: ref.totalFrames,
            segmentLength: ref.segmentLength,
            overlap: ref.overlap,
            transitionPower: ref.transitionPower
        )
        let label = "L=\(ref.segmentLength) N=\(ref.totalFrames)"
        #expect(plan.stride == ref.stride, "\(label)")
        #expect(plan.chunkCount == ref.chunks.count, "\(label)")
        for (k, expected) in ref.chunks.enumerated() where k < plan.chunkCount {
            let chunk = plan.chunk(k)
            let actual = F1Fixtures.Plan.Chunk(
                offset: chunk.offset, length: chunk.length,
                sourceStart: chunk.sourceRange.lowerBound, sourceEnd: chunk.sourceRange.upperBound,
                padLeft: chunk.padLeft, padRight: chunk.padRight,
                trimLeft: chunk.trimLeft, trimRight: chunk.trimRight
            )
            #expect(actual == expected, "\(label) chunk \(k)")
            #expect(chunk.trimLeft == chunk.offset - chunk.windowStart)
        }
        for (i, w) in zip(ref.weightIndices, ref.weights) {
            #expect(plan.weights[i] == w, "\(label) weight[\(i)]")
        }
    }

    /// The stand-in model returned the constant `k + 1` from call `k`, so the
    /// track is `Σ w·c / Σ w`. Reproducing it in Float32, in chunk order, pins the
    /// weight slice `w[:length]`, the accumulation and the final division.
    @Test("Overlap-add of chunk-constant outputs equals apply_model's", arguments: caseIndices)
    func overlapAddMatchesApplyModel(index: Int) throws {
        let ref = try F1Fixtures.reference().plans[index]
        let plan = SegmentPlan(
            totalFrames: ref.totalFrames,
            segmentLength: ref.segmentLength,
            overlap: ref.overlap,
            transitionPower: ref.transitionPower
        )
        var sum = [Float](repeating: 0, count: plan.totalFrames)
        var weight = [Float](repeating: 0, count: plan.totalFrames)
        for k in 0..<plan.chunkCount {
            let chunk = plan.chunk(k)
            let value = Float(k + 1)
            for (i, w) in plan.weights(for: chunk).enumerated() {
                sum[chunk.offset + i] += w * value
                weight[chunk.offset + i] += w
            }
        }
        for (frame, expected) in zip(ref.olaProbeFrames, ref.olaProbeValues) {
            let actual = sum[frame] / weight[frame]
            #expect(abs(actual - expected) <= 1e-6 * expected, "N=\(ref.totalFrames) frame \(frame)")
        }
    }

    /// With an identity "model", overlap-add must give the input back at every
    /// frame: each frame is covered, the window holds the right real samples, the
    /// trim lines the output up, and the normalised weights sum to 1.
    @Test("Overlap-add of an identity model reconstructs every frame", arguments: [
        (22_050, 1), (22_050, 22_049), (22_050, 22_050), (22_050, 22_051),
        (22_050, 2 * 22_050 + 17), (22_050, 5 * 22_050 + 12_345),
        (343_980, 66_150), (343_980, 343_980), (343_980, 343_981), (343_980, 2 * 343_980 + 17),
    ])
    func identityReconstructs(segment: Int, frames: Int) {
        let plan = SegmentPlan(totalFrames: frames, segmentLength: segment, overlap: 0.25)
        let track = (0..<frames).map { Float($0 % 9973) - 4986 }   // no zeros in real samples near pads
        var sum = [Float](repeating: 0, count: frames)
        var weight = [Float](repeating: 0, count: frames)
        var cover = [Int](repeating: 0, count: frames)
        var window = [Float](repeating: .nan, count: segment)

        for k in 0..<plan.chunkCount {
            let chunk = plan.chunk(k)
            track.withUnsafeBufferPointer { source in
                window.withUnsafeMutableBufferPointer {
                    plan.fillWindow(for: chunk, from: source, sourceFirstFrame: 0, into: $0)
                }
            }
            #expect(window[..<chunk.padLeft].allSatisfy { $0 == 0 })
            #expect(window[(segment - chunk.padRight)...].allSatisfy { $0 == 0 })
            // center_trim: output index trimLeft + i is track frame offset + i.
            let weights = plan.weights(for: chunk)
            #expect(weights.count == chunk.length)
            for (i, w) in weights.enumerated() {
                sum[chunk.offset + i] += w * window[chunk.trimLeft + i]
                weight[chunk.offset + i] += w
                cover[chunk.offset + i] += 1
            }
        }
        var worst: Float = 0
        for n in 0..<frames { worst = max(worst, abs(sum[n] / weight[n] - track[n]) / max(1, abs(track[n]))) }
        #expect(worst <= 1e-6, "relative error \(worst)")
        #expect(weight.allSatisfy { $0 > 0 }, "a frame got no weight")
        #expect(cover.allSatisfy { (1...plan.maximumOverlap).contains($0) })
        // The trims always add back up to a full segment.
        for k in 0..<plan.chunkCount {
            let chunk = plan.chunk(k)
            #expect(chunk.trimLeft + chunk.length + chunk.trimRight == segment)
            #expect(chunk.padLeft + chunk.sourceRange.count + chunk.padRight == segment)
        }
    }

    /// The engine reads windows from an input ring whose first element is some
    /// later track frame, not frame 0. Each window must equal the one filled from
    /// the whole track, including when the ring starts exactly at the window's
    /// first real sample and when the window starts before the track.
    @Test("fillWindow honours a non-zero sourceFirstFrame", arguments: [
        // (segment, frames, chunk, ring starts this many frames before sourceRange)
        (22_050, 200_000, 0, 0),        // window straddles the track (and ring) start
        (22_050, 200_000, 1, 0),        // ring starts exactly at the first real sample
        (22_050, 200_000, 1, 1_234),
        (22_050, 200_000, 4, 7),
        (22_050, 30_000, 1, 0),         // short last chunk: zeros on the right
        (22_050, 30_000, 1, 99),
    ])
    func fillWindowFromRing(segment: Int, frames: Int, chunkIndex: Int, lead: Int) {
        let plan = SegmentPlan(totalFrames: frames, segmentLength: segment, overlap: 0.25)
        let chunk = plan.chunk(chunkIndex)
        let track = (0..<frames).map { Float($0 + 1) }
        let first = max(0, chunk.sourceRange.lowerBound - lead)
        // A ring-sized buffer: the track from `first` on, then unrelated data, so a
        // window read from the wrong place shows up instead of running off the end.
        let ring = Array(track[first...]) + [Float](repeating: -1, count: 2 * segment)

        var expected = [Float](repeating: .nan, count: segment)
        var actual = [Float](repeating: .nan, count: segment)
        track.withUnsafeBufferPointer { source in
            expected.withUnsafeMutableBufferPointer {
                plan.fillWindow(for: chunk, from: source, sourceFirstFrame: 0, into: $0)
            }
        }
        ring.withUnsafeBufferPointer { source in
            actual.withUnsafeMutableBufferPointer {
                plan.fillWindow(for: chunk, from: source, sourceFirstFrame: first, into: $0)
            }
        }
        #expect(actual == expected)
        #expect(actual[chunk.padLeft] == Float(chunk.sourceRange.lowerBound + 1))
    }

    @Test("Frames before finalisedThrough(k) receive no later contribution", arguments: [
        (22_050, 1), (22_050, 22_051), (22_050, 100_000), (343_980, 2 * 343_980 + 17),
    ])
    func finalisedThrough(segment: Int, frames: Int) {
        let plan = SegmentPlan(totalFrames: frames, segmentLength: segment, overlap: 0.25)
        var previous = 0
        for k in 0..<plan.chunkCount {
            let done = plan.finalisedThrough(afterChunk: k)
            #expect(done > previous, "finalised frontier must advance")
            for later in (k + 1)..<plan.chunkCount {
                #expect(plan.chunk(later).offset >= done)
            }
            // Everything up to the frontier has already been covered.
            #expect(plan.chunk(k).offset + plan.chunk(k).length >= done)
            previous = done
        }
        #expect(previous == frames)
    }

    @Test("HTDemucs: 25 % overlap, stride 257 985, at most two chunks per frame")
    func htdemucsGeometry() {
        let plan = SegmentPlan(totalFrames: 10 * 44_100 * 60, config: .htdemucs)
        #expect(plan.segmentLength == 343_980)
        #expect(plan.stride == 257_985)
        #expect(plan.maximumOverlap == 2)
        #expect(plan.weights.count == 343_980)
        #expect(plan.weights[343_980 / 2] == 1)
        #expect(SegmentPlan(totalFrames: 0, config: .htdemucs).chunkCount == 0)
    }
}

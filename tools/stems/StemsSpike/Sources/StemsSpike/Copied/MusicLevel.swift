//  COPIED VERBATIM from HomeRec/HomeRec/Stems/MusicLevel.swift at c26b3e9 (BL-189n2).
//  The spike is a separate SwiftPM package so it never touches the app's
//  Xcode project; it copies rather than imports. Do not edit here: if the
//  app's version changes, re-copy it.
//
//  MusicLevel.swift
//  HomeRec
//
//  How loud the music in a recording is, without the silence around it
//  (BL-189n2). For models that ask for a loudness (`homerec.targetRMSDBFS`):
//  people start the recorder, wait, play one song and stop, and the RMS of all
//  of that is lower than the song's, so the song would be fed too loud.
//
//  The track is cut into blocks, counted from its first frame, and each block's
//  level goes into a histogram. The third loudest block says where the music
//  is; the RMS of the blocks around that level is the music's. Unless that is
//  far from the whole track's RMS, the whole track's is used.
//
//  The rule and its numbers were chosen by measurement, on synthetic songs, in
//  `tools/stems/python/loudness.py`; change both together. They are the app's,
//  not a model's, so they aren't in the metadata.
//
//  Known misses: music shorter than about 3 seconds, which looks like a click,
//  most of all in noise. And noise less than about 15 dB below the music counts
//  as music, so a long stretch of it still makes the song too loud.
//
//  Blocks have fixed places in the track and samples are added in its order, so
//  the result is bit for bit the same whatever the reads.
//

import Foundation

/// The levels of a stereo track's blocks, collected in one pass, in fixed memory.
nonisolated struct MusicLevel: Sendable {

    /// 0.74 s: longer than a click, short enough that music fills some of them.
    static let blockFrames = 32_768
    /// A quieter block is silence to any recorder, whatever else is in the track.
    static let floorDBFS = -100.0
    /// Fine enough that a block on the wrong side of an edge doesn't matter.
    static let binDB = 0.5
    /// From the floor to +10 dBFS; anything louder shares the last one.
    static let binCount = 220
    /// The third loudest, because a click touches at most two blocks.
    static let rank = 3
    /// … but of a few blocks, one a third of the way down.
    static let rankShare = 3
    /// 15 dB below: keeps a song's quieter parts, drops silence and room noise.
    static let binsBelow = 30
    /// 10 dB above: keeps its loudest parts, drops a click's block.
    static let binsAbove = 20
    /// An ordinary song, fades and quiet verse included, keeps exactly the level
    /// of the whole track.
    static let toleranceDB = 1.0

    private struct Bin {
        var energy = 0.0
        var frames = 0
        var blocks = 0
    }

    private var bins = [Bin](repeating: Bin(), count: MusicLevel.binCount)
    /// The current, incomplete block: the sum of both channels' squares.
    private var energy = 0.0
    private var frames = 0

    /// Adds the next frames of the track.
    mutating func accumulate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) {
        var index = 0
        while index < count {
            let end = index + min(Self.blockFrames - frames, count - index)
            var sum = energy
            frames += end - index
            while index < end {
                let (l, r) = (Double(left[index]), Double(right[index]))
                sum += l * l + r * r
                index += 1
            }
            energy = sum
            if frames == Self.blockFrames { closeBlock() }
        }
    }

    private mutating func closeBlock() {
        let power = energy / Double(2 * frames)
        // Also false for a block with a sample that isn't a number.
        if power >= pow(10, Self.floorDBFS / 10) {
            let position = (10 * log10(power) - Self.floorDBFS) / Self.binDB
            // The smaller of the two first: an infinite one has no `Int`.
            let bin = Int(min(position, Double(Self.binCount - 1)))
            bins[bin].energy += energy
            bins[bin].frames += frames
            bins[bin].blocks += 1
        }
        energy = 0
        frames = 0
    }

    /// The RMS of the music, both channels; nil when no block is above the floor.
    /// Doesn't consume state.
    var rootMeanSquare: Double? {
        var copy = self
        if copy.frames > 0 { copy.closeBlock() }
        let bins = copy.bins
        let blocks = bins.reduce(0) { $0 + $1.blocks }
        guard blocks > 0 else { return nil }

        var left = max(1, min(Self.rank, blocks / Self.rankShare))
        var reference = Self.binCount
        while left > 0 {
            reference -= 1
            left -= bins[reference].blocks
        }
        let music = bins[max(0, reference - Self.binsBelow)...min(Self.binCount - 1, reference + Self.binsAbove)]
        let energy = music.reduce(0) { $0 + $1.energy }
        let frames = music.reduce(0) { $0 + $1.frames }
        return (energy / Double(2 * frames)).squareRoot()
    }

    /// The RMS a loudness target is for: the music's, or the whole track's when
    /// the two are close or there is no music to find.
    static func levelRMS(wholeTrack: Double, music: Double?) -> Double {
        guard let music, !(abs(20 * log10(wholeTrack / music)) <= toleranceDB) else { return wholeTrack }
        return music
    }
}

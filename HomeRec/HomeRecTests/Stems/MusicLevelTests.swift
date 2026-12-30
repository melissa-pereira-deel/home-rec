//
//  MusicLevelTests.swift
//  HomeRecTests
//
//  BL-189n2: the level a model with a loudness target is fed at, when there is
//  silence, noise or a click around the music. The expected numbers are
//  `loudness.py`'s, written by `loudness_make_fixtures.py`, which also says how
//  to make each recording; none is stored as audio.
//

import Foundation
import Testing
@testable import HomeRec

struct MusicLevelTests {

    // MARK: - The recordings, as the script makes them

    struct Reference: Decodable {
        let seed: UInt32
        let period: Int
        let cases: [Case]
    }

    struct Case: Decodable, CustomTestStringConvertible {
        struct Run: Decodable {
            let frames: Int
            let gain: Double
            let isNoise: Bool

            init(from decoder: Decoder) throws {
                var values = try decoder.unkeyedContainer()
                frames = try values.decode(Int.self)
                gain = try values.decode(Double.self)
                isNoise = try values.decode(String.self) == "noise"
            }
        }

        let name: String
        let runs: [Run]
        let clicks: [[Int]]
        /// The RMS over all of it, over its music, and the one the rule picks.
        let whole: Double
        let gated: Double
        let level: Double

        var testDescription: String { name }
    }

    private static let reference: Reference = {
        do {
            return try JSONDecoder().decode(Reference.self, from: Data(contentsOf: F1Fixtures.url(of: "loudness_reference.json")))
        } catch {
            fatalError("loudness_reference.json: \(error)")
        }
    }()

    private static let noise: [[Float]] = {
        let both = F1Fixtures.signal(channels: 2, length: reference.period, seed: reference.seed)
        return [Array(both[..<reference.period]), Array(both[reference.period...])]
    }()

    private static func recording(_ name: String) throws -> (left: [Float], right: [Float]) {
        let made = try #require(reference.cases.first { $0.name == name })
        var channels: [[Float]] = [[], []]
        let total = made.runs.reduce(0) { $0 + $1.frames }
        for c in 0..<2 {
            channels[c].reserveCapacity(total)
            for run in made.runs {
                let (start, gain) = (channels[c].count, Float(run.gain))
                if run.isNoise {
                    // Whole periods at a time: minutes of audio, in a Debug build.
                    let period = noise[c].map { $0 * gain }
                    var at = start
                    while at < start + run.frames {
                        let from = at % period.count
                        let count = min(period.count - from, start + run.frames - at)
                        channels[c].append(contentsOf: period[from..<(from + count)])
                        at += count
                    }
                } else {
                    channels[c].append(contentsOf: repeatElement(gain, count: run.frames))
                }
            }
            for click in made.clicks {
                for i in click[0]..<(click[0] + click[1]) { channels[c][i] = 1 }
            }
        }
        return (channels[0], channels[1])
    }

    /// `reads`: the size of the next read, given what is left.
    private static func summary(_ audio: (left: [Float], right: [Float]), findsMusic: Bool = true,
                                reads: (Int) -> Int = { $0 }) -> TrackStatistics.Summary {
        var statistics = TrackStatistics(findsMusicLevel: findsMusic)
        audio.left.withUnsafeBufferPointer { left in
            audio.right.withUnsafeBufferPointer { right in
                var start = 0
                while start < left.count {
                    let end = start + min(left.count - start, reads(left.count - start))
                    statistics.accumulate(left: UnsafeBufferPointer(rebasing: left[start..<end]),
                                          right: UnsafeBufferPointer(rebasing: right[start..<end]))
                    start = end
                }
            }
        }
        return statistics.summary
    }

    private static func levels(_ dBFS: [Double], frames: Int = MusicLevel.blockFrames) -> (left: [Float], right: [Float]) {
        let samples = dBFS.flatMap { [Float](repeating: Float(pow(10, $0 / 20)), count: frames) }
        return (samples, samples)
    }

    // MARK: - Against the reference

    private static let tenMinutes = "a loud moment in ten silent minutes"

    @Test(arguments: reference.cases.filter { $0.name != tenMinutes })
    func theLevelIsTheReferences(made: Case) throws {
        try Self.expectTheReferences(made)
    }

    /// On its own, because it takes as long as the others together.
    @Test func aLoudMomentInTenSilentMinutesHasItsOwnLevel() throws {
        let made = try #require(Self.reference.cases.first { $0.name == Self.tenMinutes })
        try Self.expectTheReferences(made)
        #expect(20 * log10(made.level / made.whole) > 20, "the whole track's would be far off")
    }

    /// The two add a block's squares in another order, hence not to the last bit.
    private static func expectTheReferences(_ made: Case) throws {
        let summary = try Self.summary(Self.recording(made.name))
        #expect(abs(summary.rootMeanSquare / made.whole - 1) < 1e-9)
        #expect(abs(summary.levelRMS / made.level - 1) < 1e-9,
                "\(20 * log10(summary.levelRMS)) instead of \(20 * log10(made.level)) dBFS")
        // What the rule compared, too: a wrong gate may still be within a decibel.
        #expect(abs((summary.musicRMS ?? summary.rootMeanSquare) / made.gated - 1) < 1e-9)
        let level = summary.level(targetRMSDBFS: -16)
        #expect(level.offset == 0)
        #expect(level.scale == summary.levelRMS / pow(10, -16 / 20))
    }

    /// Not nearly: the very number the whole track gives.
    @Test(arguments: ["song", "fades", "a fifth silent"])
    func anOrdinarySongKeepsTheWholeTracksLevel(name: String) throws {
        let summary = try Self.summary(Self.recording(name))
        #expect(summary.levelRMS == summary.rootMeanSquare)
    }

    /// The network hears the same song, however long the recorder ran around it.
    @Test func silenceAndNoiseAroundASongDontChangeItsLevel() throws {
        let song = try Self.summary(Self.recording("song")).levelRMS
        for name in ["silence around", "noise around"] {
            let around = try Self.summary(Self.recording(name))
            // The two blocks at its ends are partly silent.
            #expect(abs(20 * log10(around.levelRMS / song)) < 0.5)
            #expect(20 * log10(around.rootMeanSquare / song) < -6, "the whole track's would be far off")
        }
    }

    // MARK: - Any read size

    @Test(arguments: ["silence around", "a click across two blocks", "a last block of one frame"])
    func theReadsDontMatter(name: String) throws {
        let audio = try Self.recording(name)
        let whole = Self.summary(audio)
        var random = SplitMix64(seed: 0x10D)
        for _ in 0..<2 {
            #expect(Self.summary(audio) { _ in 1 + Int(random.next() % 90_000) } == whole)
        }
        #expect(Self.summary(audio) { _ in MusicLevel.blockFrames } == whole)
        #expect(Self.summary(audio) { _ in MusicLevel.blockFrames - 1 } == whole)
        let short = (left: Array(audio.left.suffix(40_000)), right: Array(audio.right.suffix(40_000)))
        #expect(Self.summary(short) { _ in 1 } == Self.summary(short))
    }

    // MARK: - Nothing to find

    @Test func anEmptyOrSilentTrackHasNoMusic() {
        for frames in [0, 1, MusicLevel.blockFrames, 100_000] {
            let summary = Self.summary(Self.levels([-.infinity], frames: frames))
            #expect(summary.musicRMS == nil)
            #expect(summary.levelRMS == 0)
            #expect(summary.isSilent)
        }
    }

    /// Loud enough not to be silent, but no block holds enough of it.
    @Test func whatIsBelowTheFloorIsLeveledByTheWholeTrack() {
        var audio = Self.levels([-.infinity], frames: 100_000)
        audio.left[50_000] = 0.0011
        let summary = Self.summary(audio)
        #expect(!summary.isSilent)
        #expect(summary.musicRMS == nil)
        #expect(summary.levelRMS == summary.rootMeanSquare && summary.levelRMS > 0)
    }

    /// Nothing the file can hold may stop the app. What isn't a number is refused
    /// later, when the model's output isn't one either.
    @Test(arguments: [Float.nan, .infinity, -.infinity, .greatestFiniteMagnitude])
    func samplesOutOfAnyRangeDontCrash(sample: Float) {
        var audio = Self.levels([-20, -20, -20, -20])
        audio.right[40_000] = sample
        _ = Self.summary(audio).level(targetRMSDBFS: -16)
    }

    /// The cases the rule is known to miss: too short, or in noise too close to
    /// the music. Not the right level, but never one that breaks the arithmetic.
    @Test(arguments: ["one sample in a silent minute", "half a second in noise", "noise close below"])
    func theKnownMissesStayFiniteAndBounded(name: String) throws {
        let audio = name == "noise close below"
            ? Self.levels([Double](repeating: -34, count: 95) + [Double](repeating: -20, count: 5))
            : try Self.recording(name)
        let summary = Self.summary(audio)
        let gain = 1 / summary.level(targetRMSDBFS: -16).scale
        #expect(gain.isFinite && gain > 0)
        // The floor is what bounds it: nothing quieter than −100 dBFS is music.
        #expect(20 * log10(gain) <= 84)
    }

    // MARK: - Only when asked

    /// A model without a target is normalised as before, by the same numbers.
    @Test func aModelWithoutATargetIsUntouched() throws {
        let audio = try Self.recording("silence around")
        let (with, without) = (Self.summary(audio), Self.summary(audio, findsMusic: false))
        #expect(without.musicRMS == nil && with.musicRMS != nil)
        #expect(with.level(targetRMSDBFS: nil) == without.level(targetRMSDBFS: nil))
        #expect(without.level(targetRMSDBFS: nil) == (without.mean, without.scale))
        #expect((with.peak, with.rootMeanSquare) == (without.peak, without.rootMeanSquare))
    }
}

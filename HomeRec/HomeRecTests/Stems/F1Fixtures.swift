//
//  F1Fixtures.swift
//  HomeRecTests
//
//  BL-189f1: the Swift half of `tools/stems/python/f1_make_dsp_fixtures.py`.
//
//  The Python script writes Demucs's own outputs for synthetic inputs; it never
//  stores the inputs. They are regenerated here bit for bit, so the two input
//  generators below must change together with the script's `lcg` and `signal`.
//

import Foundation
@testable import HomeRec

enum F1Fixtures {

    // MARK: - Deterministic inputs (mirror the script exactly)

    /// Numerical Recipes LCG; the top 24 bits as a signed value / 2²³ (exact in Float).
    static func lcg(seed: UInt32, count: Int) -> [Float] {
        var state = seed
        let scale = Float(1.0 / 8_388_608.0)
        return (0..<count).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: state) >> 8) * scale
        }
    }

    /// Planar `[channels, length]`: `0.5·noise + 0.25·saw + dc`, each op rounded to Float.
    static func signal(channels: Int, length: Int, seed: UInt32) -> [Float] {
        let dc: [Float] = [0.0625, -0.03125]
        var out = [Float]()
        out.reserveCapacity(channels * length)
        for c in 0..<channels {
            let noise = lcg(seed: seed &+ UInt32(7919 * c), count: length)
            for n in 0..<length {
                let saw = Float((n * (37 + 11 * c)) % 1024 - 512) / 512
                let x = Float(0.5) * noise[n] + Float(0.25) * saw
                out.append(x + dc[c % 2])
            }
        }
        return out
    }

    /// Sorted union of `[start, stop, step]` ranges, as the script's `expand`.
    static func expand(_ ranges: [[Int]]) -> [Int] {
        Array(Set(ranges.flatMap { r in Swift.stride(from: r[0], to: r[1], by: r[2]) })).sorted()
    }

    // MARK: - Reference files

    struct Reference: Decodable {
        let demucs: String
        let spectrograms: [String: Spectrogram]
        let cacLayout: Layout
        let plans: [Plan]
        let statistics: Statistics
    }

    struct Spectrogram: Decodable {
        let kind: String
        let nfft: Int
        let hop: Int
        let length: Int
        let seed: UInt32
        let shape: [Int]
        let binRanges: [[Int]]?
        let frames: [Int]?
        let stems: [Int]?
        let sampleRanges: [[Int]]?
        let file: String
        let torchRoundTripSnrDb: Double?
        let roundTripFile: String?
        let roundTripRanges: [[Int]]?
    }

    struct Layout: Decodable {
        let channels: Int
        let bins: Int
        let frames: Int
        let sources: Int
        let packed: [Float]
        let unpackedReal: [Float]
        let unpackedImag: [Float]
    }

    struct Plan: Decodable {
        struct Chunk: Decodable, Equatable {
            let offset: Int
            let length: Int
            let sourceStart: Int
            let sourceEnd: Int
            let padLeft: Int
            let padRight: Int
            let trimLeft: Int
            let trimRight: Int
        }
        let segmentLength: Int
        let sampleRate: Int
        let totalFrames: Int
        let overlap: Double
        let transitionPower: Double
        let stride: Int
        let chunks: [Chunk]
        let weightIndices: [Int]
        let weights: [Float]
        let olaProbeFrames: [Int]
        let olaProbeValues: [Float]
    }

    struct Statistics: Decodable {
        let seed: UInt32
        let length: Int
        let mean: Double
        let std: Double
        let peak: Float
    }

    static func reference() throws -> Reference {
        try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url(of: "f1_dsp_reference.json")))
    }

    /// A little-endian Float32 file.
    static func floats(_ file: String) throws -> [Float] {
        let data = try Data(contentsOf: url(of: file))
        return data.withUnsafeBytes { raw in
            (0..<data.count / 4).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
    }

    /// Synchronized folders copy the fixtures flat into the test bundle's resources;
    /// fall back to the source tree so a run outside the bundle still finds them.
    private static func url(of file: String) throws -> URL {
        let name = (file as NSString).deletingPathExtension
        let ext = (file as NSString).pathExtension
        if let bundled = Bundle(for: BundleToken.self).url(forResource: name, withExtension: ext) {
            return bundled
        }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: file])
        }
        return source
    }

    private final class BundleToken {}

    // MARK: - Measures

    /// `10·log10(Σref² / Σ(test − ref)²)`, in Double. +∞ for an exact match.
    static func snrDB(reference: [Float], test: [Float]) -> Double {
        precondition(reference.count == test.count, "length mismatch")
        var signal = 0.0
        var noise = 0.0
        for (r, t) in zip(reference, test) {
            signal += Double(r) * Double(r)
            let e = Double(t) - Double(r)
            noise += e * e
        }
        return noise == 0 ? .infinity : 10 * log10(signal / noise)
    }

    /// A configuration with the fixture's STFT geometry and HTDemucs's everything else.
    static func config(nfft: Int, hop: Int) -> SpectrogramConfig {
        var config = SpectrogramConfig.htdemucs
        config.nfft = nfft
        config.hop = hop
        return config
    }
}

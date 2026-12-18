//
//  StemFixtures.swift
//  HomeRecTests
//
//  The Swift half of `tools/stems/python/make_fixtures.py`: finding, unpacking and
//  compiling the committed stand-in models, and the analytic oracles they are
//  checked against.
//
//  The oracles below are written from the script's definitions, not from the
//  runner's output, so a runner bug can't make its own expected value. The
//  constants must change together with the script's `GAIN_A`, `GAIN_B`,
//  `BAND_EDGES`, `mixer_w`, `mixer_v`, `EPS` and `NAN_THRESHOLD`.
//

import CoreML
import Foundation
import Testing
@testable import HomeRec

enum StemFixtures {

    // MARK: - Geometry (the script's constants)

    static let sampleRate = 44_100
    static let segmentFrames = 22_050
    static let nfft = 4096
    static let hop = 1024
    static let bins = 2048
    static let frames = 22  // ceil(22 050 / 1024)
    static let audioChannels = 2
    static let cacChannels = 4
    /// The real model's output order, mirrored by every stand-in.
    static let sources = ["drums", "bass", "other", "vocals"]

    static var mixCount: Int { audioChannels * segmentFrames }
    static var specCount: Int { cacChannels * bins * frames }

    // MARK: - Fixture files

    /// Synchronized folders copy the fixtures flat into the test bundle; fall
    /// back to the source tree so a run outside the bundle still finds them.
    static func url(of file: String) throws -> URL {
        let name = (file as NSString).deletingPathExtension
        let ext = (file as NSString).pathExtension
        if let bundled = Bundle(for: BundleToken.self).url(forResource: name, withExtension: ext) {
            return bundled
        }
        let source = sourceDirectory.appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: file])
        }
        return source
    }

    /// `HomeRecTests/Fixtures/Stems/` in the source tree.
    static var sourceDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()      // Stems
            .deletingLastPathComponent()      // HomeRecTests
            .appendingPathComponent("Fixtures/Stems", isDirectory: true)
    }

    private final class BundleToken {}

    // MARK: - Unpacking

    typealias ExtractionError = StemArchiveExtractor.Failure

    /// Unpacks a stand-in `.aar` with the app's own extractor and returns its
    /// package, so every fixture goes through the code that ships.
    static func extract(_ archive: URL, into staging: URL,
                        maxEntryBytes: Int = 64 << 20, maxTotalBytes: Int = 256 << 20,
                        maxEntries: Int = 256) throws -> URL {
        let limits = StemArchiveExtractor.Limits(maxEntries: maxEntries, maxEntryBytes: UInt64(maxEntryBytes),
                                                 maxTotalBytes: UInt64(maxTotalBytes))
        return try StemArchiveExtractor.extract(archive, into: staging, limits: limits).package
    }

    /// Writes archives in the generator's format (`AA01` entries in a `pbze`
    /// container of stored blocks), including entries AppleArchive's own
    /// encoder and decoder refuse, so the extractor's checks can be reached.
    enum TestArchive {
        struct Entry {
            var path: String
            /// `D` directory, `F` file, `L` symlink, `H` hard link.
            var type: Character
            var data: Data? = nil
            var link: String? = nil
            /// Declares a 64-bit data size without supplying the bytes.
            var declaredSize: UInt64? = nil
        }

        /// - Parameter blockBytes: the block size the container declares; the
        ///   payload is always one stored block.
        static func write(_ entries: [Entry], to url: URL, blockBytes: UInt64 = 4 << 20) throws {
            var payload = Data()
            for entry in entries {
                var fields = Data("TYP1".utf8) + Data([entry.type.asciiValue ?? 0])
                fields += string("PAT", entry.path)
                if let link = entry.link { fields += string("LNK", link) }
                fields += Data("MOD2".utf8) + little(UInt64(entry.type == "D" ? 0o755 : 0o644), 2)
                if let size = entry.declaredSize {
                    fields += Data("DATC".utf8) + little(size, 8)
                } else if let data = entry.data {
                    fields += Data("DATA".utf8) + little(UInt64(data.count), 2)
                }
                payload += Data("AA01".utf8) + little(UInt64(6 + fields.count), 2) + fields
                if entry.declaredSize == nil, let data = entry.data { payload += data }
            }
            var container = Data("pbze".utf8) + big(blockBytes)
            container += big(UInt64(payload.count)) + big(UInt64(payload.count)) + payload
            try container.write(to: url)
        }

        private static func string(_ key: String, _ value: String) -> Data {
            Data((key + "P").utf8) + little(UInt64(value.utf8.count), 2) + Data(value.utf8)
        }

        private static func little(_ value: UInt64, _ width: Int) -> Data {
            Data((0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) })
        }

        private static func big(_ value: UInt64) -> Data {
            Data((0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) })
        }
    }

    /// A fresh directory under the test process's temporary folder.
    static func makeTemporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("homerec-stems-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Unpacks and compiles `standin-<name>.aar` with the same call production
    /// uses. Compiled once per process and shared: compiling is the slow part,
    /// and a compiled model is read-only.
    static func compiledStandIn(_ name: String) async throws -> URL {
        try await CompiledCache.shared.url(for: name)
    }

    private actor CompiledCache {
        static let shared = CompiledCache()
        private var compiled: [String: URL] = [:]

        func url(for name: String) async throws -> URL {
            if let url = compiled[name] { return url }
            let work = try StemFixtures.makeTemporaryDirectory(name)
            let package = try StemFixtures.extract(try StemFixtures.url(of: "standin-\(name).aar"),
                                                   into: work.appendingPathComponent("staging"))
            let url = try await MLModel.compileModel(at: package)
            compiled[name] = url
            return url
        }
    }

    // MARK: - Deterministic inputs

    /// SplitMix64, so every run and every machine sees the same samples.
    struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        /// Uniform in [-1, 1).
        mutating func nextSigned() -> Float {
            Float(Int64(bitPattern: next()) >> 40) / Float(1 << 23)
        }
    }

    /// `count` samples uniform in `[-scale, scale) + offset`.
    static func noise(count: Int, seed: UInt64, scale: Float = 0.5, offset: Float = 0) -> [Float] {
        var rng = SplitMix64(state: seed)
        return (0..<count).map { _ in rng.nextSigned() * scale + offset }
    }

    // MARK: - Oracles (Double precision)

    static let gainA: [Double] = [0.125, 0.1875, 0.0625, 0.125]
    static let gainB: [Double] = [0.0625, 0.125, 0.1875, 0.125]
    static let bandEdges = [0, 64, 256, 768, 2048]
    static let epsilon = 1e-5
    static let nanThreshold = 0.5

    static func mixerW(_ k: Int, _ c: Int, _ j: Int) -> Double {
        let numerator: Int = (k * 7 + c * 3 + j * 5) % 9 - 4
        return Double(numerator) / 8
    }

    static func mixerV(_ k: Int, _ c: Int, _ j: Int) -> Double {
        let numerator: Int = (k * 5 + c * 7 + j * 3) % 7 - 3
        return Double(numerator) / 4
    }

    /// What `standin-<name>` computes, in the contract's contiguous layouts:
    /// `spec_out` `[S][2C][F][T]` and `wave_out` `[S][C][L]`.
    static func reference(_ name: String, mix: [Float], spec: [Float]) -> (specOut: [Double], waveOut: [Double]) {
        let sourceCount = sources.count
        let mixD = mix.map(Double.init)
        let specD = spec.map(Double.init)
        func perSource(_ x: [Double], _ factor: (Int, Int) -> Double) -> [Double] {
            var out = [Double]()
            out.reserveCapacity(x.count * sourceCount)
            for k in 0..<sourceCount { for (i, v) in x.enumerated() { out.append(v * factor(k, i)) } }
            return out
        }
        switch name {
        case "identity":
            return (perSource(specD) { _, _ in 1 }, perSource(mixD) { _, _ in 1 })
        case "nan":
            let mean = mixD.reduce(0, +) / Double(mixD.count)
            let factor = mean > nanThreshold ? Double.nan : 1
            return (perSource(specD) { _, _ in factor }, perSource(mixD) { _, _ in factor })
        case "gains":
            return (perSource(specD) { k, _ in gainA[k] }, perSource(mixD) { k, _ in gainB[k] })
        case "bands":
            let planeBins = frames
            return (perSource(specD) { k, i in
                let bin = (i / planeBins) % bins
                return (bandEdges[k]..<bandEdges[k + 1]).contains(bin) ? 1 : 0
            }, perSource(mixD) { _, _ in 0 })
        case "mixer":
            let g = 1 + tanh(mixD.map(abs).reduce(0, +) / Double(mixD.count))
            return (mixed(specD, channels: cacChannels, gain: g, matrix: mixerW),
                    mixed(mixD, channels: audioChannels, gain: g, matrix: mixerV))
        default:
            preconditionFailure("no oracle for \(name)")
        }
    }

    /// HTDemucs-style: normalise by the mean and unbiased std of all of `x`,
    /// mix channels per source, scale by `gain`, de-normalise.
    private static func mixed(_ x: [Double], channels: Int, gain: Double,
                              matrix: (Int, Int, Int) -> Double) -> [Double] {
        let n = Double(x.count)
        let mean = x.reduce(0, +) / n
        let std = (x.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / (n - 1)).squareRoot()
        let plane = x.count / channels
        var out = [Double](repeating: 0, count: x.count * sources.count)
        for k in 0..<sources.count {
            for c in 0..<channels {
                for i in 0..<plane {
                    var y = 0.0
                    for j in 0..<channels { y += matrix(k, c, j) * (x[j * plane + i] - mean) / (epsilon + std) }
                    out[(k * channels + c) * plane + i] = gain * y * std + mean
                }
            }
        }
        return out
    }

    // MARK: - MLMultiArray access that honours strides

    /// Element offsets of every logical index, in row-major order.
    static func offsets(of array: MLMultiArray) -> [Int] {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        var result = [0]
        for axis in shape.indices {
            result = result.flatMap { base in (0..<shape[axis]).map { base + $0 * strides[axis] } }
        }
        return result
    }

    static func logicalFloats(_ array: MLMultiArray) -> [Float] {
        precondition(array.dataType == .float32)
        let offsets = offsets(of: array)
        return array.withUnsafeBufferPointer(ofType: Float.self) { buffer in offsets.map { buffer[$0] } }
    }

    static func write(_ values: [Float], into array: MLMultiArray) {
        precondition(array.dataType == .float32 && array.count == values.count)
        let offsets = offsets(of: array)
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            for (value, offset) in zip(values, offsets) { buffer[offset] = value }
        }
    }

    /// `10·log10(Σref² / Σ(test − ref)²)`. +∞ for an exact match.
    static func snrDB<C: Collection>(reference: [Double], test: C) -> Double where C.Element == Float {
        precondition(reference.count == test.count, "length mismatch")
        var signal = 0.0
        var noise = 0.0
        for (r, t) in zip(reference, test) {
            signal += r * r
            let e = Double(t) - r
            noise += e * e
        }
        return noise == 0 ? .infinity : 10 * log10(signal / noise)
    }
}

/// `TEST_RUNNER_HR_COREML=0` skips every test that runs a Core ML model; unset
/// or `1` runs them.
///
/// The fallback for a CI image that can't run Core ML (05 §1.4): set the
/// variable in the workflow, and the Core ML suites skip *by name*, so they
/// show up in the skipped count instead of passing silently. They are then
/// run on the dev Mac before every release. The `TEST_RUNNER_` prefix is
/// required, as for `HR_SNAPSHOT` (see `ReskinSnapshots`).
enum StemsCoreMLGate {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["HR_COREML"] != "0"
    }
}

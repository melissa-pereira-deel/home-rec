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

import AppleArchive
import CoreML
import Foundation
import System
import Testing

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

    enum ExtractionError: Error, Equatable {
        case unreadable
        /// An absolute path, a `..` component or an empty path.
        case unsafePath(String)
        /// Anything but a regular file or a directory (links, devices, …).
        case unsupportedEntry(String)
        case noPackage
    }

    /// Unpacks a stand-in `.aar` into `directory` and returns its single
    /// top-level `.mlpackage`.
    ///
    /// Test scaffolding, written defensively because one fixture exists to
    /// attack an extractor: every path is checked before anything is written,
    /// and only plain files and directories are created.
    static func extract(_ archive: URL, into directory: URL) throws -> URL {
        guard let file = ArchiveByteStream.fileStream(
                  path: FilePath(archive.path), mode: .readOnly, options: [],
                  permissions: FilePermissions(rawValue: 0o644)),
              let decompressed = ArchiveByteStream.decompressionStream(readingFrom: file),
              let decoder = ArchiveStream.decodeStream(readingFrom: decompressed)
        else { throw ExtractionError.unreadable }
        defer {
            try? decoder.close()
            try? decompressed.close()
            try? file.close()
        }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var packages: Set<String> = []
        while let header = try decoder.readHeader() {
            guard case .string(_, let path)? = header.field(forKey: .init("PAT")) else {
                throw ExtractionError.unsafePath("")
            }
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty, !path.hasPrefix("/"),
                  components.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." })
            else { throw ExtractionError.unsafePath(path) }
            let target = directory.appendingPathComponent(path)
            switch header.entryType {
            case .directory?:
                try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
            case .regularFile?:
                var data = Data()
                if case .blob(let key, let size, _)? = header.field(forKey: .init("DAT")) {
                    data = Data(count: Int(size))
                    try data.withUnsafeMutableBytes { try decoder.readBlob(key: key, into: $0) }
                }
                try fileManager.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
                try data.write(to: target)
            default:
                throw ExtractionError.unsupportedEntry(path)
            }
            if let top = components.first, top.hasSuffix(".mlpackage") { packages.insert(String(top)) }
        }
        guard packages.count == 1, let package = packages.first else { throw ExtractionError.noPackage }
        return directory.appendingPathComponent(package, isDirectory: true)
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
            let package = try StemFixtures.extract(try StemFixtures.url(of: "standin-\(name).aar"), into: work)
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

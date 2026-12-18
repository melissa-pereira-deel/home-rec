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
        /// The staging directory already exists; extraction only ever
        /// writes into a directory it created itself.
        case stagingExists
        /// Not an `AA01` entry stream, or a field this reader doesn't know.
        case malformed
        /// The stream ended inside an entry.
        case truncated
        /// An absolute path, a `.` or `..` component, an empty component or
        /// an empty path.
        case unsafePath(String)
        /// Anything but a regular file or a directory (symlinks, hard links,
        /// devices, …).
        case unsupportedEntry(String)
        /// One blob is larger than `maxEntryBytes`.
        case entryTooLarge(String)
        /// The blobs together exceed `maxTotalBytes`.
        case totalTooLarge
        case noPackage
    }

    /// Unpacks a stand-in `.aar` into `staging`, a directory this creates
    /// (it must not exist yet), and returns its single top-level
    /// `.mlpackage`. On any error `staging` is deleted again.
    ///
    /// Written to be lifted into the installer (BL-189e3), because one
    /// fixture exists to attack it. AppleArchive decompresses; the entries
    /// are then parsed here, not by AppleArchive's decoder, so every check
    /// below is this code's own and is tested by feeding it the entries the
    /// system decoder would refuse first:
    /// - every path is checked before anything is written for it;
    /// - only plain files and directories are created, never a link;
    /// - each blob is capped at `maxEntryBytes` and all blobs together at
    ///   `maxTotalBytes`, compared as `UInt64` before any conversion, so a
    ///   hostile 64-bit size can neither trap nor allocate.
    static func extract(_ archive: URL, into staging: URL,
                        maxEntryBytes: Int = 64 << 20, maxTotalBytes: Int = 256 << 20) throws -> URL {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: staging.path) else { throw ExtractionError.stagingExists }
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            return try ArchiveReader.extract(archive, into: staging, maxEntryBytes: UInt64(maxEntryBytes),
                                             maxTotalBytes: UInt64(maxTotalBytes))
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }

    /// A minimal `AA01` reader over AppleArchive's decompression stream.
    private struct ArchiveReader {
        let stream: ArchiveByteStream

        static func extract(_ archive: URL, into staging: URL,
                            maxEntryBytes: UInt64, maxTotalBytes: UInt64) throws -> URL {
            guard let file = ArchiveByteStream.fileStream(
                      path: FilePath(archive.path), mode: .readOnly, options: [],
                      permissions: FilePermissions(rawValue: 0o644)),
                  let decompressed = ArchiveByteStream.decompressionStream(readingFrom: file)
            else { throw ExtractionError.unreadable }
            defer {
                try? decompressed.close()
                try? file.close()
            }
            let reader = ArchiveReader(stream: decompressed)
            let fileManager = FileManager.default
            var total: UInt64 = 0
            var packages: Set<String> = []

            while let header = try reader.readHeader() {
                // Sizes first: nothing is read, allocated or written for an
                // entry whose blobs break a cap.
                for blob in header.blobs {
                    guard blob.size <= maxEntryBytes else { throw ExtractionError.entryTooLarge(header.path) }
                    let (sum, overflow) = total.addingReportingOverflow(blob.size)
                    guard !overflow, sum <= maxTotalBytes else { throw ExtractionError.totalTooLarge }
                    total = sum
                }
                let components = header.path.split(separator: "/", omittingEmptySubsequences: false)
                guard !header.path.isEmpty, !header.path.hasPrefix("/"),
                      components.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." })
                else { throw ExtractionError.unsafePath(header.path) }
                let target = staging.appendingPathComponent(header.path)

                switch header.type {
                case UInt8(ascii: "D"):
                    try reader.skip(header.blobs)
                    try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
                case UInt8(ascii: "F"):
                    try fileManager.createDirectory(at: target.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
                    guard fileManager.createFile(atPath: target.path, contents: nil) else {
                        throw ExtractionError.unreadable
                    }
                    let handle = try FileHandle(forWritingTo: target)
                    defer { try? handle.close() }
                    for blob in header.blobs {
                        if blob.key == "DAT" {
                            try reader.copy(blob.size) { try handle.write(contentsOf: $0) }
                        } else {
                            try reader.skip([blob])
                        }
                    }
                default:
                    throw ExtractionError.unsupportedEntry(header.path)
                }
                if let top = components.first, top.hasSuffix(".mlpackage") { packages.insert(String(top)) }
            }
            guard packages.count == 1, let package = packages.first else { throw ExtractionError.noPackage }
            return staging.appendingPathComponent(package, isDirectory: true)
        }

        struct Header {
            var type: UInt8 = 0
            var path = ""
            /// Data blobs, in the order their bytes follow the header.
            var blobs: [(key: String, size: UInt64)] = []
        }

        /// Nil at a clean end of the stream.
        func readHeader() throws -> Header? {
            guard let prefix = try read(6, allowEnd: true) else { return nil }
            guard prefix[0..<4].elementsEqual("AA01".utf8) else { throw ExtractionError.malformed }
            let size = Int(prefix[4]) | Int(prefix[5]) << 8
            guard size >= 6, let body = try read(size - 6, allowEnd: false) else { throw ExtractionError.malformed }

            var header = Header()
            var at = body.startIndex
            func take(_ n: Int) throws -> ArraySlice<UInt8> {
                guard n >= 0, body.endIndex - at >= n else { throw ExtractionError.malformed }
                defer { at += n }
                return body[at..<(at + n)]
            }
            func little(_ bytes: ArraySlice<UInt8>) -> UInt64 {
                bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            }
            while at < body.endIndex {
                let tag = try take(4)
                let key = String(decoding: tag.prefix(3), as: UTF8.self)
                switch tag.last ?? 0 {
                case UInt8(ascii: "*"): break
                case UInt8(ascii: "1"):
                    let value = try take(1)
                    if key == "TYP" { header.type = value.first ?? 0 }
                case UInt8(ascii: "2"): _ = try take(2)
                case UInt8(ascii: "4"): _ = try take(4)
                case UInt8(ascii: "8"): _ = try take(8)
                case UInt8(ascii: "P"):
                    let length = Int(little(try take(2)))
                    let text = try take(length)
                    if key == "PAT" { header.path = String(decoding: text, as: UTF8.self) }
                case UInt8(ascii: "A"): header.blobs.append((key, little(try take(2))))
                case UInt8(ascii: "B"): header.blobs.append((key, little(try take(4))))
                case UInt8(ascii: "C"): header.blobs.append((key, little(try take(8))))
                case UInt8(ascii: "F"): _ = try take(4)    // CRC32
                case UInt8(ascii: "G"): _ = try take(20)   // SHA-1
                case UInt8(ascii: "H"): _ = try take(32)   // SHA-256
                case UInt8(ascii: "I"): _ = try take(48)   // SHA-384
                case UInt8(ascii: "J"): _ = try take(64)   // SHA-512
                case UInt8(ascii: "S"): _ = try take(8)    // timespec, seconds
                case UInt8(ascii: "T"): _ = try take(12)   // timespec, seconds + nanoseconds
                default: throw ExtractionError.malformed
                }
            }
            return header
        }

        /// Exactly `count` bytes; nil only for a clean end before the first
        /// byte when `allowEnd`.
        private func read(_ count: Int, allowEnd: Bool) throws -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: count)
            var filled = 0
            while filled < count {
                let n = try bytes.withUnsafeMutableBytes {
                    try stream.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[filled...]))
                }
                if n <= 0 {
                    if filled == 0 && allowEnd { return nil }
                    throw ExtractionError.truncated
                }
                filled += n
            }
            return bytes
        }

        /// Streams `size` bytes (already capped) to `sink` in 1 MiB chunks.
        func copy(_ size: UInt64, to sink: (Data) throws -> Void) throws {
            var remaining = size
            while remaining > 0 {
                let chunk = Int(min(remaining, 1 << 20))   // ≤ 1 MiB: exact
                guard let bytes = try read(chunk, allowEnd: false) else { throw ExtractionError.truncated }
                try sink(Data(bytes))
                remaining -= UInt64(chunk)
            }
        }

        func skip(_ blobs: [(key: String, size: UInt64)]) throws {
            for blob in blobs { try copy(blob.size) { _ in } }
        }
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

        static func write(_ entries: [Entry], to url: URL) throws {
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
            var container = Data("pbze".utf8) + big(4 << 20)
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

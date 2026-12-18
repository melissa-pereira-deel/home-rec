//
//  SegmentModel.swift
//  StemsSpike
//
//  The model, its preallocated buffers and one prediction: the same shape as
//  the app's `CoreMLSegmentRunner` (BL-189f3), reduced to what a measurement
//  needs. Inputs are `MLMultiArray`s over memory we own; outputs are handed to
//  Core ML as `outputBackings`, so a segment allocates nothing segment-sized
//  on our side. Without that the flatness check would measure our own
//  allocations rather than Core ML's.
//
//  The control mode (`useBackings: false`, `drainPools: false`) exists only
//  to prove the flatness metric can fail: Core ML then allocates fresh
//  outputs per prediction, and nothing drains autoreleased objects.
//
//  Note on `autoreleasepool`: it cannot contain an `await`, so it wraps the
//  synchronous part after each prediction (reading the result's feature
//  values), which is where autoreleased objects appear.
//

import CoreML
import CryptoKit
import Foundation

nonisolated enum Units: String, Codable, Sendable, CaseIterable {
    case cpuAndGPU
    case cpuOnly

    var coreML: MLComputeUnits { self == .cpuAndGPU ? .cpuAndGPU : .cpuOnly }
}

enum SpikeError: Error, CustomStringConvertible {
    case badModel(String)
    case badArguments(String)
    case child(String)

    var description: String {
        switch self {
        case .badModel(let text), .badArguments(let text), .child(let text): return text
        }
    }
}

/// The one place a configuration is made, as in the app.
nonisolated func modelConfiguration(_ units: Units) -> MLModelConfiguration {
    let configuration = MLModelConfiguration()
    configuration.computeUnits = units.coreML
    // Pinned: true would silently accumulate in FP16 on the GPU, and parity was measured in FP32.
    configuration.allowLowPrecisionAccumulationOnGPU = false
    precondition(configuration.allowLowPrecisionAccumulationOnGPU == false)
    return configuration
}

final class SegmentModel {
    static let segmentFrames = 343_980
    static let sources = 4
    static let channels = 2
    static let bins = 2048
    static let frames = 336
    static let mixCount = channels * segmentFrames
    static let specCount = channels * 2 * bins * frames
    static let specOutCount = sources * specCount
    static let waveOutCount = sources * channels * segmentFrames

    let units: Units
    let model: MLModel
    let mix: UnsafeMutablePointer<Float>
    let spec: UnsafeMutablePointer<Float>
    let specOut: UnsafeMutablePointer<Float>
    let waveOut: UnsafeMutablePointer<Float>
    let useBackings: Bool
    let drainPools: Bool
    /// Predictions whose outputs Core ML did not write into our backings.
    private(set) var outputCopyCount = 0
    private let arrays: [MLMultiArray]
    private let inputs: MLDictionaryFeatureProvider
    private let options: MLPredictionOptions

    static func load(compiledAt url: URL, units: Units, useBackings: Bool = true, drainPools: Bool = true) async throws -> SegmentModel {
        let model = try await MLModel.load(contentsOf: url, configuration: modelConfiguration(units))
        return try SegmentModel(model: model, units: units, useBackings: useBackings, drainPools: drainPools)
    }

    init(model: MLModel, units: Units, useBackings: Bool = true, drainPools: Bool = true) throws {
        let description = model.modelDescription
        let expected: [(String, [Int], Bool)] = [
            ("mix", [1, Self.channels, Self.segmentFrames], true),
            ("spec", [1, Self.channels * 2, Self.bins, Self.frames], true),
            ("spec_out", [1, Self.sources, Self.channels * 2, Self.bins, Self.frames], false),
            ("wave_out", [1, Self.sources, Self.channels, Self.segmentFrames], false),
        ]
        var made: [MLMultiArray] = []
        for (name, shape, isInput) in expected {
            let features = isInput ? description.inputDescriptionsByName : description.outputDescriptionsByName
            guard let constraint = features[name]?.multiArrayConstraint,
                  constraint.shape.map(\.intValue) == shape
            else {
                throw SpikeError.badModel("model does not have \(name) \(shape); is this cac-stft-htdemucs-v1?")
            }
            made.append(try Self.makeArray(shape))
        }
        self.model = model
        self.units = units
        self.useBackings = useBackings
        self.drainPools = drainPools
        arrays = made
        mix = made[0].dataPointer.assumingMemoryBound(to: Float.self)
        spec = made[1].dataPointer.assumingMemoryBound(to: Float.self)
        specOut = made[2].dataPointer.assumingMemoryBound(to: Float.self)
        waveOut = made[3].dataPointer.assumingMemoryBound(to: Float.self)
        inputs = try MLDictionaryFeatureProvider(dictionary: [
            "mix": MLFeatureValue(multiArray: made[0]),
            "spec": MLFeatureValue(multiArray: made[1]),
        ])
        options = MLPredictionOptions()
        if useBackings {
            options.outputBackings = ["spec_out": made[2], "wave_out": made[3]]
        }
    }

    private static func makeArray(_ shape: [Int]) throws -> MLMultiArray {
        let count = shape.reduce(1, *)
        let memory = UnsafeMutableRawPointer.allocate(byteCount: count * MemoryLayout<Float>.stride, alignment: 64)
        memory.initializeMemory(as: Float.self, repeating: 0, count: count)
        var strides = [Int](repeating: 1, count: shape.count)
        for axis in shape.indices.dropLast().reversed() { strides[axis] = strides[axis + 1] * shape[axis + 1] }
        return try MLMultiArray(dataPointer: memory, shape: shape.map { NSNumber(value: $0) }, dataType: .float32,
                                strides: strides.map { NSNumber(value: $0) }, deallocator: { $0.deallocate() })
    }

    /// One prediction on the current inputs; returns its wall time in seconds.
    /// The outputs are then in `specOut` / `waveOut`.
    @discardableResult
    func predict() async throws -> Double {
        // Core ML's async prediction runs off this actor, so the compiler sees
        // non-Sendable values leaving it. Safe here: Core ML only reads the
        // inputs and writes the backings during the call, and nothing else
        // touches them until it returns (the same reasoning as the app's runner).
        nonisolated(unsafe) let model = model
        nonisolated(unsafe) let inputs: any MLFeatureProvider = inputs
        nonisolated(unsafe) let options = options
        let start = monotonicSeconds()
        let result = try await model.prediction(from: inputs, options: options)
        let elapsed = monotonicSeconds() - start
        if drainPools {
            try autoreleasepool { try adopt(result) }
        } else {
            try adopt(result)
        }
        return elapsed
    }

    private func adopt(_ result: any MLFeatureProvider) throws {
        for (name, backing) in [("spec_out", arrays[2]), ("wave_out", arrays[3])] {
            guard let produced = result.featureValue(for: name)?.multiArrayValue else {
                throw SpikeError.badModel("prediction has no \(name)")
            }
            if produced === backing { continue }
            outputCopyCount += 1
            let shape = produced.shape.map(\.intValue)
            let strides = produced.strides.map(\.intValue)
            // Core ML's own arrays may pad the innermost axis; copy row by row.
            guard produced.dataType == .float32, strides.last == 1, shape == backing.shape.map(\.intValue) else {
                throw SpikeError.badModel("\(name) came back in a layout the spike does not handle")
            }
            let rowLength = shape.last!
            let rows = shape.dropLast().reduce(1, *)
            let destination = backing.dataPointer.assumingMemoryBound(to: Float.self)
            produced.withUnsafeBufferPointer(ofType: Float.self) { source in
                for row in 0..<rows {
                    var remainder = row
                    var offset = 0
                    for axis in stride(from: shape.count - 2, through: 0, by: -1) {
                        offset += (remainder % shape[axis]) * strides[axis]
                        remainder /= shape[axis]
                    }
                    (destination + row * rowLength).update(from: source.baseAddress! + offset, count: rowLength)
                }
            }
        }
    }

    /// SHA-256 of `spec_out` then `wave_out`, as raw bytes.
    func outputHash() -> String {
        var hasher = SHA256()
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: specOut, count: Self.specOutCount * 4))
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: waveOut, count: Self.waveOutCount * 4))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Per-source energy, peak and sum over `spec_out` and `wave_out` together.
    func outputSummary() -> [SourceSummary] {
        (0..<Self.sources).map { s in
            var energy = 0.0
            var peak: Float = 0
            var sum = 0.0
            for (base, count) in [(specOut + s * Self.specCount, Self.specCount),
                                  (waveOut + s * Self.channels * Self.segmentFrames, Self.channels * Self.segmentFrames)] {
                for i in 0..<count {
                    let v = base[i]
                    energy += Double(v) * Double(v)
                    sum += Double(v)
                    peak = max(peak, abs(v))
                }
            }
            return SourceSummary(energy: energy, peak: peak, sum: sum)
        }
    }

    /// The four stems of the current outputs as waveforms: iSTFT of `spec_out` plus `wave_out`.
    /// `into` holds `sources × channels × segmentFrames` floats.
    func stems(using spectrogram: HTDemucsSpectrogram, into out: UnsafeMutablePointer<Float>) {
        let perSource = Self.channels * Self.segmentFrames
        let specBuffer = UnsafeBufferPointer(start: UnsafePointer(specOut), count: Self.specOutCount)
        for s in 0..<Self.sources {
            let destination = out + s * perSource
            spectrogram.inverse(specBuffer, stem: s, length: Self.segmentFrames,
                                into: UnsafeMutableBufferPointer(start: destination, count: perSource))
            let wave = waveOut + s * perSource
            for i in 0..<perSource { destination[i] += wave[i] }
        }
    }
}

struct SourceSummary: Codable, Sendable, Equatable {
    var energy: Double
    var peak: Float
    var sum: Double
}

// MARK: - Model files

/// The same content hash a1's `convert.py` records as `packageSHA256`: SHA-256
/// over "relative path NUL file-SHA-256 LF" for every file, sorted, except that
/// `Manifest.json` (which carries random per-save IDs) contributes its item
/// structure instead. Matching a1's value proves we measured the package a1
/// checked.
func packageContentHash(_ package: URL) throws -> String {
    let files = try regularFiles(under: package).sorted()
    var outer = SHA256()
    for rel in files {
        let url = package.appendingPathComponent(rel)
        if rel == "Manifest.json" {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
            let entries = (object["itemInfoEntries"] as? [String: [String: Any]] ?? [:]).values
            let items = entries.map { entry in
                [entry["path"] as? String ?? "", entry["digestType"] as? String ?? "", entry["author"] as? String ?? ""]
            }.sorted { $0.lexicographicallyPrecedes($1) }
            // Python's repr of a list of 3-tuples of plain strings.
            let repr = "[" + items.map { "(" + $0.map { "'\($0)'" }.joined(separator: ", ") + ")" }.joined(separator: ", ") + "]"
            outer.update(data: Data("\(rel)\0\(repr)\n".utf8))
        } else {
            outer.update(data: Data("\(rel)\0\(try fileHash(url))\n".utf8))
        }
    }
    return outer.finalize().map { String(format: "%02x", $0) }.joined()
}

func fileHash(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func regularFiles(under root: URL) throws -> [String] {
    guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
        return []
    }
    var result: [String] = []
    let base = root.standardizedFileURL.path
    for case let url as URL in enumerator {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
        var rel = url.standardizedFileURL.path
        if rel.hasPrefix(base) { rel.removeFirst(base.count) }
        if rel.hasPrefix("/") { rel.removeFirst() }
        result.append(rel)
    }
    return result
}

func directoryBytes(_ root: URL) -> UInt64 {
    guard let files = try? regularFiles(under: root) else { return 0 }
    return files.reduce(0) { total, rel in
        let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(rel).path)
        return total + ((attributes?[.size] as? NSNumber)?.uint64Value ?? 0)
    }
}

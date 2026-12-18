//
//  StemModelContract.swift
//  HomeRec
//
//  The fixed I/O contract between a separation model and the engine around it,
//  `cac-stft-htdemucs-v1` (BL-189f3, review ruling #8), and the one place it is
//  parsed and checked.
//
//  Why the model describes itself: the engine is model-agnostic. Segment
//  length, overlap, STFT size and the stem names are read from metadata the
//  model carries (`homerec.*`, string values, as the conversion writes them),
//  never hardcoded. That is also what lets CI run the real pipeline on a
//  half-second synthetic stand-in.
//
//  Why check it before the first segment: a model whose metadata and tensors
//  disagree would otherwise produce stems of the wrong length or in the wrong
//  order, silently. Every mismatch is refused here, as
//  `SeparationError.modelContractMismatch` once it reaches the engine.
//
//  The contract, for a model with `S` sources, segment `L`, `F = nfft / 2`
//  bins and `T = ceil(L / hop)` frames (complex-as-channels, "CaC"):
//
//      inputs   mix       Float32 [1, 2, L]           whole-track-normalised audio
//               spec      Float32 [1, 4, F, T]        CaC: L.re, L.im, R.re, R.im
//      outputs  spec_out  Float32 [1, S, 4, F, T]     per source, same CaC order
//               wave_out  Float32 [1, S, 2, L]        per source, time branch
//
//  Both outputs come back de-normalised by the model's own per-segment
//  statistics. The whole-track normalisation stays outside the model.
//

import CoreML
import Foundation

// MARK: - Geometry

/// The model-specific numbers the DSP around the network needs.
///
/// The fields are named exactly like the DSP's own configuration value, so the
/// engine can build one from the other field by field; this type only carries
/// what the contract determines.
nonisolated struct StemModelGeometry: Equatable, Sendable {

    /// How a segment is framed into STFT frames and back.
    enum Framing: String, Equatable, Sendable {
        /// `HTDemucs._spec` / `_ispec`: the Nyquist bin dropped and
        /// `ceil(L / hop)` frames kept.
        case htdemucs
    }

    /// Sample rate the model runs at (Hz).
    var sampleRate: Double
    /// The fixed segment length `L` in frames.
    var segmentFrames: Int
    /// Fraction of a segment shared with the next one.
    var overlap: Double
    /// Exponent of the triangular transition weights. Not in the metadata:
    /// fixed at 1 by `cac-stft-htdemucs-v1`.
    var transitionPower: Double
    var nfft: Int
    var hop: Int
    var framing: Framing
    /// Number of separated sources the model emits.
    var sourceCount: Int
    /// Audio channels per source. Fixed at 2 (stereo) by the contract.
    var audioChannels: Int

    /// Frequency bins per frame, after the Nyquist bin is dropped.
    var frequencyBins: Int { nfft / 2 }
    /// STFT frames in one segment: `ceil(L / hop)`.
    var spectrogramFrames: Int { (segmentFrames + hop - 1) / hop }
    /// Complex-as-channels planes per source.
    var cacChannels: Int { audioChannels * 2 }
}

// MARK: - Contract

/// A model's declared contract, parsed from its metadata and checked against
/// its tensors.
nonisolated struct StemModelContract: Equatable, Sendable {

    /// The contract ids this app implements.
    static let supportedIDs: Set<String> = ["cac-stft-htdemucs-v1"]

    /// User-defined metadata keys. Unknown keys (coremltools adds its own)
    /// are ignored.
    enum MetadataKey: String, CaseIterable, Sendable {
        case io = "homerec.io"
        case sampleRate = "homerec.sampleRate"
        case segmentFrames = "homerec.segmentFrames"
        case nfft = "homerec.nfft"
        case hop = "homerec.hop"
        case overlap = "homerec.overlap"
        case sources = "homerec.sources"
        case framing = "homerec.framing"
    }

    /// Tensor names, in the order the model declares them.
    enum Tensor {
        static let mix = "mix"
        static let spec = "spec"
        static let specOut = "spec_out"
        static let waveOut = "wave_out"
    }

    /// Why a model doesn't meet the contract. Each case names what is wrong,
    /// for tests and for a developer reading a failed conversion; the engine
    /// reports all of them as `.modelContractMismatch`.
    enum Violation: Error, Equatable, Sendable {
        case missingMetadata(MetadataKey)
        /// Present but not a number (or not a positive one where one is needed).
        case malformedMetadata(MetadataKey)
        case unsupportedContract(String)
        case unsupportedFraming(String)
        /// The numbers are individually valid but can't work together, e.g. a
        /// hop that isn't a quarter of the FFT size, or an overlap that leaves
        /// no stride.
        case inconsistentMetadata(MetadataKey)
        /// A source name that can't be a stem file name, or a repeated one.
        case invalidSource(String)
        case missingTensor(String)
        case unexpectedTensor(String)
        /// Not a Float32 multi-array.
        case wrongDataType(String)
        /// A flexible (enumerated or ranged) shape; the contract is fixed-shape.
        case flexibleShape(String)
        case wrongShape(String, expected: [Int], actual: [Int])
        /// Above the sanity cap for this value (see `Limits`).
        case exceedsLimit(MetadataKey)
        /// The four segment buffers together would need more than
        /// `Limits.maxBufferBytes`, or their size doesn't fit in an `Int`.
        case buffersTooLarge
    }

    /// Sanity caps, far above any real separation model, so a malformed or
    /// hostile model is refused instead of making the engine overflow an
    /// index or try to allocate gigabytes. HTDemucs needs about 60 MB of
    /// segment buffers.
    enum Limits {
        static let maxSampleRate = 192_000.0
        /// One segment may be at most this long at the model's own rate.
        static let maxSegmentSeconds = 600.0
        static let maxFFTSize = 65_536
        static let maxSources = 8
        static let maxAudioChannels = 8
        static let maxBufferBytes = 512 << 20
    }

    /// The contract id (`homerec.io`).
    let id: String
    let geometry: StemModelGeometry
    /// The model's sources, in output order: index `k` of `spec_out` and
    /// `wave_out` is `sources[k]`. HTDemucs's order is drums, bass, other,
    /// vocals; map by name, never by position.
    let sources: [StemKind]

    /// Parses and checks the metadata alone.
    init(metadata: [String: String]) throws {
        func value(_ key: MetadataKey) throws -> String {
            guard let raw = metadata[key.rawValue] else { throw Violation.missingMetadata(key) }
            return raw.trimmingCharacters(in: .whitespaces)
        }
        func positiveInt(_ key: MetadataKey) throws -> Int {
            guard let n = Int(try value(key)), n > 0 else { throw Violation.malformedMetadata(key) }
            return n
        }

        let id = try value(.io)
        guard Self.supportedIDs.contains(id) else { throw Violation.unsupportedContract(id) }

        guard let sampleRate = Double(try value(.sampleRate)), sampleRate.isFinite, sampleRate > 0 else {
            throw Violation.malformedMetadata(.sampleRate)
        }
        guard sampleRate <= Limits.maxSampleRate else { throw Violation.exceedsLimit(.sampleRate) }
        let segmentFrames = try positiveInt(.segmentFrames)
        guard Double(segmentFrames) <= sampleRate * Limits.maxSegmentSeconds else {
            throw Violation.exceedsLimit(.segmentFrames)
        }
        let nfft = try positiveInt(.nfft)
        guard nfft <= Limits.maxFFTSize else { throw Violation.exceedsLimit(.nfft) }
        let hop = try positiveInt(.hop)
        guard hop <= Limits.maxFFTSize else { throw Violation.exceedsLimit(.hop) }
        guard let overlap = Double(try value(.overlap)), overlap.isFinite else {
            throw Violation.malformedMetadata(.overlap)
        }
        let framingName = try value(.framing)
        guard let framing = StemModelGeometry.Framing(rawValue: framingName) else {
            throw Violation.unsupportedFraming(framingName)
        }

        let names = try value(.sources).split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var sources: [StemKind] = []
        for name in names {
            guard let stem = StemKind(rawValue: name), !sources.contains(stem) else {
                throw Violation.invalidSource(name)
            }
            sources.append(stem)
        }
        guard sources.count <= Limits.maxSources else { throw Violation.exceedsLimit(.sources) }

        switch framing {
        case .htdemucs:
            // Demucs's framing only lines the spectral and time branches up
            // when the hop is a quarter of the FFT size.
            guard hop * 4 == nfft else { throw Violation.inconsistentMetadata(.hop) }
        }
        // `apply_model`'s stride, `int((1 - overlap) * L)`, must be positive.
        guard overlap >= 0, overlap < 1, Int((1 - overlap) * Double(segmentFrames)) > 0 else {
            throw Violation.inconsistentMetadata(.overlap)
        }

        self.id = id
        self.sources = sources
        geometry = StemModelGeometry(
            sampleRate: sampleRate,
            segmentFrames: segmentFrames,
            overlap: overlap,
            transitionPower: 1,
            nfft: nfft,
            hop: hop,
            framing: framing,
            sourceCount: sources.count,
            audioChannels: 2
        )
        guard geometry.audioChannels <= Limits.maxAudioChannels,
              let bytes = Self.bufferBytes(inputShapes.values, outputShapes.values),
              bytes <= Limits.maxBufferBytes
        else { throw Violation.buffersTooLarge }
    }

    /// Elements in a tensor of `shape`, or nil if the count overflows `Int`.
    static func elementCount(_ shape: [Int]) -> Int? {
        var count = 1
        for dimension in shape {
            guard dimension >= 0 else { return nil }
            let (product, overflow) = count.multipliedReportingOverflow(by: dimension)
            guard !overflow else { return nil }
            count = product
        }
        return count
    }

    /// Float32 bytes of every tensor in `shapes`, or nil on overflow.
    private static func bufferBytes(_ shapes: Dictionary<String, [Int]>.Values...) -> Int? {
        var total = 0
        for shape in shapes.joined() {
            guard let count = elementCount(shape) else { return nil }
            let (bytes, overflow) = count.multipliedReportingOverflow(by: MemoryLayout<Float>.stride)
            guard !overflow else { return nil }
            let (sum, overflowed) = total.addingReportingOverflow(bytes)
            guard !overflowed else { return nil }
            total = sum
        }
        return total
    }

    /// Parses the metadata of `description` and checks its tensors against it.
    init(validating description: MLModelDescription) throws {
        let metadata = description.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        try self.init(metadata: metadata)
        try validate(inputs: Self.tensors(description.inputDescriptionsByName),
                     outputs: Self.tensors(description.outputDescriptionsByName))
    }

    // MARK: Tensors

    /// What the contract needs to know about one declared tensor.
    struct TensorDescription: Equatable, Sendable {
        var isFloat32MultiArray: Bool
        var isFixedShape: Bool
        var shape: [Int]
    }

    /// The input shapes this contract requires, by name.
    var inputShapes: [String: [Int]] {
        let g = geometry
        return [
            Tensor.mix: [1, g.audioChannels, g.segmentFrames],
            Tensor.spec: [1, g.cacChannels, g.frequencyBins, g.spectrogramFrames],
        ]
    }

    /// The output shapes this contract requires, by name.
    var outputShapes: [String: [Int]] {
        let g = geometry
        return [
            Tensor.specOut: [1, g.sourceCount, g.cacChannels, g.frequencyBins, g.spectrogramFrames],
            Tensor.waveOut: [1, g.sourceCount, g.audioChannels, g.segmentFrames],
        ]
    }

    /// Throws unless the inputs and outputs are exactly the contract's: the
    /// same names, Float32 multi-arrays, fixed shapes equal to the ones the
    /// metadata implies.
    func validate(inputs: [String: TensorDescription], outputs: [String: TensorDescription]) throws {
        try Self.check(inputs, against: inputShapes)
        try Self.check(outputs, against: outputShapes)
    }

    private static func check(_ declared: [String: TensorDescription], against required: [String: [Int]]) throws {
        for name in required.keys.sorted() where declared[name] == nil {
            throw Violation.missingTensor(name)
        }
        for name in declared.keys.sorted() where required[name] == nil {
            throw Violation.unexpectedTensor(name)
        }
        for (name, expected) in required.sorted(by: { $0.key < $1.key }) {
            guard let tensor = declared[name] else { continue }
            guard tensor.isFloat32MultiArray else { throw Violation.wrongDataType(name) }
            guard tensor.isFixedShape else { throw Violation.flexibleShape(name) }
            guard tensor.shape == expected else {
                throw Violation.wrongShape(name, expected: expected, actual: tensor.shape)
            }
        }
    }

    private static func tensors(_ features: [String: MLFeatureDescription]) -> [String: TensorDescription] {
        features.mapValues { feature in
            guard feature.type == .multiArray, let constraint = feature.multiArrayConstraint else {
                return TensorDescription(isFloat32MultiArray: false, isFixedShape: false, shape: [])
            }
            let shape = constraint.shape.map(\.intValue)
            let flexible = constraint.shapeConstraint
            let isFixed: Bool
            switch flexible.type {
            case .unspecified:
                isFixed = true
            case .enumerated:
                isFixed = flexible.enumeratedShapes.map { $0.map(\.intValue) } == [shape]
            case .range:
                isFixed = flexible.sizeRangeForDimension.allSatisfy { $0.rangeValue.length == 0 }
            @unknown default:
                isFixed = false
            }
            return TensorDescription(isFloat32MultiArray: constraint.dataType == .float32,
                                     isFixedShape: isFixed, shape: shape)
        }
    }
}

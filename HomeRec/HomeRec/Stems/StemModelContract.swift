//
//  StemModelContract.swift
//  HomeRec
//
//  The fixed I/O contract between a separation model and the engine around it
//  (BL-189f3, review ruling #8), and the one place it is parsed and checked.
//  The app can run `cac-stft-htdemucs-v1` and `cac-stft-scformer-v1`.
//
//  Two things say what a model needs. Its `StemModelFamily`, found by contract
//  id, is what code has to know: which tensors there are, how a segment is
//  framed, how the level is set. Its metadata is the numbers. The families are
//  passed to whoever parses a contract, so a test can register one of its own;
//  the app's list is `StemModelFamily.shipped`.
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
//  bins and `T` frames, counted by the framing (`ceil(L / hop)` for HTDemucs),
//  complex-as-channels ("CaC"):
//
//      inputs   mix *     Float32 [1, 2, L]           whole-track-normalised audio
//               spec      Float32 [1, 4, F, T]        CaC: L.re, L.im, R.re, R.im
//      outputs  spec_out  Float32 [1, S, 4, F, T]     per source, same CaC order
//               wave_out *Float32 [1, S, 2, L]        per source, time branch
//
//      * only in a family with a waveform, like HTDemucs
//
//  Whatever a model does to a segment's level it undoes itself. The whole-track
//  normalisation stays outside the model.
//

import CoreML
import Foundation

// MARK: - Family

/// What the engine must know about a kind of model that numbers can't tell it.
/// Equal families have the same contract id and the same framing.
nonisolated struct StemModelFamily: Equatable, Sendable {
    /// The contract id its models declare (`homerec.io`).
    let id: String
    let framing: SegmentFraming
    /// Whether the model also takes the audio (`mix`) and returns audio
    /// (`wave_out`) to add to the inverse of its spectrogram.
    let hasWaveform: Bool
    /// Whether the whole track is brought to a loudness the model declares
    /// (`homerec.targetRMSDBFS`), instead of being normalised by its mean and
    /// standard deviation as Demucs does.
    let hasLoudnessTarget: Bool

    static let htdemucs = StemModelFamily(id: "cac-stft-htdemucs-v1", framing: .htdemucs,
                                          hasWaveform: true, hasLoudnessTarget: false)

    /// Spectrogram in, spectrogram out. The network has no normalisation of its
    /// own and separates quiet audio badly, so its models name a loudness.
    static let scformer = StemModelFamily(id: "cac-stft-scformer-v1", framing: .scformer,
                                          hasWaveform: false, hasLoudnessTarget: true)

    /// The families this app can run. Being here doesn't offer a model to
    /// anyone: that takes an entry in the catalog.
    static let shipped = [htdemucs, scformer]
}

// MARK: - Geometry

/// The model-specific numbers the DSP around the network needs.
///
/// The fields are named exactly like the DSP's own configuration value, so the
/// engine can build one from the other field by field; this type only carries
/// what the contract determines.
nonisolated struct StemModelGeometry: Equatable, Sendable {

    /// Sample rate the model runs at (Hz).
    var sampleRate: Double
    /// The fixed segment length `L` in frames.
    var segmentFrames: Int
    /// Fraction of a segment shared with the next one.
    var overlap: Double
    /// Exponent of the triangular transition weights. Not in the metadata:
    /// fixed at 1 by the contract.
    var transitionPower: Double
    var nfft: Int
    var hop: Int
    var framing: SegmentFraming
    /// Number of separated sources the model emits.
    var sourceCount: Int
    /// Audio channels per source. Fixed at 2 (stereo) by the contract.
    var audioChannels: Int

    /// Frequency bins per frame, after the Nyquist bin is dropped.
    var frequencyBins: Int { nfft / 2 }
    /// STFT frames in one segment.
    var spectrogramFrames: Int { framing.frameCount(segmentFrames, nfft, hop) }
    /// Complex-as-channels planes per source.
    var cacChannels: Int { audioChannels * 2 }
}

// MARK: - Contract

/// A model's declared contract, parsed from its metadata and checked against
/// its tensors.
nonisolated struct StemModelContract: Equatable, Sendable {

    /// The contract ids this app implements.
    static let supportedIDs = Set(StemModelFamily.shipped.map(\.id))

    /// User-defined metadata keys. Unknown keys (coremltools adds its own)
    /// are ignored, and not kept in the receipt: a key the contract reads must
    /// be listed here, or an installed model loses it.
    enum MetadataKey: String, CaseIterable, Sendable {
        case io = "homerec.io"
        case sampleRate = "homerec.sampleRate"
        case segmentFrames = "homerec.segmentFrames"
        case nfft = "homerec.nfft"
        case hop = "homerec.hop"
        case overlap = "homerec.overlap"
        case sources = "homerec.sources"
        case framing = "homerec.framing"
        /// Whole-track RMS over both channels, in dBFS, that the model is fed
        /// at. Read, and then required, only where the family has a target.
        case targetRMSDBFS = "homerec.targetRMSDBFS"
        /// Where the conversion cut the model into stages. Optional: a model in
        /// one piece has none.
        case stages = "homerec.stages"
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
        /// The segment buffers together would need more than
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

    let family: StemModelFamily
    let geometry: StemModelGeometry
    /// The model's sources, in output order: index `k` of `spec_out` and
    /// `wave_out` is `sources[k]`. HTDemucs's order is drums, bass, other,
    /// vocals; map by name, never by position.
    let sources: [StemKind]
    /// The whole-track RMS the model wants, in dBFS; nil in a family that is
    /// normalised by mean and deviation.
    let targetRMSDBFS: Double?
    /// The model is several stages in one Core ML pipeline, cut so that no
    /// stage needs all the memory at once. Core ML then refuses output buffers
    /// of ours, so the results are copied.
    let isStaged: Bool

    /// The contract id (`homerec.io`).
    var id: String { family.id }

    /// Parses and checks the metadata alone.
    ///
    /// - Parameter families: the kinds of model to accept.
    init(metadata: [String: String], families: [StemModelFamily] = StemModelFamily.shipped) throws {
        func value(_ key: MetadataKey) throws -> String {
            guard let raw = metadata[key.rawValue] else { throw Violation.missingMetadata(key) }
            return raw.trimmingCharacters(in: .whitespaces)
        }
        func positiveInt(_ key: MetadataKey) throws -> Int {
            guard let n = Int(try value(key)), n > 0 else { throw Violation.malformedMetadata(key) }
            return n
        }

        let id = try value(.io)
        guard let family = families.first(where: { $0.id == id }) else { throw Violation.unsupportedContract(id) }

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
        guard framingName == family.framing.name else { throw Violation.unsupportedFraming(framingName) }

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

        // Demucs's framing only lines the spectral and time branches up when
        // the hop is a quarter of the FFT size, and no network the engine is
        // meant for uses another.
        guard hop * 4 == nfft else { throw Violation.inconsistentMetadata(.hop) }
        // `apply_model`'s stride, `int((1 - overlap) * L)`, must be positive.
        guard overlap >= 0, overlap < 1, Int((1 - overlap) * Double(segmentFrames)) > 0 else {
            throw Violation.inconsistentMetadata(.overlap)
        }

        if family.hasLoudnessTarget {
            // Above full scale or below −100 dBFS is a typing error, not a level.
            guard let target = Double(try value(.targetRMSDBFS)), (-100...0).contains(target) else {
                throw Violation.malformedMetadata(.targetRMSDBFS)
            }
            targetRMSDBFS = target
        } else {
            targetRMSDBFS = nil
        }
        if let stages = metadata[MetadataKey.stages.rawValue] {
            guard stages.contains(where: { !$0.isWhitespace }) else { throw Violation.malformedMetadata(.stages) }
            isStaged = true
        } else {
            isStaged = false
        }

        self.family = family
        self.sources = sources
        geometry = StemModelGeometry(
            sampleRate: sampleRate,
            segmentFrames: segmentFrames,
            overlap: overlap,
            transitionPower: 1,
            nfft: nfft,
            hop: hop,
            framing: family.framing,
            sourceCount: sources.count,
            audioChannels: 2
        )
        // Staged predictions return their own arrays alongside the runner's
        // output buffers. Both sets live until the results have been copied.
        let outputs = Array(outputShapes.values)
        var buffers = Array(inputShapes.values) + outputs
        if !family.hasWaveform { buffers.append(audioShape) }
        if isStaged { buffers += outputs }
        guard geometry.audioChannels <= Limits.maxAudioChannels,
              let bytes = Self.bufferBytes(buffers),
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
    private static func bufferBytes(_ shapes: [[Int]]) -> Int? {
        var total = 0
        for shape in shapes {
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
    init(validating description: MLModelDescription, families: [StemModelFamily] = StemModelFamily.shipped) throws {
        let metadata = description.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        try self.init(metadata: metadata, families: families)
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

    /// One segment of audio: the `mix` input where there is one, and always
    /// what the spectrogram is made from.
    var audioShape: [Int] { [1, geometry.audioChannels, geometry.segmentFrames] }

    /// The input shapes this contract requires, by name.
    var inputShapes: [String: [Int]] {
        let g = geometry
        var shapes = [Tensor.spec: [1, g.cacChannels, g.frequencyBins, g.spectrogramFrames]]
        if family.hasWaveform { shapes[Tensor.mix] = audioShape }
        return shapes
    }

    /// The output shapes this contract requires, by name.
    var outputShapes: [String: [Int]] {
        let g = geometry
        var shapes = [Tensor.specOut: [1, g.sourceCount, g.cacChannels, g.frequencyBins, g.spectrogramFrames]]
        if family.hasWaveform { shapes[Tensor.waveOut] = [1, g.sourceCount, g.audioChannels, g.segmentFrames] }
        return shapes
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

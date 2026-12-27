//
//  ModelGeometry.swift
//  StemsSpike
//
//  Which network a package holds and the shape of its tensors, read from the
//  package's own `homerec.*` metadata. The tool was written for HTDemucs; this
//  is what lets SC-Former run through the same pipeline, so the two are
//  measured by the same code.
//

import CoreML
import Foundation

nonisolated struct ModelGeometry: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        /// Inputs `mix` + `spec`, outputs `spec_out` + `wave_out`, whole-track normalisation.
        case htdemucs = "cac-stft-htdemucs-v1"
        /// Input `spec`, output `spec_out`, no normalisation of its own.
        case scformer = "cac-stft-scformer-v1"
    }

    var kind: Kind
    var segmentFrames: Int
    var overlap: Double
    /// STFT frames per segment, the model's `T`.
    var frames: Int
    /// The package is a Core ML pipeline. Core ML refuses `outputBackings` for those.
    var staged = false
    /// Whole-track RMS (dBFS) the network is fed at; the stems are scaled back afterwards. SC-Former has
    /// no normalisation of its own and stops separating quiet recordings, so its packages ask for one.
    var targetRMSDBFS: Double?

    static let bins = 2048
    static let hop = 1024
    static let nfft = 4096

    init(kind: Kind, segmentFrames: Int, overlap: Double) {
        self.kind = kind
        self.segmentFrames = segmentFrames
        self.overlap = overlap
        let hops = (segmentFrames + Self.hop - 1) / Self.hop
        switch kind {
        case .htdemucs:
            frames = hops
        case .scformer:
            // Zero padding of nfft − hop on the left, and an even count for the network's own real FFT.
            let padded = hops + Self.nfft / Self.hop - 1
            frames = padded + padded % 2
        }
    }

    init(_ model: MLModel) throws {
        let metadata = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        guard let kind = metadata["homerec.io"].flatMap(Kind.init(rawValue:)),
              let segment = metadata["homerec.segmentFrames"].flatMap(Int.init),
              let overlap = metadata["homerec.overlap"].flatMap(Double.init)
        else { throw SpikeError.badModel("the package has no homerec.* metadata this tool knows") }
        self.init(kind: kind, segmentFrames: segment, overlap: overlap)
        staged = metadata["homerec.stages"] != nil
        targetRMSDBFS = metadata["homerec.targetRMSDBFS"].flatMap(Double.init)
    }

    var stride: Int { Int((1 - overlap) * Double(segmentFrames)) }
    var normalisesTrack: Bool { kind == .htdemucs }

    func makeSpectrogram() throws -> any SegmentSpectrogram {
        switch kind {
        case .htdemucs:
            var config = SpectrogramConfig.htdemucs
            config.segmentFrames = segmentFrames
            return try HTDemucsSpectrogram(config: config)
        case .scformer:
            return try SCFormerSpectrogram(segmentFrames: segmentFrames, frames: frames)
        }
    }
}

/// The transform pair around a network, over contiguous CaC tensors.
nonisolated protocol SegmentSpectrogram: AnyObject {
    func forward(_ chunk: UnsafeBufferPointer<Float>, length: Int, into cac: UnsafeMutableBufferPointer<Float>)
    func inverse(_ cac: UnsafeBufferPointer<Float>, stem: Int, length: Int, into output: UnsafeMutableBufferPointer<Float>)
}

nonisolated extension HTDemucsSpectrogram: SegmentSpectrogram {}

enum MLModelCompiler {
    static func compile(_ package: URL) async throws -> URL { try await MLModel.compileModel(at: package) }
}

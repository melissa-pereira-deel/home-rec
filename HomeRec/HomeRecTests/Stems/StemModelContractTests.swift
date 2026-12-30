//
//  StemModelContractTests.swift
//  HomeRecTests
//
//  The contract parser and validator on their own, with no model: the real
//  converted model's metadata must parse to the numbers chapter 01 fixes, and
//  every way metadata or tensors can disagree must be refused with its own
//  reason. The same checks against real compiled stand-ins are in
//  `CoreMLSegmentRunnerTests`.
//

import Foundation
import Testing
@testable import HomeRec

struct StemModelContractTests {

    /// Exactly what the BL-189a1 conversion writes into the real HTDemucs
    /// package, plus a key coremltools adds.
    private static let realMetadata: [String: String] = [
        "homerec.io": "cac-stft-htdemucs-v1",
        "homerec.sampleRate": "44100",
        "homerec.segmentFrames": "343980",
        "homerec.nfft": "4096",
        "homerec.hop": "1024",
        "homerec.overlap": "0.25",
        "homerec.sources": "drums,bass,other,vocals",
        "homerec.framing": "htdemucs",
        "com.github.apple.coremltools.version": "9.0",
    ]

    private func metadata(_ key: StemModelContract.MetadataKey, _ value: String?) -> [String: String] {
        var metadata = Self.realMetadata
        metadata[key.rawValue] = value
        return metadata
    }

    private func tensor(_ shape: [Int], float32: Bool = true, fixed: Bool = true) -> StemModelContract.TensorDescription {
        .init(isFloat32MultiArray: float32, isFixedShape: fixed, shape: shape)
    }

    // MARK: Parsing

    @Test func realModelMetadataGivesChapterOnesGeometryAndShapes() throws {
        let contract = try StemModelContract(metadata: Self.realMetadata)

        #expect(contract.id == "cac-stft-htdemucs-v1")
        #expect(contract.geometry == StemModelGeometry(
            sampleRate: 44_100, segmentFrames: 343_980, overlap: 0.25, transitionPower: 1,
            nfft: 4096, hop: 1024, framing: .htdemucs, sourceCount: 4, audioChannels: 2))
        // The model's order, not the app's presentation order.
        #expect(contract.sources == [.drums, .bass, .other, .vocals])
        #expect(contract.geometry.spectrogramFrames == 336)
        #expect(contract.inputShapes == ["mix": [1, 2, 343_980], "spec": [1, 4, 2048, 336]])
        #expect(contract.outputShapes == ["spec_out": [1, 4, 4, 2048, 336], "wave_out": [1, 4, 2, 343_980]])
    }

    /// But for the two that only some models have: see `StemModelFamilyContractTests`.
    @Test(arguments: StemModelContract.MetadataKey.allCases.filter { ![.targetRMSDBFS, .stages].contains($0) })
    func everyKeyIsRequired(key: StemModelContract.MetadataKey) {
        #expect(throws: StemModelContract.Violation.missingMetadata(key)) {
            try StemModelContract(metadata: metadata(key, nil))
        }
    }

    @Test(arguments: [
        (StemModelContract.MetadataKey.sampleRate, "abc"), (.sampleRate, "0"), (.sampleRate, "-44100"),
        (.sampleRate, "inf"), (.segmentFrames, "0"), (.segmentFrames, "343980.5"), (.segmentFrames, ""),
        (.nfft, "-4096"), (.hop, "x"), (.overlap, "a quarter"), (.overlap, "nan"),
    ])
    func malformedNumbersAreRefused(key: StemModelContract.MetadataKey, value: String) {
        #expect(throws: StemModelContract.Violation.malformedMetadata(key)) {
            try StemModelContract(metadata: metadata(key, value))
        }
    }

    @Test func anotherContractIDIsRefused() {
        // The pre-review draft id, with its different tensor names.
        #expect(throws: StemModelContract.Violation.unsupportedContract("cac-stft-v1")) {
            try StemModelContract(metadata: metadata(.io, "cac-stft-v1"))
        }
    }

    @Test func anotherFramingIsRefused() {
        #expect(throws: StemModelContract.Violation.unsupportedFraming("scnet")) {
            try StemModelContract(metadata: metadata(.framing, "scnet"))
        }
    }

    @Test func numbersThatCantWorkTogetherAreRefused() {
        #expect(throws: StemModelContract.Violation.inconsistentMetadata(.hop)) {
            try StemModelContract(metadata: metadata(.hop, "1000"))
        }
        for overlap in ["1", "-0.25", "0.99999999"] {
            #expect(throws: StemModelContract.Violation.inconsistentMetadata(.overlap)) {
                var m = metadata(.overlap, overlap)
                m["homerec.segmentFrames"] = "8"
                return try StemModelContract(metadata: m)
            }
        }
    }

    @Test(arguments: [
        ("drums,bass,drums", "drums"), ("Drums,bass", "Drums"), ("", ""), ("drums,,bass", ""),
        ("drums,bass/other", "bass/other"),
    ])
    func sourcesMustBeDistinctStemNames(sources: String, offending: String) {
        #expect(throws: StemModelContract.Violation.invalidSource(offending)) {
            try StemModelContract(metadata: metadata(.sources, sources))
        }
    }

    @Test func sourcesSetTheSourceCountAndTheOutputShapes() throws {
        let contract = try StemModelContract(metadata: metadata(.sources, "vocals, accompaniment"))
        #expect(contract.sources.map(\.rawValue) == ["vocals", "accompaniment"])
        #expect(contract.outputShapes["wave_out"] == [1, 2, 2, 343_980])
    }

    // MARK: Caps

    @Test(arguments: [
        (StemModelContract.MetadataKey.sampleRate, "192001"),
        // 600 s at 44.1 kHz is 26 460 000 frames.
        (.segmentFrames, "26460001"), (.segmentFrames, "9223372036854775807"),
        (.nfft, "131072"), (.hop, "65537"), (.hop, "9223372036854775807"),
    ])
    func valuesJustOverTheirCapAreRefused(key: StemModelContract.MetadataKey, value: String) {
        #expect(throws: StemModelContract.Violation.exceedsLimit(key)) {
            try StemModelContract(metadata: metadata(key, value))
        }
    }

    @Test func moreThanEightSourcesAreRefused() throws {
        let eight = (1...8).map { "s\($0)" }
        #expect(try StemModelContract(metadata: metadata(.sources, eight.joined(separator: ","))).sources.count == 8)
        #expect(throws: StemModelContract.Violation.exceedsLimit(.sources)) {
            try StemModelContract(metadata: metadata(.sources, (eight + ["s9"]).joined(separator: ",")))
        }
    }

    @Test func valuesAtTheirCapAreAccepted() throws {
        var m = metadata(.sampleRate, "192000")
        m["homerec.nfft"] = "65536"
        m["homerec.hop"] = "16384"
        let contract = try StemModelContract(metadata: m)
        #expect(contract.geometry.frequencyBins == 32_768)
    }

    @Test func buffersOverHalfAGigabyteAreRefused() throws {
        // Within the 10-minute cap (453 s), but 4 stereo sources of it are
        // 640 MB of `wave_out` alone.
        #expect(throws: StemModelContract.Violation.buffersTooLarge) {
            try StemModelContract(metadata: metadata(.segmentFrames, "20000000"))
        }
        // The real model needs about 60 MB.
        #expect(throws: Never.self) { try StemModelContract(metadata: Self.realMetadata) }
    }

    // MARK: Tensors

    private var realTensors: (inputs: [String: StemModelContract.TensorDescription],
                              outputs: [String: StemModelContract.TensorDescription]) {
        (["mix": tensor([1, 2, 343_980]), "spec": tensor([1, 4, 2048, 336])],
         ["spec_out": tensor([1, 4, 4, 2048, 336]), "wave_out": tensor([1, 4, 2, 343_980])])
    }

    @Test func theRealModelsTensorsPass() throws {
        let contract = try StemModelContract(metadata: Self.realMetadata)
        try contract.validate(inputs: realTensors.inputs, outputs: realTensors.outputs)
    }

    @Test func aSegmentOneSampleLongerThanTheMetadataSaysIsRefused() throws {
        let contract = try StemModelContract(metadata: Self.realMetadata)
        var inputs = realTensors.inputs
        inputs["mix"] = tensor([1, 2, 343_981])
        #expect(throws: StemModelContract.Violation.wrongShape("mix", expected: [1, 2, 343_980], actual: [1, 2, 343_981])) {
            try contract.validate(inputs: inputs, outputs: realTensors.outputs)
        }
    }

    @Test func theDraftsFourDimensionalSpecOutIsRefused() throws {
        let contract = try StemModelContract(metadata: Self.realMetadata)
        var outputs = realTensors.outputs
        outputs["spec_out"] = tensor([1, 16, 2048, 336])
        #expect(throws: StemModelContract.Violation.wrongShape(
            "spec_out", expected: [1, 4, 4, 2048, 336], actual: [1, 16, 2048, 336])) {
            try contract.validate(inputs: realTensors.inputs, outputs: outputs)
        }
    }

    @Test func namesTypesAndFlexibleShapesAreChecked() throws {
        let contract = try StemModelContract(metadata: Self.realMetadata)
        let (inputs, outputs) = realTensors

        var renamed = outputs
        renamed["time"] = renamed.removeValue(forKey: "wave_out")
        #expect(throws: StemModelContract.Violation.missingTensor("wave_out")) {
            try contract.validate(inputs: inputs, outputs: renamed)
        }
        var extra = inputs
        extra["length"] = tensor([1])
        #expect(throws: StemModelContract.Violation.unexpectedTensor("length")) {
            try contract.validate(inputs: extra, outputs: outputs)
        }
        var half = outputs
        half["spec_out"] = tensor([1, 4, 4, 2048, 336], float32: false)
        #expect(throws: StemModelContract.Violation.wrongDataType("spec_out")) {
            try contract.validate(inputs: inputs, outputs: half)
        }
        var flexible = inputs
        flexible["spec"] = tensor([1, 4, 2048, 336], fixed: false)
        #expect(throws: StemModelContract.Violation.flexibleShape("spec")) {
            try contract.validate(inputs: flexible, outputs: outputs)
        }
    }
}

//
//  SCFormerModelTests.swift
//  HomeRecTests
//
//  BL-189n2: a model with the contract `cac-stft-scformer-v1`, met with the
//  app's own list of families: its numbers, and the whole way from the download
//  to a split recording. The model is `standin-scformer`, which only multiplies
//  (`tools/stems/python/make_fixtures.py`); the constants here must change with
//  the script's `SCFORMER_…`. The transform has its own tests.
//

import Foundation
import Testing
@testable import HomeRec

nonisolated enum SCFormerStandIn {
    static let id = "cac-stft-scformer-v1"
    /// What the model multiplies its input by, per source; the sum is 1.
    static let gains: [StemKind: Double] = [.drums: 0.0625, .bass: 0.125, .other: 0.3125, .vocals: 0.5]

    static let metadata = [
        "homerec.io": id, "homerec.sampleRate": "44100", "homerec.segmentFrames": "22050",
        "homerec.nfft": "4096", "homerec.hop": "1024", "homerec.overlap": "0.25",
        "homerec.sources": "drums,bass,other,vocals", "homerec.framing": "scformer",
        "homerec.targetRMSDBFS": "-16", "homerec.stages": "1,2",
    ]
}

struct SCFormerContractTests {

    private func contract(_ changes: [String: String?] = [:]) throws -> StemModelContract {
        var metadata = SCFormerStandIn.metadata
        for (key, value) in changes { metadata["homerec." + key] = value }
        return try StemModelContract(metadata: metadata)
    }

    /// The numbers `scformer_real.py` writes into the converted model.
    @Test func eightSecondSegmentsHaveTheConvertedModelsTensors() throws {
        let contract = try contract(["segmentFrames": "352800", "stages": "2,4"])
        #expect(contract.id == SCFormerStandIn.id)
        #expect(contract.inputShapes == ["spec": [1, 4, 2048, 348]])
        #expect(contract.outputShapes == ["spec_out": [1, 4, 4, 2048, 348]])
        #expect(contract.targetRMSDBFS == -16)
        #expect(contract.isStaged)
    }

    @Test func itsFramingAndItsLoudnessAreRequired() {
        #expect(throws: StemModelContract.Violation.unsupportedFraming("htdemucs")) {
            try contract(["framing": "htdemucs"])
        }
        #expect(throws: StemModelContract.Violation.missingMetadata(.targetRMSDBFS)) {
            try contract(["targetRMSDBFS": nil])
        }
    }
}

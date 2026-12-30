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

@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct SCFormerModelRunTests {

    /// Downloaded, compiled, checked, warmed, found again at the next launch, and
    /// used to split a recording.
    @MainActor
    @Test func itInstallsWarmsUpAndSplitsARecording() async throws {
        // The app's list and nothing else; reversed, so the catalog's entry has this contract.
        let rig = try ModelInstallRig("scformer", families: StemModelFamily.shipped.reversed())
        defer { rig.cleanup() }
        try #require(rig.entry.contract == SCFormerStandIn.id)
        await rig.install()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.spy.loadCount == 1, "the warm-up")
        let receipt = try #require(rig.receipt())
        #expect(receipt.contract == SCFormerStandIn.id)
        #expect(receipt.contractMetadata == SCFormerStandIn.metadata)

        await rig.relaunch()
        let ready = try #require(rig.manager.readyModel)
        #expect(ready.installed.receipt == receipt)
        let engine = try CoreMLSeparationEngine(model: ready.modelID, contract: ready.contract,
                                                loadModel: rig.manager.loader(for: ready))
        let directory = try StemFixtures.makeTemporaryDirectory("scformer-split")
        defer { try? FileManager.default.removeItem(at: directory) }
        let frames = 88_200
        let mix = try await EngineFixtures.writeMix(.wav, sampleRate: 44_100, frames: frames, in: directory,
                                                    signal: EngineFixtures.musicLike(sampleRate: 44_100, frames: frames))
        let request = try EngineFixtures.request(for: mix, outputGain: 0.5)

        let result = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request)

        let audio = EngineFixtures.double(try EngineFixtures.readMix(mix))
        for (stem, gain) in SCFormerStandIn.gains {
            let expected = audio.map { channel in channel.map { $0 * gain * 0.5 } }
            let snr = EngineFixtures.snrDB(reference: expected, test: try #require(result.stems[stem]))
            #expect(snr >= 60, "\(stem.rawValue) \(snr) dB")
        }
        let report = try #require(await engine.lastRunReport)
        #expect(report.segmentCount == 6, "88 200 frames in strides of 16 537")
        #expect(report.predictions == 6)
        #expect(report.outputCopies == 6, "one per prediction: Core ML takes no output buffers for stages")
    }
}

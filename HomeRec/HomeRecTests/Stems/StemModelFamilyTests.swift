//
//  StemModelFamilyTests.swift
//  HomeRecTests
//
//  The engine and the installer with a model that isn't HTDemucs: `standin-staged`,
//  whose family only these tests register (see `StagedStandIn`). It must install,
//  warm up and split a recording with no change to the app's code, and the app's
//  own list must still refuse it.
//

import CoreML
import Foundation
import os
import Testing
@testable import HomeRec

struct StemModelFamilyContractTests {

    private func contract(_ key: String? = nil, _ value: String? = nil) throws -> StemModelContract {
        var metadata = StagedStandIn.metadata
        if let key { metadata[key] = value }
        return try StemModelContract(metadata: metadata, families: [.htdemucs, StagedStandIn.family])
    }

    @Test func theAppRunsTheseFamiliesAndNoOther() {
        #expect(StemModelFamily.shipped.map(\.id) == ["cac-stft-htdemucs-v1", "cac-stft-scformer-v1"])
        #expect(StemModelContract.supportedIDs == Set(StemModelFamily.shipped.map(\.id)))
        #expect(throws: StemModelContract.Violation.unsupportedContract(StagedStandIn.id)) {
            try StemModelContract(metadata: StagedStandIn.metadata)
        }
    }

    @Test func aFamilyDecidesItsTensorsAndFrames() throws {
        let contract = try contract()
        #expect(contract.id == StagedStandIn.id)
        #expect(contract.geometry.spectrogramFrames == 22, "blocks of 512, not hops of 256")
        #expect(contract.inputShapes == ["spec": [1, 4, 512, 22]])
        #expect(contract.outputShapes == ["spec_out": [1, 4, 4, 512, 22]])
        #expect(contract.targetRMSDBFS == -20)
        #expect(contract.isStaged)
    }

    @Test func stagedOutputsAndTheirCopiesMustFitTogether() throws {
        // 32 MiB of audio, 64 MiB of input and 256 MiB per output set.
        // Check the metadata alone, without allocating these buffers.
        var metadata = StagedStandIn.metadata
        metadata["homerec.segmentFrames"] = "4194304"
        #expect(throws: StemModelContract.Violation.buffersTooLarge) {
            try StemModelContract(metadata: metadata, families: [StagedStandIn.family])
        }
        metadata["homerec.stages"] = nil
        let single = try StemModelContract(metadata: metadata, families: [StagedStandIn.family])
        #expect(!single.isStaged)
    }

    @Test func aFamilyOnlyTakesItsOwnFraming() {
        #expect(throws: StemModelContract.Violation.unsupportedFraming("htdemucs")) {
            try contract("homerec.framing", "htdemucs")
        }
    }

    @Test func aLoudnessTargetIsRequiredWhereTheFamilyHasOne() {
        #expect(throws: StemModelContract.Violation.missingMetadata(.targetRMSDBFS)) {
            try contract("homerec.targetRMSDBFS", nil)
        }
        for value in ["loud", "nan", "-inf", "0.5", "-101"] {
            #expect(throws: StemModelContract.Violation.malformedMetadata(.targetRMSDBFS), "\(value)") {
                try contract("homerec.targetRMSDBFS", value)
            }
        }
    }

    @Test func aModelInOnePieceIsNotStaged() throws {
        #expect(try !contract("homerec.stages", nil).isStaged)
    }

    /// Left out means one piece; there but empty is a mistake in the export, and
    /// taking it for either would hide that.
    @Test(arguments: ["", " ", "\n"])
    func stagesThatNameNothingAreRefused(value: String) {
        #expect(throws: StemModelContract.Violation.malformedMetadata(.stages)) {
            try contract("homerec.stages", value)
        }
    }
}

/// The copy that a staged model's every output goes through, against one that
/// looks up each element by its own index.
struct SegmentOutputCopyTests {

    private static let shape = [1, 2, 3, 5, 7]

    /// An array laid out by `strides`, padding included in what `value` fills.
    private static func array(_ shape: [Int] = shape, strides: [Int], value: (Int) -> Float) throws -> MLMultiArray {
        let reach = zip(shape, strides).reduce(1) { $0 + ($1.0 - 1) * $1.1 }
        let memory = UnsafeMutablePointer<Float>.allocate(capacity: reach)
        for i in 0..<reach { memory[i] = value(i) }
        return try MLMultiArray(dataPointer: memory, shape: shape.map { NSNumber(value: $0) }, dataType: .float32,
                                strides: strides.map { NSNumber(value: $0) }, deallocator: { $0.deallocate() })
    }

    @Test(arguments: [
        [210, 105, 35, 7, 1],        // no padding
        [2048, 1024, 256, 16, 1],    // padded rows and planes
        [2048, 1024, 256, 32, 3],    // elements apart too
        [8, 4, 1024, 128, 16],       // rows of one plane between another's
    ])
    func copyingByRowsEqualsCopyingByItem(strides: [Int]) throws {
        // A value of its own in every element, and a NaN, which keeps its bits.
        let source = try Self.array(strides: strides) {
            $0 == strides[4] * 3 ? Float(bitPattern: 0x7FC0_1234) : Float($0) + 0.5
        }
        // Nothing the source has, so an element that wasn't copied shows.
        let copy = try Self.array(strides: CaCLayout.contiguousStrides(Self.shape)) { _ in -1 }

        try CoreMLSegmentRunner.copy(source, into: copy)

        let expected = StemFixtures.logicalFloats(source).map(\.bitPattern)
        #expect(StemFixtures.logicalFloats(copy).map(\.bitPattern) == expected)
        #expect(Set(expected).count == 210, "every element differs, so a wrong one shows")
    }

    /// The same number of elements in other rows, and a row more or less.
    @Test(arguments: [[1, 2, 3, 7, 5], [1, 2, 3, 6, 7], [1, 2, 3, 4, 7], [2, 3, 5, 7]])
    func anArrayOfAnotherShapeIsRefusedUntouched(shape: [Int]) throws {
        let source = try Self.array(shape, strides: CaCLayout.contiguousStrides(shape)) { Float($0) }
        let copy = try Self.array(strides: CaCLayout.contiguousStrides(Self.shape)) { _ in -1 }

        #expect(throws: SeparationError.modelContractMismatch) {
            try CoreMLSegmentRunner.copy(source, into: copy)
        }
        #expect(StemFixtures.logicalFloats(copy).allSatisfy { $0 == -1 })
    }
}

@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct StagedModelRunTests {

    private static func contract() throws -> StemModelContract {
        try StemModelContract(metadata: StagedStandIn.metadata, families: [StagedStandIn.family])
    }

    @Test func aStagedModelsOutputsAreCopiedIn() async throws {
        let runner = try await CoreMLSegmentRunner(compiledModelAt: StemFixtures.compiledStandIn("staged"),
                                                   computeUnits: .cpuOnly, families: [StagedStandIn.family])
        let count = 4 * 512 * 22
        let spec = StemFixtures.noise(count: count, seed: 7, scale: 3)
        try runner.withInputs { mix, buffer in
            #expect(mix.count == 2 * StagedStandIn.segmentFrames, "still there, for the transform")
            _ = buffer.update(fromContentsOf: spec)
        }
        try await runner.predict(segment: 0)
        try runner.withOutputs { specOut, waveOut in
            #expect(waveOut.isEmpty)
            #expect(specOut.count == 4 * count)
            for (k, source) in runner.contract.sources.enumerated() {
                let gain = Float(try #require(StagedStandIn.gains[source]))
                #expect(zip(specOut[(k * count)..<((k + 1) * count)], spec).allSatisfy { $0 == gain * $1 })
            }
        }
        #expect(runner.outputCopyCount == 1)
        #expect(runner.predictionCount == 1)
    }

    /// What the model was given while a recording was split.
    private struct Seen {
        var names: Set<String> = []
        var backings = 0
        /// Of the loudest segment: this framing keeps the audio's energy.
        var squares = 0.0
        var calls = 0

        var levelDBFS: Double { 10 * log10(squares / Double(2 * StagedStandIn.segmentFrames)) }
    }

    private func whatTheModelSees(frames: Int, signal: @escaping (Int, Int) -> Float) async throws -> Seen {
        let directory = try StemFixtures.makeTemporaryDirectory("staged-level")
        defer { try? FileManager.default.removeItem(at: directory) }
        let seen = OSAllocatedUnfairLock(initialState: Seen())
        let url = try await EngineFixtures.writeMix(.wav, sampleRate: 44_100, frames: frames, in: directory, signal: signal)
        let engine = try await EngineFixtures.engine("staged", contract: Self.contract()) { input, options in
            let spec = try #require(input.featureValue(for: "spec")?.multiArrayValue)
            let squares = StemFixtures.logicalFloats(spec).reduce(0) { $0 + Double($1) * Double($1) }
            let (names, backings) = (input.featureNames, options.outputBackings.count)
            seen.withLock {
                $0.names = names
                $0.backings = backings
                $0.squares = max($0.squares, squares)
                $0.calls += 1
            }
            let shape = [1, 4, 4, 512, 22].map { NSNumber(value: $0) }
            let output = try MLMultiArray(shape: shape, dataType: .float32)
            output.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in buffer.update(repeating: 0) }
            return try MLDictionaryFeatureProvider(dictionary: ["spec_out": output])
        }
        let request = try EngineFixtures.request(for: url)
        _ = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request)
        return seen.withLock { $0 }
    }

    /// Seen from the model: only `spec`, at the loudness it asks for, and no
    /// output buffers, which Core ML refuses for a pipeline.
    @Test func theModelIsFedTheSpectrogramAloneAtItsLoudness() async throws {
        // Exactly one segment long, so the segment is the whole recording.
        let result = try await whatTheModelSees(frames: StagedStandIn.segmentFrames,
                                                signal: EngineFixtures.offsetAndSwelling(sampleRate: 44_100))
        #expect(result.names == ["spec"])
        #expect(result.backings == 0)
        #expect(result.calls >= 1)
        #expect(abs(result.levelDBFS - StagedStandIn.targetRMSDBFS) < 0.001, "\(result.levelDBFS) dBFS")
    }

    /// The recorder ran before and after the music: the music is what reaches
    /// the loudness, not the average with the silence, which is 4 dB lower.
    @Test func silenceAroundTheMusicDoesntMakeItLouder() async throws {
        let block = MusicLevel.blockFrames
        let result = try await whatTheModelSees(frames: 5 * block) { _, frame in
            guard (block..<3 * block).contains(frame) else { return 0 }
            return 0.05 * Float(sin(2 * .pi * 441 * Double(frame) / 44_100))
        }
        #expect(abs(result.levelDBFS - StagedStandIn.targetRMSDBFS) < 0.01, "\(result.levelDBFS) dBFS")
    }

    /// The whole way: downloaded, compiled, checked, warmed, found again at the
    /// next launch, and used to split a recording.
    @MainActor
    @Test func aStagedSpectrogramOnlyModelInstallsWarmsUpAndSplitsARecording() async throws {
        let rig = try ModelInstallRig("staged", families: [StagedStandIn.family])
        defer { rig.cleanup() }
        await rig.install()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.spy.loadCount == 1, "the warm-up")
        let receipt = try #require(rig.receipt())
        #expect(receipt.contract == StagedStandIn.id)
        #expect(receipt.contractMetadata == StagedStandIn.metadata)
        #expect(receipt.warmedOnOSBuild == "25A100")
        #expect(rig.manager.readyModel?.installed.receipt == receipt)

        await rig.relaunch()
        let ready = try #require(rig.manager.readyModel)
        let engine = try CoreMLSeparationEngine(model: ready.modelID, contract: ready.contract,
                                                loadModel: rig.manager.loader(for: ready))
        let directory = try StemFixtures.makeTemporaryDirectory("staged-split")
        defer { try? FileManager.default.removeItem(at: directory) }
        // With an offset, which this family must neither remove nor add back.
        let mix = try await EngineFixtures.writeMix(.wav, sampleRate: 44_100, frames: 88_200, in: directory,
                                              signal: EngineFixtures.offsetAndSwelling(sampleRate: 44_100))
        let request = try EngineFixtures.request(for: mix, outputGain: 0.5)

        let result = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request)

        let audio = EngineFixtures.double(try EngineFixtures.readMix(mix))
        for (stem, gain) in StagedStandIn.gains {
            let expected = audio.map { channel in channel.map { $0 * gain * 0.5 } }
            let snr = EngineFixtures.snrDB(reference: expected, test: try #require(result.stems[stem]))
            #expect(snr >= 110, "\(stem.rawValue) \(snr) dB")
        }
        let report = try #require(await engine.lastRunReport)
        #expect(report.segmentCount == 17, "88 200 frames in strides of 5 512: half a segment")
        #expect(report.predictions == 17)
        #expect(report.outputCopies == 17)
    }

    /// The same model and catalog entry, meeting the app's own list.
    @MainActor
    @Test func theAppsOwnListNeverOffersIt() async throws {
        let rig = try ModelInstallRig("staged", families: [StagedStandIn.family])
        defer { rig.cleanup() }
        rig.spy.set { $0.families = StemModelFamily.shipped }
        await rig.relaunch()
        #expect(rig.manager.state == .unavailable)
        #expect(rig.manager.offeredEntry == nil)
        rig.manager.startDownload(rig.entry)
        await rig.settled()
        #expect(rig.manager.state == .unavailable)
        #expect(rig.harness.server.requests.isEmpty)
    }

    /// A catalog that calls it HTDemucs gets it downloaded, and no further: what
    /// decides is the contract in the model.
    @MainActor
    @Test func aCatalogThatNamesItWronglyInstallsNothing() async throws {
        let rig = try ModelInstallRig("staged")
        defer { rig.cleanup() }
        await rig.install()
        #expect(rig.harness.server.requests.count == 1)
        // Which failure it is belongs to the tests of the installer.
        guard case .failed = rig.manager.state else {
            Issue.record("a model with another contract is \(rig.manager.state)")
            return
        }
        #expect(rig.spy.loadCount == 0)
        #expect(rig.receipt() == nil)
    }
}

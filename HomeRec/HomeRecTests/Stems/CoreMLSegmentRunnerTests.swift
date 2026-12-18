//
//  CoreMLSegmentRunnerTests.swift
//  HomeRecTests
//
//  The segment runner against the committed stand-ins, on `.cpuOnly` (the CI
//  VM has no representative GPU): the contract accepts the good models and
//  refuses the bad ones before any prediction, each prediction matches its
//  analytic oracle, a non-finite result is retried once and then reported,
//  cancellation stops a prediction from starting, and every segment reuses
//  the same buffers.
//
//  Tolerances follow 05 §2.4 (at least 10 dB below the measured value and at
//  least 20 dB above the nearest mutation); both numbers are noted beside
//  each threshold.
//

import CoreML
import Foundation
import Testing
@testable import HomeRec

@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct CoreMLSegmentRunnerTests {

    private func runner(_ name: String) async throws -> CoreMLSegmentRunner {
        try await CoreMLSegmentRunner(compiledModelAt: StemFixtures.compiledStandIn(name), computeUnits: .cpuOnly)
    }

    /// Fills the inputs with seeded noise and returns what was written.
    @discardableResult
    private func fill(_ runner: CoreMLSegmentRunner, seed: UInt64, mixOffset: Float = 0.01) throws -> (mix: [Float], spec: [Float]) {
        let mix = StemFixtures.noise(count: StemFixtures.mixCount, seed: seed, scale: 0.4, offset: mixOffset)
        let spec = StemFixtures.noise(count: StemFixtures.specCount, seed: seed &+ 1, scale: 3)
        try runner.withInputs { mixBuffer, specBuffer in
            _ = mixBuffer.update(fromContentsOf: mix)
            _ = specBuffer.update(fromContentsOf: spec)
        }
        return (mix, spec)
    }

    private func snr(_ runner: CoreMLSegmentRunner, _ name: String, mix: [Float], spec: [Float]) throws -> (spec: Double, wave: Double) {
        let expected = StemFixtures.reference(name, mix: mix, spec: spec)
        return try runner.withOutputs { specOut, waveOut in
            (StemFixtures.snrDB(reference: expected.specOut, test: specOut),
             StemFixtures.snrDB(reference: expected.waveOut, test: waveOut))
        }
    }

    // MARK: Contract

    @Test(arguments: ["identity", "gains", "bands", "mixer", "nan"])
    func goodStandInsLoadWithTheRealModelsSourceOrder(name: String) async throws {
        let runner = try await runner(name)
        #expect(runner.contract.sources == [.drums, .bass, .other, .vocals])
        #expect(runner.contract.geometry == StemModelGeometry(
            sampleRate: 44_100, segmentFrames: 22_050, overlap: 0.25, transitionPower: 1,
            nfft: 4096, hop: 1024, framing: .htdemucs, sourceCount: 4, audioChannels: 2))
        #expect(runner.predictionCount == 0)
    }

    @Test func aShapeThatDisagreesWithTheMetadataIsRefusedBeforeAnyPrediction() async throws {
        let compiled = try await StemFixtures.compiledStandIn("shapeMismatch")
        // The model loads fine; only the contract can tell.
        let model = try await MLModel.load(contentsOf: compiled, configuration: CoreMLSegmentRunner.configuration(.cpuOnly))
        #expect(throws: StemModelContract.Violation.wrongShape("mix", expected: [1, 2, 22_050], actual: [1, 2, 22_051])) {
            try StemModelContract(validating: model.modelDescription)
        }
        await #expect(throws: SeparationError.modelContractMismatch) {
            _ = try await CoreMLSegmentRunner(compiledModelAt: compiled, computeUnits: .cpuOnly)
        }
    }

    @Test func aCorruptPackageFailsToCompileAndLeavesNothingBehind() async throws {
        let work = try StemFixtures.makeTemporaryDirectory("corrupt")
        defer { try? FileManager.default.removeItem(at: work) }
        let package = try StemFixtures.extract(try StemFixtures.url(of: "standin-corrupt.aar"),
                                               into: work.appendingPathComponent("staging"))
        let destination = work.appendingPathComponent("compiled/model.mlmodelc")

        await #expect(throws: SeparationError.modelUnavailable) {
            _ = try await CoreMLSegmentRunner.compileModel(packageAt: package, to: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func compilingPutsTheModelWhereTheCallerSaysAndReplacesAnOldOne() async throws {
        let work = try StemFixtures.makeTemporaryDirectory("compile")
        defer { try? FileManager.default.removeItem(at: work) }
        let package = try StemFixtures.extract(try StemFixtures.url(of: "standin-gains.aar"),
                                               into: work.appendingPathComponent("staging"))
        let destination = work.appendingPathComponent("Models/1.0.0/model.mlmodelc")

        #expect(try await CoreMLSegmentRunner.compileModel(packageAt: package, to: destination) == destination)
        #expect(try await CoreMLSegmentRunner.compileModel(packageAt: package, to: destination) == destination)
        let runner = try await CoreMLSegmentRunner(compiledModelAt: destination, computeUnits: .cpuOnly)
        #expect(runner.contract.sources.count == 4)
    }

    @Test func aModelLoadedElsewhereIsCheckedAndAdopted() async throws {
        let configuration = CoreMLSegmentRunner.configuration(.cpuOnly)
        let good = try await MLModel.load(contentsOf: StemFixtures.compiledStandIn("gains"), configuration: configuration)
        let runner = try CoreMLSegmentRunner(model: good)
        #expect(runner.contract.sources == [.drums, .bass, .other, .vocals])
        let (mix, spec) = try fill(runner, seed: 11)
        try await runner.predict(segment: 0)
        let measured = try snr(runner, "gains", mix: mix, spec: spec)
        #expect(measured.spec >= 100 && measured.wave >= 100)

        let bad = try await MLModel.load(contentsOf: StemFixtures.compiledStandIn("shapeMismatch"),
                                         configuration: configuration)
        // Not `#expect(throws:)`: its closure would capture the model, which
        // `init(model:)` takes as `sending`.
        do {
            _ = try CoreMLSegmentRunner(model: bad)
            Issue.record("a model that breaks the contract was adopted")
        } catch {
            #expect(error as? SeparationError == .modelContractMismatch)
        }
    }

    // MARK: Oracles

    // Measured on an Apple Silicon Mac, CPU FP32: identity and bands exact
    // (+∞); gains 153.8 dB (3/16 isn't a power of two); mixer 141.6 dB
    // (FP32 reductions). Nearest mutation measured: buffers laid out in the
    // wrong axis order, −3 dB for every model. 100 dB keeps both margins.
    @Test(arguments: ["identity", "gains", "bands", "mixer"])
    func aPredictionMatchesItsAnalyticOracle(name: String) async throws {
        let runner = try await runner(name)
        let (mix, spec) = try fill(runner, seed: 42)

        try await runner.predict(segment: 0)

        let measured = try snr(runner, name, mix: mix, spec: spec)
        #expect(measured.spec >= 100, "spec_out \(measured.spec) dB")
        #expect(measured.wave >= 100, "wave_out \(measured.wave) dB")
        #expect(runner.predictionCount == 1)
    }

    // MARK: Non-finite output

    @Test func aNonFiniteResultIsRetriedOnceThenReported() async throws {
        let runner = try await runner("nan")
        try fill(runner, seed: 7, mixOffset: 1)   // mean(mix) > 0.5: the model returns NaN

        await #expect(throws: SeparationError.nonFiniteOutput(segment: 0)) {
            try await runner.predict(segment: 0)
        }
        #expect(runner.predictionCount == 2)
    }

    @Test func aFiniteSegmentPassesAndTheFailingOneIsNamed() async throws {
        let runner = try await runner("nan")
        try fill(runner, seed: 8)
        try await runner.predict(segment: 0)
        #expect(runner.predictionCount == 1)

        try fill(runner, seed: 9, mixOffset: 1)
        await #expect(throws: SeparationError.nonFiniteOutput(segment: 1)) {
            try await runner.predict(segment: 1)
        }
        #expect(runner.predictionCount == 3)
    }

    // MARK: Cancellation

    @Test func noPredictionStartsAfterCancellation() async throws {
        let runner = try await runner("identity")
        try fill(runner, seed: 3)
        withUnsafeCurrentTask { $0?.cancel() }

        await #expect(throws: CancellationError.self) {
            try await runner.predict(segment: 0)
        }
        #expect(runner.predictionCount == 0)
    }

    // MARK: Buffers

    @Test func everySegmentReusesTheSameArraysAndMemory() async throws {
        let runner = try await runner("mixer")
        func addresses() throws -> [UnsafeRawPointer?] {
            try runner.withInputs { mix, spec in [UnsafeRawPointer(mix.baseAddress), UnsafeRawPointer(spec.baseAddress)] }
                + runner.withOutputs { specOut, waveOut in
                    [UnsafeRawPointer(specOut.baseAddress), UnsafeRawPointer(waveOut.baseAddress)] }
        }
        let before = try addresses()

        for segment in 0..<3 {
            let (mix, spec) = try fill(runner, seed: UInt64(100 + segment))
            try await runner.predict(segment: segment)
            // Each segment's result is its own, so the backings really were written.
            let measured = try snr(runner, "mixer", mix: mix, spec: spec)
            #expect(measured.spec >= 100 && measured.wave >= 100, "segment \(segment)")
        }

        #expect(try addresses() == before)
        // Core ML wrote straight into the backings: no segment-sized copy.
        #expect(runner.outputCopyCount == 0)
    }

    // MARK: Configuration

    @Test func productionRunsOnCPUAndGPUAndNeverTheNeuralEngine() {
        #expect(StemComputeUnits.production == .cpuAndGPU)
        let configuration = CoreMLSegmentRunner.configuration(.production)
        #expect(configuration.computeUnits == .cpuAndGPU)
        #expect(!configuration.allowLowPrecisionAccumulationOnGPU)
        #expect(CoreMLSegmentRunner.configuration(.cpuOnly).computeUnits == .cpuOnly)
    }
}

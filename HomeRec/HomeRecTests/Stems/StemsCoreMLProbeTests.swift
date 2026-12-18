//
//  StemsCoreMLProbeTests.swift
//  HomeRecTests
//
//  Answers one question before anything is built on it: does a CPU-only Core ML
//  model run on the CI virtual machine? (05 §1.4, review gap G12.)
//
//  It uses Core ML directly, not the app's runner, so its answer is about the
//  machine and not about our code: the same `compileModel(at:)` production uses,
//  a `.cpuOnly` load, one async prediction, and the stand-in's analytic output.
//  Read the result from the `.xcresult`, not the console: the test must *pass*,
//  not skip. The attachment records which compute devices the machine offers.
//

import CoreML
import Foundation
import Testing

@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct StemsCoreMLProbeTests {

    @Test func cpuOnlyStandInRuns() async throws {
        let devices = MLModel.availableComputeDevices.map { String(describing: $0) }
        Attachment.record(devices.joined(separator: "\n"), named: "availableComputeDevices.txt")

        let compiled = try await StemFixtures.compiledStandIn("mixer")
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let model = try await MLModel.load(contentsOf: compiled, configuration: configuration)

        let mix = StemFixtures.noise(count: StemFixtures.mixCount, seed: 1, scale: 0.4, offset: 0.01)
        let spec = StemFixtures.noise(count: StemFixtures.specCount, seed: 2, scale: 3)
        let mixArray = try MLMultiArray(shape: [1, 2, NSNumber(value: StemFixtures.segmentFrames)], dataType: .float32)
        let specArray = try MLMultiArray(
            shape: [1, 4, NSNumber(value: StemFixtures.bins), NSNumber(value: StemFixtures.frames)],
            dataType: .float32)
        StemFixtures.write(mix, into: mixArray)
        StemFixtures.write(spec, into: specArray)
        let input = try MLDictionaryFeatureProvider(dictionary: ["mix": mixArray, "spec": specArray])

        let output = try await model.prediction(from: input, options: MLPredictionOptions())

        let expected = StemFixtures.reference("mixer", mix: mix, spec: spec)
        let specOut = try #require(output.featureValue(for: "spec_out")?.multiArrayValue)
        let waveOut = try #require(output.featureValue(for: "wave_out")?.multiArrayValue)
        // Measured 141.6 dB on an Apple Silicon Mac (CPU FP32); the gains
        // stand-in checked against this oracle measures 0 dB.
        #expect(StemFixtures.snrDB(reference: expected.specOut, test: StemFixtures.logicalFloats(specOut)) >= 90)
        #expect(StemFixtures.snrDB(reference: expected.waveOut, test: StemFixtures.logicalFloats(waveOut)) >= 90)
    }
}

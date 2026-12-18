//
//  CoreMLSegmentRunnerInFlightTests.swift
//  HomeRecTests
//
//  What the runner's owner sees while a prediction is in flight, which a real
//  Core ML call is too quick to hold open for a test: the buffers and a
//  second prediction are refused with `.busy` (the owner re-entered), a
//  cancellation that arrives mid-prediction discards the result without a
//  retry, and a result that contradicts the model's own description is a
//  contract mismatch rather than a retryable failure.
//
//  The real model is loaded (so the contract and buffers are real); only the
//  prediction call is replaced by one the test holds open and then answers
//  the way Core ML does, by returning the output backings it was given.
//

import CoreML
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct CoreMLSegmentRunnerInFlightTests {

    /// A prediction call held at a gate, answering with `respond`.
    final class HeldPrediction {
        let gate = Gate()
        var calls = 0
        var respond: (MLPredictionOptions) throws -> any MLFeatureProvider = { options in
            try MLDictionaryFeatureProvider(dictionary: options.outputBackings)
        }
    }

    private func runner(_ held: HeldPrediction) async throws -> CoreMLSegmentRunner {
        try await CoreMLSegmentRunner(
            compiledModelAt: StemFixtures.compiledStandIn("identity"), computeUnits: .cpuOnly,
            predictionCall: { _, options in
                held.calls += 1
                await held.gate.wait()
                return try held.respond(options)
            })
    }

    @Test func buffersAndASecondPredictionAreRefusedWhileOneIsInFlight() async throws {
        let held = HeldPrediction()
        let runner = try await runner(held)
        let first = Task { try await runner.predict(segment: 0) }
        await waitUntil("the prediction to be in flight") { held.gate.isWaiting }

        #expect(runner.isPredicting)
        #expect(throws: SeparationError.busy) { try runner.withInputs { _, _ in } }
        #expect(throws: SeparationError.busy) { try runner.withOutputs { _, _ in } }
        await #expect(throws: SeparationError.busy) { try await runner.predict(segment: 1) }
        #expect(held.calls == 1)

        held.gate.release()
        try await first.value
        #expect(!runner.isPredicting)
        #expect(runner.predictionCount == 1)
        try runner.withInputs { _, _ in }   // the owner's turn again
    }

    @Test func aCancellationDuringAPredictionDiscardsItWithoutARetry() async throws {
        let held = HeldPrediction()
        let runner = try await runner(held)
        let prediction = Task { try await runner.predict(segment: 0) }
        await waitUntil("the prediction to be in flight") { held.gate.isWaiting }

        prediction.cancel()
        // Core ML can't be interrupted: the call runs to its end first.
        held.gate.release()

        await #expect(throws: CancellationError.self) { try await prediction.value }
        #expect(runner.predictionCount == 1)
        #expect(held.calls == 1)
        #expect(!runner.isPredicting)
    }

    @Test func aResultThatContradictsTheContractIsAMismatchNotARetry() async throws {
        let held = HeldPrediction()
        held.gate.release()
        let runner = try await runner(held)

        held.respond = { options in
            var outputs = options.outputBackings
            outputs["spec_out"] = try MLMultiArray(shape: [1, 4, 4, 2048, 21], dataType: .float32)
            return try MLDictionaryFeatureProvider(dictionary: outputs)
        }
        await #expect(throws: SeparationError.modelContractMismatch) { try await runner.predict(segment: 0) }

        held.respond = { options in
            var outputs = options.outputBackings
            outputs["wave_out"] = try MLMultiArray(shape: [1, 4, 2, 22_050], dataType: .float16)
            return try MLDictionaryFeatureProvider(dictionary: outputs)
        }
        await #expect(throws: SeparationError.modelContractMismatch) { try await runner.predict(segment: 1) }

        held.respond = { options in
            var outputs = options.outputBackings
            outputs["wave_out"] = nil
            return try MLDictionaryFeatureProvider(dictionary: outputs)
        }
        await #expect(throws: SeparationError.modelContractMismatch) { try await runner.predict(segment: 2) }
        #expect(runner.predictionCount == 3)
    }
}

//
//  CoreMLSegmentRunner.swift
//  HomeRec
//
//  Runs one segment at a time through a separation model that meets
//  `StemModelContract` (BL-189f3). The engine around it (f4) does the STFT,
//  the overlap-add and the streaming; this type only owns the model, its
//  buffers and the prediction call.
//
//  ⚠️ Threading: not `Sendable`, on purpose. `MLModel`, the `MLMultiArray`s and
//  the buffers behind them carry mutable state that the compiler can't see,
//  so a runner belongs to exactly one actor (the engine's) for its lifetime,
//  and none of its parts may be stored anywhere else. Its async methods run on
//  that actor's executor (nonisolated async functions inherit the caller's
//  isolation here), and the prediction itself is Core ML's async call, so the
//  actor suspends for the second or so a segment takes instead of blocking a
//  thread of the cooperative pool.
//
//  Why preallocated buffers: one segment of the real model's `spec_out` is
//  about 44 MB. The inputs are `MLMultiArray`s over memory this runner owns,
//  and the outputs are handed to Core ML as output backings, so every segment
//  reads and writes the same memory. What Core ML still allocates per
//  segment is its own result object (a small provider that points at our
//  backings) and whatever scratch it uses inside the prediction; nothing
//  segment-sized is allocated here.
//
//  Why cancellation is checked before every prediction, retry included: a
//  prediction can't be interrupted once started, so the only way to honour a
//  pause promptly is never to start one after cancellation (R-PAUSE).
//

import Accelerate
import CoreML
import Foundation

/// Where a model may run. Deliberately not `MLComputeUnits`: the Neural
/// Engine is excluded by decision, so `.all` and `.cpuAndNeuralEngine` can't
/// be asked for at all.
nonisolated enum StemComputeUnits: Sendable, Equatable {
    /// Production.
    case cpuAndGPU
    /// Tests and CI, where the GPU is absent or unrepresentative.
    case cpuOnly

    static let production: StemComputeUnits = .cpuAndGPU

    var coreML: MLComputeUnits {
        switch self {
        case .cpuAndGPU: return .cpuAndGPU
        case .cpuOnly: return .cpuOnly
        }
    }
}

nonisolated final class CoreMLSegmentRunner {

    // MARK: Compiling and configuring

    /// Compiles an extracted `.mlpackage` to `destination` (a `.mlmodelc`
    /// path the caller chooses), replacing anything already there.
    ///
    /// - Throws: `SeparationError.modelUnavailable` if the package doesn't
    ///   compile or the result can't be moved into place.
    static func compileModel(packageAt package: URL, to destination: URL) async throws -> URL {
        let compiled: URL
        do {
            compiled = try await MLModel.compileModel(at: package)
        } catch {
            throw SeparationError.modelUnavailable
        }
        // Gone after a successful move; otherwise don't leave it in the temporary folder.
        defer { try? FileManager.default.removeItem(at: compiled) }
        do {
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: compiled)
            } else {
                try fileManager.moveItem(at: compiled, to: destination)
            }
        } catch {
            throw SeparationError.modelUnavailable
        }
        return destination
    }

    /// The one place a model configuration is made.
    static func configuration(_ units: StemComputeUnits) -> MLModelConfiguration {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units.coreML
        // Its default today, pinned: true would silently accumulate in FP16
        // on the GPU, and the model's parity was measured in FP32.
        configuration.allowLowPrecisionAccumulationOnGPU = false
        return configuration
    }

    // MARK: State

    /// The contract the model was checked against when it was loaded.
    let contract: StemModelContract
    /// Predictions started, retries included. For tests and diagnostics.
    private(set) var predictionCount = 0
    /// True while a prediction is in flight; the buffers belong to Core ML then.
    private(set) var isPredicting = false
    /// Predictions whose result Core ML did not write into the output
    /// backings, so it had to be copied. Expected to stay 0.
    private(set) var outputCopyCount = 0

    private let model: MLModel
    // Internal (not private) so tests can check the arrays are the same
    // objects from one segment to the next.
    let mixArray: MLMultiArray
    let specArray: MLMultiArray
    let specOutArray: MLMultiArray
    let waveOutArray: MLMultiArray
    private let inputs: MLDictionaryFeatureProvider
    private let options: MLPredictionOptions

    // MARK: Loading

    /// Loads a compiled model, checks it against the contract and allocates
    /// every buffer a segment needs.
    ///
    /// - Throws: `SeparationError.modelUnavailable` if the model can't be
    ///   loaded, `.modelContractMismatch` if it doesn't meet the contract.
    ///   Nothing is predicted.
    init(compiledModelAt url: URL, computeUnits: StemComputeUnits) async throws {
        let model: MLModel
        do {
            model = try await MLModel.load(contentsOf: url, configuration: Self.configuration(computeUnits))
        } catch {
            throw SeparationError.modelUnavailable
        }
        let contract: StemModelContract
        do {
            contract = try StemModelContract(validating: model.modelDescription)
        } catch {
            throw SeparationError.modelContractMismatch
        }
        self.model = model
        self.contract = contract

        let inputShapes = contract.inputShapes
        let outputShapes = contract.outputShapes
        mixArray = try Self.makeArray(inputShapes[StemModelContract.Tensor.mix])
        specArray = try Self.makeArray(inputShapes[StemModelContract.Tensor.spec])
        specOutArray = try Self.makeArray(outputShapes[StemModelContract.Tensor.specOut])
        waveOutArray = try Self.makeArray(outputShapes[StemModelContract.Tensor.waveOut])
        inputs = try MLDictionaryFeatureProvider(dictionary: [
            StemModelContract.Tensor.mix: MLFeatureValue(multiArray: mixArray),
            StemModelContract.Tensor.spec: MLFeatureValue(multiArray: specArray),
        ])
        options = MLPredictionOptions()
        options.outputBackings = [
            StemModelContract.Tensor.specOut: specOutArray,
            StemModelContract.Tensor.waveOut: waveOutArray,
        ]
    }

    /// A zeroed, contiguous Float32 array over memory it frees itself.
    private static func makeArray(_ shape: [Int]?) throws -> MLMultiArray {
        guard let shape else { throw SeparationError.modelContractMismatch }
        let count = shape.reduce(1, *)
        let memory = UnsafeMutableRawPointer.allocate(byteCount: count * MemoryLayout<Float>.stride,
                                                      alignment: 64)
        memory.initializeMemory(as: Float.self, repeating: 0, count: count)
        var strides = [Int](repeating: 1, count: shape.count)
        for axis in shape.indices.dropLast().reversed() {
            strides[axis] = strides[axis + 1] * shape[axis + 1]
        }
        do {
            return try MLMultiArray(dataPointer: memory,
                                    shape: shape.map { NSNumber(value: $0) },
                                    dataType: .float32,
                                    strides: strides.map { NSNumber(value: $0) },
                                    deallocator: { $0.deallocate() })
        } catch {
            memory.deallocate()
            throw SeparationError.modelUnavailable
        }
    }

    // MARK: Buffers

    /// Gives the input buffers to `body` to fill before `predict`.
    ///
    /// Contiguous Float32 in C order: `mix` is `[channel][sample]`
    /// (`audioChannels × segmentFrames`), `spec` is `[cac][bin][frame]` with
    /// CaC planes L.re, L.im, R.re, R.im. The memory is reused by every
    /// segment, so whatever the previous segment left there is overwritten
    /// only where `body` writes.
    func withInputs<R>(
        _ body: (_ mix: UnsafeMutableBufferPointer<Float>, _ spec: UnsafeMutableBufferPointer<Float>) throws -> R
    ) rethrows -> R {
        assert(!isPredicting, "inputs written during a prediction")
        return try mixArray.withUnsafeMutableBufferPointer(ofType: Float.self) { mix, _ in
            try specArray.withUnsafeMutableBufferPointer(ofType: Float.self) { spec, _ in
                try body(mix, spec)
            }
        }
    }

    /// Gives the last prediction's outputs to `body`.
    ///
    /// Contiguous Float32 in C order: `specOut` is `[source][cac][bin][frame]`
    /// and `waveOut` is `[source][channel][sample]`, with `source` indexing
    /// `contract.sources`. Valid until the next `predict`.
    func withOutputs<R>(
        _ body: (_ specOut: UnsafeBufferPointer<Float>, _ waveOut: UnsafeBufferPointer<Float>) throws -> R
    ) rethrows -> R {
        assert(!isPredicting, "outputs read during a prediction")
        return try specOutArray.withUnsafeBufferPointer(ofType: Float.self) { specOut in
            try waveOutArray.withUnsafeBufferPointer(ofType: Float.self) { waveOut in
                try body(specOut, waveOut)
            }
        }
    }

    // MARK: Predicting

    /// Runs the model once on the current inputs; the outputs are then
    /// readable through `withOutputs`.
    ///
    /// A result containing NaN or infinity is retried once, because the GPU
    /// has been seen to return a wrong segment that is right on a second try.
    ///
    /// - Parameter segment: the zero-based segment index, used only to label
    ///   an error.
    /// - Throws: `CancellationError` if the task is cancelled before a
    ///   prediction starts (none is then started) or while one runs (its
    ///   result is discarded); `SeparationError.inferenceFailed(segment:)` if
    ///   Core ML fails; `.nonFiniteOutput(segment:)` if both attempts return a
    ///   non-finite value.
    ///   `SeparationError.busy` if called while another prediction of this
    ///   runner is in flight (actor reentrancy), which is an owner bug.
    func predict(segment: Int) async throws {
        guard !isPredicting else { throw SeparationError.busy }
        isPredicting = true
        defer { isPredicting = false }
        for _ in 0..<2 {
            try Task.checkCancellation()
            predictionCount += 1
            // Core ML's async prediction runs off this actor, so the compiler
            // sees the model, the inputs and the options (which hold the
            // output backings) being sent away while the runner still holds
            // them. That is safe here and only here: Core ML only reads the
            // inputs and writes the backings during the call, the runner is
            // confined to one actor that awaits the call, and `isPredicting`
            // keeps every other use of the buffers out until it returns.
            nonisolated(unsafe) let model = model
            nonisolated(unsafe) let inputs: any MLFeatureProvider = inputs
            nonisolated(unsafe) let options = options
            let result: MLFeatureProvider
            do {
                result = try await model.prediction(from: inputs, options: options)
            } catch {
                // Core ML may surface a cancelled task as its own error.
                try Task.checkCancellation()
                throw SeparationError.inferenceFailed(segment: segment)
            }
            try Task.checkCancellation()
            try adoptOutput(StemModelContract.Tensor.specOut, into: specOutArray, from: result, segment: segment)
            try adoptOutput(StemModelContract.Tensor.waveOut, into: waveOutArray, from: result, segment: segment)
            if Self.isFinite(specOutArray) && Self.isFinite(waveOutArray) { return }
        }
        throw SeparationError.nonFiniteOutput(segment: segment)
    }

    /// Makes sure `backing` holds the result. Core ML writes into the backing
    /// it was given; if it ever returns a different array instead, its values
    /// are copied in, honouring that array's strides.
    private func adoptOutput(_ name: String, into backing: MLMultiArray,
                             from result: MLFeatureProvider, segment: Int) throws {
        guard let produced = result.featureValue(for: name)?.multiArrayValue,
              produced.shape == backing.shape, produced.dataType == .float32
        else { throw SeparationError.inferenceFailed(segment: segment) }
        guard produced !== backing else { return }
        outputCopyCount += 1
        let shape = produced.shape.map(\.intValue)
        let strides = produced.strides.map(\.intValue)
        produced.withUnsafeBufferPointer(ofType: Float.self) { source in
            backing.withUnsafeMutableBufferPointer(ofType: Float.self) { destination, _ in
                var index = [Int](repeating: 0, count: shape.count)
                for flat in 0..<destination.count {
                    var offset = 0
                    for axis in shape.indices { offset += index[axis] * strides[axis] }
                    destination[flat] = source[offset]
                    var axis = shape.count - 1
                    while axis >= 0 {
                        index[axis] += 1
                        if index[axis] < shape[axis] { break }
                        index[axis] = 0
                        axis -= 1
                    }
                }
            }
        }
    }

    /// True unless some element is NaN or ±infinity.
    ///
    /// The sum of magnitudes (vDSP) is finite exactly when every element is,
    /// unless finite values overflow it; only then is each element checked.
    private static func isFinite(_ array: MLMultiArray) -> Bool {
        array.withUnsafeBufferPointer(ofType: Float.self) { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return true }
            var magnitude: Float = 0
            vDSP_svemg(base, 1, &magnitude, vDSP_Length(buffer.count))
            if magnitude.isFinite { return true }
            return buffer.allSatisfy(\.isFinite)
        }
    }
}

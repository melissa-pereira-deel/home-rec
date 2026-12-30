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
//  A staged model is the exception. Core ML refuses output backings for a
//  pipeline, so it allocates the result and its rows are copied into the same
//  memory the backings would have been.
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
    /// backings, so it had to be copied. Expected to stay 0, except for a
    /// staged model, which copies every one.
    private(set) var outputCopyCount = 0

    /// The call that runs one prediction. Production calls Core ML; tests
    /// substitute one they can hold open, to reach the states that only
    /// exist while a prediction is in flight.
    typealias PredictionCall = (_ input: any MLFeatureProvider, _ options: MLPredictionOptions)
        async throws -> any MLFeatureProvider

    private let model: MLModel
    private let predictionCall: PredictionCall?
    private let mixArray: MLMultiArray
    private let specArray: MLMultiArray
    private let specOutArray: MLMultiArray
    /// Nil when the model returns no waveform.
    private let waveOutArray: MLMultiArray?
    private let inputs: MLDictionaryFeatureProvider
    private let options: MLPredictionOptions

    // MARK: Loading

    /// Takes a loaded model, checks it against the contract and allocates
    /// every buffer a segment needs.
    ///
    /// Production passes the model the installer loaded (with its
    /// recompile-once policy and the production configuration); `sending`
    /// because the runner keeps it for its own actor from then on.
    ///
    /// - Parameter families: the kinds of model to accept. The engine and the
    ///   installer already know the model's contract and pass its family alone.
    /// - Throws: `SeparationError.modelContractMismatch` if the model doesn't
    ///   meet the contract (sizes included: see `StemModelContract.Limits`).
    ///   Nothing is predicted.
    init(model: sending MLModel, families: [StemModelFamily] = StemModelFamily.shipped,
         predictionCall: PredictionCall? = nil) throws {
        let contract: StemModelContract
        do {
            contract = try StemModelContract(validating: model.modelDescription, families: families)
        } catch {
            throw SeparationError.modelContractMismatch
        }
        self.model = model
        self.contract = contract
        self.predictionCall = predictionCall

        let inputShapes = contract.inputShapes
        let outputShapes = contract.outputShapes
        mixArray = try Self.makeArray(contract.audioShape)
        specArray = try Self.makeArray(inputShapes[StemModelContract.Tensor.spec])
        specOutArray = try Self.makeArray(outputShapes[StemModelContract.Tensor.specOut])
        waveOutArray = try contract.family.hasWaveform
            ? Self.makeArray(outputShapes[StemModelContract.Tensor.waveOut]) : nil
        var features = [StemModelContract.Tensor.spec: MLFeatureValue(multiArray: specArray)]
        if contract.family.hasWaveform {
            features[StemModelContract.Tensor.mix] = MLFeatureValue(multiArray: mixArray)
        }
        inputs = try MLDictionaryFeatureProvider(dictionary: features)
        options = MLPredictionOptions()
        if !contract.isStaged {
            var backings = [StemModelContract.Tensor.specOut: specOutArray]
            backings[StemModelContract.Tensor.waveOut] = waveOutArray
            options.outputBackings = backings
        }
    }

    /// Loads a compiled model itself, for tests and tools. Production loads
    /// through the installer and uses `init(model:)`.
    ///
    /// - Throws: `SeparationError.modelUnavailable` if the model can't be
    ///   loaded; otherwise as `init(model:)`.
    convenience init(compiledModelAt url: URL, computeUnits: StemComputeUnits,
                     families: [StemModelFamily] = StemModelFamily.shipped,
                     predictionCall: PredictionCall? = nil) async throws {
        let model: MLModel
        do {
            model = try await MLModel.load(contentsOf: url, configuration: Self.configuration(computeUnits))
        } catch {
            throw SeparationError.modelUnavailable
        }
        try self.init(model: model, families: families, predictionCall: predictionCall)
    }

    /// A zeroed, contiguous Float32 array over memory it frees itself. Every
    /// size is computed with overflow checks, although the contract has
    /// already capped them.
    private static func makeArray(_ shape: [Int]?) throws -> MLMultiArray {
        guard let shape, let count = StemModelContract.elementCount(shape) else {
            throw SeparationError.modelContractMismatch
        }
        let (byteCount, overflow) = count.multipliedReportingOverflow(by: MemoryLayout<Float>.stride)
        guard !overflow else { throw SeparationError.modelContractMismatch }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        memory.initializeMemory(as: Float.self, repeating: 0, count: count)
        var strides = [Int](repeating: 1, count: shape.count)
        for axis in shape.indices.dropLast().reversed() {
            strides[axis] = strides[axis + 1] * shape[axis + 1]   // ≤ count: cannot overflow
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
    /// CaC planes L.re, L.im, R.re, R.im. `mix` is there to make `spec` from
    /// even when the model doesn't take it. The memory is reused by every
    /// segment, so whatever the previous segment left there is overwritten
    /// only where `body` writes.
    ///
    /// - Throws: `SeparationError.busy` while a prediction is in flight (the
    ///   owner re-entered during `predict`): Core ML is reading these buffers
    ///   then. Otherwise whatever `body` throws.
    func withInputs<R>(
        _ body: (_ mix: UnsafeMutableBufferPointer<Float>, _ spec: UnsafeMutableBufferPointer<Float>) throws -> R
    ) throws -> R {
        guard !isPredicting else { throw SeparationError.busy }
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
    /// `contract.sources`. `waveOut` is empty when the model returns no
    /// waveform. Valid until the next `predict`.
    ///
    /// - Throws: `SeparationError.busy` while a prediction is in flight (Core
    ///   ML is writing these buffers then). Otherwise whatever `body` throws.
    func withOutputs<R>(
        _ body: (_ specOut: UnsafeBufferPointer<Float>, _ waveOut: UnsafeBufferPointer<Float>) throws -> R
    ) throws -> R {
        guard !isPredicting else { throw SeparationError.busy }
        return try specOutArray.withUnsafeBufferPointer(ofType: Float.self) { specOut in
            guard let waveOutArray else { return try body(specOut, UnsafeBufferPointer(start: nil, count: 0)) }
            return try waveOutArray.withUnsafeBufferPointer(ofType: Float.self) { waveOut in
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
    ///   result is discarded, and it is not retried);
    ///   `SeparationError.inferenceFailed(segment:)` if Core ML fails;
    ///   `.modelContractMismatch` if a result lacks an output or has another
    ///   shape or type than the contract (the model lied about itself, so a
    ///   retry can't help); `.nonFiniteOutput(segment:)` if both attempts
    ///   return a non-finite value;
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
            let result: any MLFeatureProvider
            do {
                if let predictionCall {
                    result = try await predictionCall(inputs, options)
                } else {
                    result = try await model.prediction(from: inputs, options: options)
                }
            } catch {
                // Core ML may surface a cancelled task as its own error.
                try Task.checkCancellation()
                throw SeparationError.inferenceFailed(segment: segment)
            }
            try Task.checkCancellation()
            try adoptOutput(StemModelContract.Tensor.specOut, into: specOutArray, from: result)
            if let waveOutArray {
                try adoptOutput(StemModelContract.Tensor.waveOut, into: waveOutArray, from: result)
            }
            if Self.isFinite(specOutArray) && waveOutArray.map(Self.isFinite) ?? true { return }
        }
        throw SeparationError.nonFiniteOutput(segment: segment)
    }

    /// Makes sure `backing` holds the result. Core ML writes into the backing
    /// it was given; for a staged model, which gets none, and if it ever
    /// returns a different array instead, the values are copied in.
    private func adoptOutput(_ name: String, into backing: MLMultiArray,
                             from result: any MLFeatureProvider) throws {
        guard let produced = result.featureValue(for: name)?.multiArrayValue else {
            throw SeparationError.modelContractMismatch
        }
        guard produced !== backing else { return }
        try Self.copy(produced, into: backing)
        outputCopyCount += 1
    }

    /// Copies `produced` into `backing`, a contiguous array of the same shape,
    /// a row at a time: Core ML pads rows and planes as it likes, and a segment
    /// is millions of elements.
    ///
    /// - Throws: `SeparationError.modelContractMismatch` if the shapes or the
    ///   element types differ, or the strides reach outside the array.
    static func copy(_ produced: MLMultiArray, into backing: MLMultiArray) throws {
        guard produced.shape == backing.shape, produced.dataType == .float32, backing.dataType == .float32 else {
            throw SeparationError.modelContractMismatch
        }
        let shape = produced.shape.map(\.intValue)
        let strides = produced.strides.map(\.intValue)
        // The furthest element the strides reach must lie inside the array.
        var reach = 0
        for (extent, stride) in zip(shape, strides) {
            let (step, overflow) = (extent - 1).multipliedReportingOverflow(by: stride)
            let (sum, overflowed) = reach.addingReportingOverflow(step)
            guard stride >= 0, !overflow, !overflowed else { throw SeparationError.modelContractMismatch }
            reach = sum
        }
        guard produced.withUnsafeBufferPointer(ofType: Float.self, { reach < $0.count }) else {
            throw SeparationError.modelContractMismatch
        }
        guard let row = shape.last, let step = strides.last else { throw SeparationError.modelContractMismatch }
        produced.withUnsafeBufferPointer(ofType: Float.self) { source in
            backing.withUnsafeMutableBufferPointer(ofType: Float.self) { destination, _ in
                guard let from = source.baseAddress, let to = destination.baseAddress else { return }
                var index = [Int](repeating: 0, count: shape.count - 1)
                for flat in Swift.stride(from: 0, to: destination.count, by: row) {
                    var offset = 0
                    for axis in index.indices { offset += index[axis] * strides[axis] }
                    if step == 1 {
                        (to + flat).update(from: from + offset, count: row)
                    } else {
                        for i in 0..<row { to[flat + i] = from[offset + i * step] }
                    }
                    var axis = index.count - 1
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

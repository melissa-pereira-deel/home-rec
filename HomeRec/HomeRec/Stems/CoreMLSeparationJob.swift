//
//  CoreMLSeparationJob.swift
//  HomeRec
//
//  One run of `CoreMLSeparationEngine` (BL-189f4): the two passes, the rings,
//  the five resamplers and the segment runner, stepped one unit per pull.
//
//  The numerics follow Demucs `apply_model(shifts=0)` with `api.py`'s
//  whole-track normalisation, as the wave-1 review re-derived them:
//    · statistics on model-rate audio (after the input resampler), mono
//      `(L + R) / 2`, mean and unbiased std, `s = std + 1e-8`;
//    · every sample normalised as `(x − m) / s` *before* it fills a segment
//      window, so the window's pads are zero in the normalised domain;
//    · the model's `mix` input is that window, its `spec` input the STFT of
//      the same window;
//    · per stem, mapped by name: `inverse(spec_out) + wave_out` (the model has
//      already undone its own per-segment normalisation), then `· s + m` once,
//      then `· outputGain`;
//    · overlap-add with the start of the transition triangle, `w[0..<length]`,
//      accumulating `w · y` and `w`, divided once a frame can receive no more.
//  Normalising after the padding instead, or de-normalising each branch on its
//  own, measured 22–48 dB and 0–14 dB against Demucs; this order measured
//  100–130 dB.
//
//  That is HTDemucs. In a family without a waveform the model has no `mix`
//  input and there is no `wave_out` to add; in one with a loudness target,
//  `m = 0` and `s` is what brings the track to it (`Summary.level`). The STFT
//  is the framing's. Everything else is the same for all.
//
//  Memory: the input window holds one segment plus one read's worth of
//  resampled audio, the output ring one segment per stem and channel, and the
//  runner and STFT scratch are sized by the segment. None of it depends on the
//  take's length, so a two-hour take needs what a ten-second one does.
//
//  ⚠️ Threading: not `Sendable`. A job belongs to the engine actor that made
//  it, and its async methods run on that actor's executor.
//

import Accelerate
import AVFoundation
import CoreML
import Foundation

nonisolated final class CoreMLSeparationJob {

    /// Mix frames read per block. Fixed, so memory doesn't follow the take.
    static let readBlockFrames = 65_536
    /// Pass-1 blocks per pull, so a long take's statistics pass reports
    /// progress (and stops for a pause) every ~10 s of audio.
    static let analysisBlocksPerUnit = 8
    /// Share of the progress bar the statistics pass takes.
    static let analysisShare = 0.03

    private enum Phase {
        case open, analysing, loading, separating(chunk: Int), done
    }

    private let request: SeparationRequest
    private let contract: StemModelContract
    private let config: SpectrogramConfig
    private let stems: [StemKind]
    /// `sourceIndex[i]` is the model output index of `stems[i]`.
    private let sourceIndex: [Int]
    private let loadModel: CoreMLSeparationEngine.ModelLoader
    private let predictionCall: CoreMLSeparationEngine.PredictionCall?

    private var phase = Phase.open
    /// Events computed by one unit and not yet pulled (a block and its progress).
    private var pending: [SeparationEvent] = []
    private var report = CoreMLSeparationEngine.RunReport(ending: .abandoned)

    // Reading
    private var reader: AVAudioFile?
    private var readBuffer: AVAudioPCMBuffer?
    private var framesRead: Int64 = 0
    private var inputResampler: StreamingResampler?
    private var inputFinished = false

    // Pass 1
    private var statistics: TrackStatistics
    private var summary: TrackStatistics.Summary?
    /// What the model's input is normalised with and its stems restored with.
    private var level = (offset: 0.0, scale: 1.0)

    // Pass 2
    private var plan: SegmentPlan?
    private var runner: CoreMLSegmentRunner?
    private var spectrogram: (any SegmentSpectrogram)?
    /// Normalised model-rate input; frame `inputStart + i` at index `i`.
    private var input: PlanarFloats?
    private var inputStart = 0
    private var inputCount = 0
    /// `w · y` per stem (2 channels each) and `Σ w`; index 0 is model frame `outputBase`.
    private var accumulators: [PlanarFloats] = []
    private var weightSums: PlanarFloats?
    private var outputBase = 0
    private var outputLive = 0
    /// One stem's model output for a segment, `[channel][L]`.
    private var stemScratch: PlanarFloats?
    /// Finalised model-rate frames of one stem on their way to its resampler.
    private var finalised: AVAudioPCMBuffer?
    private var outputResamplers: [StreamingResampler] = []
    /// Mix-rate frames per stem and channel, waiting to be emitted together.
    private var outputPending: [[[Float]]] = []
    private var emittedFrames: Int64 = 0

    init(
        request: SeparationRequest,
        contract: StemModelContract,
        config: SpectrogramConfig,
        stems: [StemKind],
        loadModel: @escaping CoreMLSeparationEngine.ModelLoader,
        predictionCall: CoreMLSeparationEngine.PredictionCall?
    ) {
        self.request = request
        self.contract = contract
        statistics = TrackStatistics(findsMusicLevel: contract.targetRMSDBFS != nil)
        self.config = config
        self.stems = stems
        sourceIndex = stems.map { stem in contract.sources.firstIndex(of: stem) ?? 0 }
        self.loadModel = loadModel
        self.predictionCall = predictionCall
    }

    // MARK: - Units

    /// Computes at most one unit of work and returns its first event; nil
    /// once every block has been delivered.
    func next() async throws -> SeparationEvent? {
        if !pending.isEmpty { return pending.removeFirst() }
        switch phase {
        case .open:
            try open()
            phase = .analysing
            return .progress(.analysing, fraction: 0)
        case .analysing:
            return try analyse()
        case .loading:
            return try await prepareSeparation()
        case .separating(let chunk):
            return try await separate(chunk: chunk)
        case .done:
            return nil
        }
    }

    /// Releases everything the run holds and says what it did. Called once,
    /// from the run's `onTermination`.
    func close(_ termination: SeparationRun.Termination) -> CoreMLSeparationEngine.RunReport {
        switch termination {
        case .finished: report.ending = .finished
        case .failed: report.ending = .failed
        case .cancelled: report.ending = .cancelled
        case .abandoned: report.ending = .abandoned
        }
        if let runner {
            report.predictions = runner.predictionCount
            report.outputCopies = runner.outputCopyCount
        }
        if let spectrogram {
            report.spectrogramScratchCapacity = spectrogram.scratchCapacity
            report.spectrogramScratchGrowth = spectrogram.scratchGrowthCount
        }
        closeReader()
        readBuffer = nil
        inputResampler = nil
        runner = nil
        spectrogram = nil
        input = nil
        accumulators = []
        weightSums = nil
        stemScratch = nil
        finalised = nil
        outputResamplers = []
        outputPending = []
        pending = []
        phase = .done
        return report
    }

    // MARK: - Opening

    /// Opens the mix read-only and checks it is still the file the request
    /// describes.
    private func open() throws {
        let file = try openMix()
        let format = file.processingFormat
        // What the caller measured must still hold.
        guard file.length == request.frameCount,
              format.sampleRate == request.sampleRate,
              Int(format.channelCount) == request.channelCount
        else {
            file.close()
            throw SeparationError.inputChanged
        }
        // What the engine can separate: stereo at a take rate.
        guard format.channelCount == 2 else {
            file.close()
            throw SeparationError.unsupportedInput("channels")
        }
        let rate = format.sampleRate
        guard rate == rate.rounded(), StreamingResampler.supportedSampleRates.contains(Int(rate)) else {
            file.close()
            throw SeparationError.unsupportedInput("sampleRate")
        }
        try startPass(with: file)
    }

    /// `AVAudioFile(forReading:)`, the only way the engine touches the mix,
    /// with the identity check that catches a file replaced under the same name.
    private func openMix() throws -> AVAudioFile {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: request.mixURL)
        } catch {
            throw SeparationError.inputUnreadable
        }
        if let expected = request.mixIdentity,
           FileIdentity(atPath: request.mixURL.path) != expected {
            file.close()
            throw SeparationError.inputChanged
        }
        return file
    }

    /// Starts reading `file` from its first frame through a fresh input
    /// resampler. A pass is a new stream, so it gets a new converter.
    private func startPass(with file: AVAudioFile) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(Self.readBlockFrames)) else {
            file.close()
            throw SeparationError.inputUnreadable
        }
        let resampler: StreamingResampler
        do {
            resampler = try StreamingResampler(fromSampleRate: request.sampleRate,
                                               toSampleRate: config.sampleRate)
        } catch {
            file.close()
            throw SeparationError.resamplingFailed
        }
        reader = file
        readBuffer = buffer
        framesRead = 0
        inputResampler = resampler
        inputFinished = false
        report.inputResamplerIsIdentity = resampler.isIdentity
    }

    private func closeReader() {
        reader?.close()
        reader = nil
    }

    // MARK: - Reading

    /// The next block of the mix at the model rate, or nil once the whole mix
    /// has been read and the resampler drained. Checks for cancellation first.
    private func nextModelRateBlock() throws -> AVAudioPCMBuffer? {
        try Task.checkCancellation()
        guard !inputFinished, let reader, let readBuffer, let inputResampler else { return nil }
        let remaining = request.frameCount - framesRead
        do {
            if remaining == 0 {
                inputFinished = true
                return try inputResampler.finish()
            }
            let count = AVAudioFrameCount(min(Int64(Self.readBlockFrames), remaining))
            do {
                try reader.read(into: readBuffer, frameCount: count)
            } catch {
                throw SeparationError.inputUnreadable
            }
            // Shorter than measured at open: the file changed under us.
            guard readBuffer.frameLength > 0 else { throw SeparationError.inputChanged }
            framesRead += Int64(readBuffer.frameLength)
            return try inputResampler.process(try asResamplerInput(readBuffer, for: inputResampler))
        } catch is StreamingResamplerError {
            throw SeparationError.resamplingFailed
        }
    }

    /// The file's processing format is the standard stereo format, but an
    /// `AVAudioFormat` can differ in ways (a channel layout) that the
    /// resampler's exact-format check would refuse; copy only then.
    private func asResamplerInput(_ block: AVAudioPCMBuffer, for resampler: StreamingResampler) throws -> AVAudioPCMBuffer {
        if block.format == resampler.inputFormat { return block }
        guard let copy = AVAudioPCMBuffer(pcmFormat: resampler.inputFormat, frameCapacity: block.frameLength),
              let source = block.floatChannelData, let destination = copy.floatChannelData
        else { throw SeparationError.resamplingFailed }
        copy.frameLength = block.frameLength
        for channel in 0..<2 {
            destination[channel].update(from: source[channel], count: Int(block.frameLength))
        }
        return copy
    }

    // MARK: - Pass 1

    private func analyse() throws -> SeparationEvent {
        for _ in 0..<Self.analysisBlocksPerUnit {
            guard let block = try nextModelRateBlock() else { return try finishAnalysis() }
            accumulate(block)
        }
        if framesRead == request.frameCount {
            // Only the resampler's tail is left: finish in this unit, so the
            // pass's closing event is the only one at its full share.
            while let block = try nextModelRateBlock() { accumulate(block) }
            return try finishAnalysis()
        }
        let fraction = Double(framesRead) / Double(request.frameCount) * Self.analysisShare
        return .progress(.analysing, fraction: fraction)
    }

    private func accumulate(_ block: AVAudioPCMBuffer) {
        let count = Int(block.frameLength)
        guard count > 0, let data = block.floatChannelData else { return }
        statistics.accumulate(left: UnsafeBufferPointer(start: data[0], count: count),
                              right: UnsafeBufferPointer(start: data[1], count: count))
    }

    private func finishAnalysis() throws -> SeparationEvent {
        let expected = inputResampler?.expectedOutputFrames(forInputFrames: request.frameCount)
        closeReader()
        inputResampler = nil
        readBuffer = nil
        let summary = statistics.summary
        self.summary = summary
        level = summary.level(targetRMSDBFS: contract.targetRMSDBFS)
        guard summary.frameCount == expected else { throw SeparationError.resamplingFailed }
        // Ruling #16: decided before any model loads, so no block precedes it.
        if summary.isSilent { throw SeparationError.silentInput }
        phase = .loading
        return .progress(.analysing, fraction: Self.analysisShare)
    }

    // MARK: - Between the passes

    /// Re-checks the mix, loads the model and allocates pass 2's buffers.
    private func prepareSeparation() async throws -> SeparationEvent {
        try Task.checkCancellation()
        let file = try openMix()
        guard file.length == request.frameCount else {
            file.close()
            throw SeparationError.inputChanged
        }
        try startPass(with: file)

        try Task.checkCancellation()
        let model: MLModel
        do {
            model = try await loadModel()
        } catch let error as SeparationError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SeparationError.modelUnavailable
        }
        report.modelLoads += 1
        // A pause that arrived during the load: the model goes with this throw.
        try Task.checkCancellation()

        // A method reference, not a closure literal: a literal here is
        // inferred `@concurrent` and would run the call on the global pool
        // instead of this actor's queue.
        let runnerCall: CoreMLSegmentRunner.PredictionCall? = predictionCall.map { PredictionForwarder(call: $0).forward }
        let runner = try CoreMLSegmentRunner(model: model, families: [contract.family], predictionCall: runnerCall)
        guard runner.contract == contract else { throw SeparationError.modelContractMismatch }
        self.runner = runner
        do {
            spectrogram = try config.framing.makeSpectrogram(config)
        } catch {
            throw SeparationError.modelContractMismatch
        }
        try allocateRings()
        phase = .separating(chunk: 0)
        return .progress(.separating, fraction: Self.analysisShare)
    }

    private func allocateRings() throws {
        guard let summary else { throw SeparationError.resamplingFailed }
        let plan = SegmentPlan(totalFrames: Int(summary.frameCount), config: config)
        self.plan = plan
        report.segmentCount = plan.chunkCount
        let length = config.segmentFrames
        // One segment, plus the most one read can add beyond what a segment
        // needs: a block's worth at the model rate and the converter's
        // held-back filter tail.
        let perRead = Int((Double(Self.readBlockFrames) * config.sampleRate / request.sampleRate).rounded(.up))
        input = PlanarFloats(channels: 2, capacity: length + perRead + 4096)
        inputStart = 0
        inputCount = 0
        accumulators = stems.map { _ in PlanarFloats(channels: 2, capacity: length) }
        weightSums = PlanarFloats(channels: 1, capacity: length)
        outputBase = 0
        outputLive = 0
        stemScratch = PlanarFloats(channels: 2, capacity: length)
        report.inputRingCapacity = input?.capacity ?? 0
        report.outputRingCapacity = length

        do {
            outputResamplers = try stems.map { _ in
                try StreamingResampler(fromSampleRate: config.sampleRate, toSampleRate: request.sampleRate,
                                       outputFrameCount: request.frameCount)
            }
        } catch {
            throw SeparationError.resamplingFailed
        }
        guard let format = outputResamplers.first?.inputFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(plan.stride))
        else { throw SeparationError.resamplingFailed }
        finalised = buffer
        outputPending = stems.map { _ in [[], []] }
        emittedFrames = 0
    }

    // MARK: - Pass 2

    private func separate(chunk index: Int) async throws -> SeparationEvent {
        guard let plan, let runner, let spectrogram, let input else { throw SeparationError.resamplingFailed }
        let chunk = plan.chunk(index)
        let length = config.segmentFrames

        dropInput(before: chunk.sourceRange.lowerBound)
        try fillInput(through: chunk.sourceRange.upperBound)
        let first = inputStart
        let available = inputCount
        try runner.withInputs { mix, spec in
            for channel in 0..<2 {
                plan.fillWindow(
                    for: chunk,
                    from: UnsafeBufferPointer(start: input.channel(channel), count: available),
                    sourceFirstFrame: first,
                    into: UnsafeMutableBufferPointer(rebasing: mix[(channel * length)..<((channel + 1) * length)])
                )
            }
            spectrogram.forward(UnsafeBufferPointer(mix), length: length, into: spec)
        }

        try await runner.predict(segment: index)

        try runner.withOutputs { specOut, waveOut in
            addToRing(chunk, specOut: specOut, waveOut: waveOut)
        }
        report.segmentsCompleted += 1

        try finalise(through: plan.finalisedThrough(afterChunk: index))
        let isLast = index == plan.chunkCount - 1
        if isLast {
            try Task.checkCancellation()
            try flush()
        }
        if let block = try takeBlock() { pending.append(.block(block)) }
        if isLast {
            guard emittedFrames == request.frameCount else { throw SeparationError.resamplingFailed }
            pending.append(.progress(.separating, fraction: 1))
            phase = .done
        } else {
            let share = 1 - Self.analysisShare
            let fraction = Self.analysisShare + share * Double(index + 1) / Double(plan.chunkCount)
            pending.append(.progress(.separating, fraction: fraction))
            phase = .separating(chunk: index + 1)
        }
        return pending.removeFirst()
    }

    /// Forgets input before `frame`; no later segment starts earlier.
    private func dropInput(before frame: Int) {
        guard let input else { return }
        let drop = min(max(0, frame - inputStart), inputCount)
        guard drop > 0 else { return }
        let keep = inputCount - drop
        for channel in 0..<2 {
            let base = input.channel(channel)
            memmove(base, base + drop, keep * MemoryLayout<Float>.stride)
        }
        inputStart += drop
        inputCount = keep
    }

    /// Reads, resamples and normalises until the input reaches `frame`.
    private func fillInput(through frame: Int) throws {
        guard let input else { throw SeparationError.resamplingFailed }
        var negativeOffset = Float(-level.offset)
        var scale = Float(level.scale)
        while inputStart + inputCount < frame {
            guard let block = try nextModelRateBlock() else {
                // Pass 2 produced fewer frames than pass 1 measured.
                throw SeparationError.inputChanged
            }
            let count = Int(block.frameLength)
            guard count > 0, let data = block.floatChannelData else { continue }
            guard inputCount + count <= input.capacity else { throw SeparationError.resamplingFailed }
            for channel in 0..<2 {
                let destination = input.channel(channel) + inputCount
                vDSP_vsadd(data[channel], 1, &negativeOffset, destination, 1, vDSP_Length(count))
                vDSP_vsdiv(destination, 1, &scale, destination, 1, vDSP_Length(count))
            }
            inputCount += count
        }
    }

    /// Adds one segment's de-normalised, gained, weighted stems to the ring.
    private func addToRing(_ chunk: SegmentPlan.Chunk, specOut: UnsafeBufferPointer<Float>,
                           waveOut: UnsafeBufferPointer<Float>) {
        guard let spectrogram, let stemScratch, let weightSums, let plan else { return }
        let length = config.segmentFrames
        let start = chunk.offset - outputBase   // always 0: the ring starts at the oldest unfinished frame
        let count = vDSP_Length(chunk.length)
        let gain = Double(request.outputGain)
        var multiplier = Float(level.scale * gain)
        var offset = Float(level.offset * gain)
        let scratch = UnsafeMutableBufferPointer(start: stemScratch.channel(0), count: 2 * length)

        plan.weights.withUnsafeBufferPointer { weights in
            guard let w = weights.baseAddress else { return }
            for (stem, source) in sourceIndex.enumerated() {
                spectrogram.inverse(specOut, stem: source, length: length, into: scratch)
                for channel in 0..<2 {
                    let y = stemScratch.channel(channel)
                    let used = y + chunk.trimLeft
                    let sum = accumulators[stem].channel(channel) + start
                    // Empty in a family without a waveform.
                    if let waves = waveOut.baseAddress {
                        let wave = waves + (source * 2 + channel) * length + chunk.trimLeft
                        vDSP_vadd(used, 1, wave, 1, used, 1, count)
                    }
                    vDSP_vsmsa(used, 1, &multiplier, &offset, used, 1, count)
                    vDSP_vma(used, 1, w, 1, sum, 1, sum, 1, count)
                }
            }
            let total = weightSums.channel(0) + start
            vDSP_vadd(w, 1, total, 1, total, 1, count)
        }
        outputLive = max(outputLive, start + chunk.length)
    }

    /// Divides out the finished frames `[outputBase, frame)`, sends each stem
    /// through its resampler, and slides the ring forward.
    private func finalise(through frame: Int) throws {
        guard let weightSums, let finalised else { throw SeparationError.resamplingFailed }
        let count = frame - outputBase
        guard count > 0 else { return }
        guard count <= Int(finalised.frameCapacity), count <= outputLive,
              let out = finalised.floatChannelData
        else { throw SeparationError.resamplingFailed }
        let total = weightSums.channel(0)
        for stem in stems.indices {
            for channel in 0..<2 {
                vDSP_vdiv(total, 1, accumulators[stem].channel(channel), 1, out[channel], 1, vDSP_Length(count))
            }
            finalised.frameLength = AVAudioFrameCount(count)
            let resampled: AVAudioPCMBuffer
            do {
                resampled = try outputResamplers[stem].process(finalised)
            } catch {
                throw SeparationError.resamplingFailed
            }
            append(resampled, toStem: stem)
        }
        let keep = outputLive - count
        func slide(_ base: UnsafeMutablePointer<Float>) {
            memmove(base, base + count, keep * MemoryLayout<Float>.stride)
            (base + keep).update(repeating: 0, count: count)
        }
        for accumulator in accumulators {
            slide(accumulator.channel(0))
            slide(accumulator.channel(1))
        }
        slide(total)
        outputBase = frame
        outputLive = keep
    }

    /// Drains every output resampler to exactly the mix's length.
    private func flush() throws {
        for stem in stems.indices {
            do {
                append(try outputResamplers[stem].finish(), toStem: stem)
            } catch {
                throw SeparationError.resamplingFailed
            }
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer, toStem stem: Int) {
        let count = Int(buffer.frameLength)
        guard count > 0, let data = buffer.floatChannelData else { return }
        for channel in 0..<2 {
            outputPending[stem][channel].append(contentsOf: UnsafeBufferPointer(start: data[channel], count: count))
        }
    }

    /// The frames every stem has ready, as one block; nil if there are none.
    /// The stems' resamplers are identical and fed identical lengths, so
    /// they normally emit the same counts; any difference waits here.
    private func takeBlock() throws -> StemBlock? {
        let count = outputPending.map { $0[0].count }.min() ?? 0
        guard count > 0 else { return nil }
        var samples: [StemKind: [[Float]]] = [:]
        for (index, stem) in stems.enumerated() {
            var channels: [[Float]] = []
            for channel in 0..<2 {
                if outputPending[index][channel].count == count {
                    // The usual case: hand the whole array over, no copy.
                    channels.append(outputPending[index][channel])
                    outputPending[index][channel] = []
                } else {
                    channels.append(Array(outputPending[index][channel].prefix(count)))
                    outputPending[index][channel].removeFirst(count)
                }
            }
            samples[stem] = channels
        }
        guard let block = StemBlock(startFrame: emittedFrames, sampleRate: request.sampleRate, samples: samples) else {
            throw SeparationError.resamplingFailed
        }
        emittedFrames += Int64(count)
        report.framesDelivered = emittedFrames
        return block
    }
}

// MARK: - Helpers

/// Hands the runner a test's prediction call as a nonisolated(nonsending)
/// function, so it runs where the runner calls it: on the engine's queue.
nonisolated final class PredictionForwarder {
    private let call: CoreMLSeparationEngine.PredictionCall

    init(call: @escaping CoreMLSeparationEngine.PredictionCall) {
        self.call = call
    }

    func forward(_ input: any MLFeatureProvider, _ options: MLPredictionOptions) async throws -> any MLFeatureProvider {
        try await call(input, options)
    }
}

/// Planar Float32 storage of fixed capacity, zeroed at allocation and freed
/// with its owner. Not `Sendable`: it belongs to one job.
nonisolated final class PlanarFloats {
    let channels: Int
    /// Frames per channel.
    let capacity: Int
    private let storage: UnsafeMutablePointer<Float>

    init(channels: Int, capacity: Int) {
        self.channels = channels
        self.capacity = capacity
        storage = .allocate(capacity: channels * capacity)
        storage.initialize(repeating: 0, count: channels * capacity)
    }

    deinit {
        storage.deallocate()
    }

    func channel(_ index: Int) -> UnsafeMutablePointer<Float> {
        storage + index * capacity
    }
}

//
//  EngineFixtures.swift
//  HomeRecTests
//
//  What the `CoreMLSeparationEngine` suites share: synthetic mixes written to
//  temporary WAV, FLAC and M4A files with the app's own encoders, an engine
//  built on a committed stand-in model, a probe that sees every model load and
//  release, a prediction call a test can hold open, and an in-memory,
//  whole-track re-statement of the separation chain to compare against.
//
//  The reference chain is written from Demucs's definitions (as the wave-1
//  review's NumPy check states them), not from the engine: whole track in
//  memory, no rings, no streaming, Double where precision matters, and the
//  stand-in's analytic oracle instead of Core ML. Only the STFT is shared
//  (`HTDemucsSpectrogram`), and that is checked against Demucs on its own.
//

import AVFoundation
import CoreML
import CryptoKit
import Foundation
import Testing
@testable import HomeRec

enum EngineFixtures {

    // MARK: - Mixes

    enum MixFormat: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case wav, flac, m4a
        var testDescription: String { rawValue }
    }

    /// Writes `frames` stereo frames of `signal(channel, frame)` through the
    /// app's encoder for `format` and returns the file. M4A always comes out at
    /// 44.1 kHz (AAC), whatever rate it is fed.
    static func writeMix(
        _ format: MixFormat,
        sampleRate: Double,
        frames: Int,
        in directory: URL,
        name: String = "mix",
        signal: (_ channel: Int, _ frame: Int) -> Float
    ) async throws -> URL {
        let url = directory.appendingPathComponent("\(name)-\(UUID().uuidString).\(format.rawValue)")
        let encoder: any AudioFileEncoder
        switch format {
        case .wav: encoder = WAVWriter()
        case .flac: encoder = FLACEncoder()
        case .m4a: encoder = M4AEncoder()
        }
        try encoder.createFile(at: url, sampleRate: sampleRate, channels: 2)
        let block = 16_384
        var start = 0
        while start < frames {
            let count = min(block, frames - start)
            let first = start
            let buffer = SampleBufferFixtures.makePCMBuffer(
                channels: 2, frames: count, sampleRate: sampleRate, interleaved: false
            ) { channel, frame in signal(channel, first + frame) }
            try encoder.writeBuffer(buffer)
            start += count
        }
        try await encoder.finalizeAndWaitForClose()
        return url
    }

    /// A request filled the way the job queue fills it: from
    /// `AVAudioFile(forReading:)` and the file's identity.
    static func request(for url: URL, outputGain: Float = 1) throws -> SeparationRequest {
        let file = try AVAudioFile(forReading: url)
        defer { file.close() }
        return SeparationRequest(
            mixURL: url,
            frameCount: file.length,
            sampleRate: file.processingFormat.sampleRate,
            channelCount: Int(file.processingFormat.channelCount),
            outputGain: outputGain,
            mixIdentity: FileIdentity(atPath: url.path)
        )
    }

    /// The decoded mix, `[channel][frame]`, as the engine reads it.
    static func readMix(_ url: URL) throws -> [[Float]] {
        let file = try AVAudioFile(forReading: url)
        defer { file.close() }
        let count = Int(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(max(count, 1))) else {
            throw CocoaError(.fileReadUnknown)
        }
        try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
        guard let data = buffer.floatChannelData, Int(buffer.frameLength) == count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (0..<2).map { Array(UnsafeBufferPointer(start: data[$0], count: count)) }
    }

    static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    /// Descriptors this process holds open on `url`'s file, found by asking
    /// the kernel for each descriptor's path.
    static func openDescriptors(on url: URL) -> Int {
        let name = url.lastPathComponent
        var count = 0
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for descriptor in 0..<getdtablesize() where fcntl(descriptor, F_GETPATH, &path) != -1 {
            if String(cString: path).hasSuffix("/" + name) { count += 1 }
        }
        return count
    }

    /// Makes a WAV written by `WAVWriter` longer by `frames` frames of silence
    /// in place: the same file (same identity), a different length.
    static func appendSilence(toWAV url: URL, frames: Int) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let added = frames * 4   // 16-bit stereo
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(count: added))
        func patch(at offset: UInt64) throws {
            try handle.seek(toOffset: offset)
            let bytes = try handle.read(upToCount: 4) ?? Data()
            let value = bytes.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
            var updated = (value + UInt32(added)).littleEndian
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: Data(bytes: &updated, count: 4))
        }
        try patch(at: 4)    // RIFF size
        try patch(at: 40)   // data size
    }

    // MARK: - Signals

    /// Zero-mean (to well below the measurement floor), band-limited, faded
    /// in and out over 4096 frames. Each stem gets `+ mean` back, so the stems
    /// only sum to the mix when the mix's mean is ~0; and the STFT framing
    /// attenuates a track's own first and last 1536 model frames (as Demucs
    /// does), which the fades keep out of the sum.
    static func musicLike(sampleRate: Double, frames: Int) -> (Int, Int) -> Float {
        { channel, frame in
            let t = Double(frame) / sampleRate
            let fade = min(1, Double(min(frame, frames - 1 - frame)) / 4096)
            let ramp = fade * fade * (3 - 2 * fade)
            let value = 0.3 * sin(2 * .pi * 220 * t + Double(channel))
                + 0.15 * sin(2 * .pi * 331.5 * t)
                + 0.08 * sin(2 * .pi * 1234 * t + 0.5 * Double(channel))
                + 0.04 * sin(2 * .pi * 4321 * t)
            return Float(ramp * value)
        }
    }

    /// The review's hard case: a 0.05 DC offset (so normalising before or
    /// after the padding, or adding the mean twice, shows), and a slowly
    /// changing level (so the `mixer` stand-in, whose gain follows each
    /// window's level, gives every segment a different answer and the
    /// transition weights matter).
    static func offsetAndSwelling(sampleRate: Double) -> (Int, Int) -> Float {
        var rng = StemFixtures.SplitMix64(state: 0xF4)
        let noise = (0..<8192).map { _ in rng.nextSigned() }
        return { channel, frame in
            let t = Double(frame) / sampleRate
            let level = 0.25 + 0.6 * abs(sin(2 * .pi * 0.35 * t))
            let tone = 0.3 * sin(2 * .pi * (channel == 0 ? 110 : 164.8) * t + Double(channel))
                + 0.12 * sin(2 * .pi * 880 * t)
            let hiss = 0.05 * Double(noise[(frame &* 7 &+ channel &* 4099) & 8191])
            return Float(0.05 + level * (tone + hiss))
        }
    }

    // MARK: - Engines

    static let model = SeparationModelID(id: "standin", version: "1.0.0")

    /// The contract of `standin-<name>`, parsed the way the installer will.
    static func contract(_ name: String) async throws -> StemModelContract {
        let model = try await MLModel.load(contentsOf: StemFixtures.compiledStandIn(name),
                                           configuration: CoreMLSegmentRunner.configuration(.cpuOnly))
        return try StemModelContract(validating: model.modelDescription)
    }

    static func engine(
        _ name: String,
        probe: ModelProbe = ModelProbe(),
        contract: StemModelContract? = nil,
        predictionCall: CoreMLSeparationEngine.PredictionCall? = nil
    ) async throws -> CoreMLSeparationEngine {
        let url = try await StemFixtures.compiledStandIn(name)
        let resolved: StemModelContract
        if let contract {
            resolved = contract
        } else {
            resolved = try await Self.contract(name)
        }
        return try CoreMLSeparationEngine(model: model, contract: resolved,
                                          loadModel: probe.loader(compiledModelAt: url),
                                          predictionCall: predictionCall)
    }

    // MARK: - Consuming

    struct Separation {
        var stems: [StemKind: [[Float]]] = [:]
        var progress: [SeparationEvent] = []
        var blocks = 0
        /// Index into `progress` of the first progress event after the last block.
        var progressAfterLastBlock = 0
        var frames: Int64 { stems.values.first?.first.map { Int64($0.count) } ?? 0 }
    }

    /// Reads a run to its end, checking every block's shape and position as
    /// it goes; cancels the run on any early exit, as every consumer must.
    static func collect(_ run: SeparationRun, engine: CoreMLSeparationEngine,
                        request: SeparationRequest, keepAudio: Bool = true) async throws -> Separation {
        var result = Separation()
        var nextFrame: Int64 = 0
        do {
            for try await event in run {
                switch event {
                case .block(let block):
                    #expect(block.startFrame == nextFrame, "blocks must be contiguous")
                    #expect(block.stems == Set(engine.stems))
                    #expect(block.channelCount == request.channelCount)
                    #expect(block.sampleRate == request.sampleRate)
                    nextFrame = block.endFrame
                    result.blocks += 1
                    result.progressAfterLastBlock = result.progress.count
                    if keepAudio {
                        for (stem, channels) in block.samples {
                            var current = result.stems[stem] ?? [[], []]
                            for channel in channels.indices { current[channel].append(contentsOf: channels[channel]) }
                            result.stems[stem] = current
                        }
                    }
                case .progress:
                    result.progress.append(event)
                }
            }
        } catch {
            await run.cancel()
            throw error
        }
        #expect(nextFrame == request.frameCount, "blocks must total the mix's length")
        return result
    }

    // MARK: - Measuring

    /// `10·log10(Σref² / Σ(test − ref)²)` over both channels; +∞ if equal.
    static func snrDB(reference: [[Double]], test: [[Float]]) -> Double {
        var signal = 0.0
        var noise = 0.0
        for channel in reference.indices {
            for (r, t) in zip(reference[channel], test[channel]) {
                signal += r * r
                noise += (Double(t) - r) * (Double(t) - r)
            }
        }
        return noise == 0 ? .infinity : 10 * log10(signal / noise)
    }

    static func sum(_ stems: [StemKind: [[Float]]]) -> [[Float]] {
        var total = [[Float]](repeating: [], count: 2)
        for channels in stems.values {
            for channel in 0..<2 {
                if total[channel].isEmpty {
                    total[channel] = channels[channel]
                } else {
                    for i in total[channel].indices { total[channel][i] += channels[channel][i] }
                }
            }
        }
        return total
    }

    static func double(_ channels: [[Float]]) -> [[Double]] {
        channels.map { $0.map(Double.init) }
    }

    /// This process's physical footprint, the figure Activity Monitor shows.
    static func physicalFootprint() -> Int64 {
        virtualMemory().map { Int64($0.phys_footprint) } ?? -1
    }

    /// The highest it has ever been, by the kernel's own account: a peak that
    /// falls between two readings of `physicalFootprint` counts too. It cannot
    /// be reset, so it covers all that the process did before.
    static func peakPhysicalFootprint() -> Int64 {
        virtualMemory()?.ledger_phys_footprint_peak ?? -1
    }

    private static func virtualMemory() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }

    // MARK: - The reference chain

    /// The separation of `mix` (already at the model rate) by the stand-in
    /// `name`, computed whole-track: statistics, normalisation before padding,
    /// centred windows of real samples, STFT of the same window, the analytic
    /// model, `inverse + wave`, transition-weighted overlap-add, one division,
    /// then `· s + m` and the gain. Stems keyed by the contract's source names.
    static func referenceSeparation(mix: [[Float]], model name: String, contract: StemModelContract,
                                    outputGain: Double = 1) throws -> [StemKind: [[Double]]] {
        let geometry = contract.geometry
        let total = mix[0].count
        let length = geometry.segmentFrames
        let sources = contract.sources.count

        let mono = (0..<total).map { (Double(mix[0][$0]) + Double(mix[1][$0])) / 2 }
        let mean = mono.reduce(0, +) / Double(total)
        let variance = mono.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(total - 1)
        let scale = variance.squareRoot() + 1e-8
        let normalised = mix.map { channel in channel.map { Float((Double($0) - mean) / scale) } }

        let stride = Int((1 - geometry.overlap) * Double(length))
        let half = length / 2
        let weights = (0..<length).map { Double($0 < half ? $0 + 1 : length - $0) / Double(length - half) }

        var accumulated = [[[Double]]](repeating: [[Double]](repeating: [Double](repeating: 0, count: total), count: 2),
                                       count: sources)
        var weightSum = [Double](repeating: 0, count: total)
        let spectrogram = try HTDemucsSpectrogram(config: CoreMLSeparationEngine.spectrogramConfig(for: geometry))
        let cacCount = spectrogram.cacCount(forLength: length)

        var offset = 0
        while offset < total {
            let valid = min(length, total - offset)
            let delta = length - valid
            let windowStart = offset - delta / 2
            var window = [Float](repeating: 0, count: 2 * length)
            for channel in 0..<2 {
                for i in 0..<length {
                    let frame = windowStart + i
                    if frame >= 0 && frame < total { window[channel * length + i] = normalised[channel][frame] }
                }
            }
            var spec = [Float](repeating: 0, count: cacCount)
            window.withUnsafeBufferPointer { input in
                spec.withUnsafeMutableBufferPointer { spectrogram.forward(input, length: length, into: $0) }
            }
            let oracle = StemFixtures.reference(name, mix: window, spec: spec)
            let specOut = oracle.specOut.map(Float.init)
            for source in 0..<sources {
                var branch = [Float](repeating: 0, count: 2 * length)
                specOut.withUnsafeBufferPointer { cac in
                    branch.withUnsafeMutableBufferPointer {
                        spectrogram.inverse(cac, stem: source, length: length, into: $0)
                    }
                }
                for channel in 0..<2 {
                    for i in 0..<valid {
                        let index = channel * length + delta / 2 + i
                        let y = Double(branch[index]) + oracle.waveOut[source * 2 * length + index]
                        accumulated[source][channel][offset + i] += weights[i] * y
                    }
                }
            }
            for i in 0..<valid { weightSum[offset + i] += weights[i] }
            offset += stride
        }

        var result: [StemKind: [[Double]]] = [:]
        for (source, stem) in contract.sources.enumerated() {
            result[stem] = (0..<2).map { channel in
                (0..<total).map { (accumulated[source][channel][$0] / weightSum[$0] * scale + mean) * outputGain }
            }
        }
        return result
    }
}

// MARK: - Probes

/// Counts model loads and sees each loaded model deallocate, without holding
/// a reference that would keep it alive.
final class ModelProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var loadCount = 0
    private var releaseCount = 0
    /// When set, a load waits here (after loading, before returning) until `releaseLoad()`.
    private var holdsLoad: Bool
    private var loadWaiter: CheckedContinuation<Void, Never>?

    init(holdingLoad: Bool = false) {
        holdsLoad = holdingLoad
    }

    var isLoadHeld: Bool { lock.withLock { loadWaiter != nil } }

    func releaseLoad() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            holdsLoad = false
            defer { loadWaiter = nil }
            return loadWaiter
        }
        waiter?.resume()
    }

    private func waitIfHeld() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                guard holdsLoad else { return true }
                loadWaiter = waiter
                return false
            }
            if resumeNow { waiter.resume() }
        }
    }

    var loads: Int { lock.withLock { loadCount } }
    /// Loaded models not yet deallocated.
    var modelsAlive: Int { lock.withLock { loadCount - releaseCount } }

    func loader(compiledModelAt url: URL) -> CoreMLSeparationEngine.ModelLoader {
        let base = CoreMLSeparationEngine.loader(compiledModelAt: url, computeUnits: .cpuOnly)
        let loader: CoreMLSeparationEngine.ModelLoader = {
            let model = try await base()
            self.loaded()
            await self.waitIfHeld()
            objc_setAssociatedObject(model, &ModelProbe.watcherKey, Watcher { [weak self] in self?.released() },
                                     .OBJC_ASSOCIATION_RETAIN)
            return model
        }
        return loader
    }

    private func loaded() {
        lock.withLock { loadCount += 1 }
    }

    private func released() {
        lock.withLock { releaseCount += 1 }
    }

    nonisolated(unsafe) private static var watcherKey: UInt8 = 0

    /// Released together with the object it is attached to.
    private final class Watcher {
        let onRelease: () -> Void
        init(_ onRelease: @escaping () -> Void) { self.onRelease = onRelease }
        deinit { onRelease() }
    }
}

/// A prediction call that answers like Core ML (with the output backings it
/// was given, untouched) and can be held open at one segment.
final class PredictionHold: @unchecked Sendable {
    private let lock = NSLock()
    private let holdAt: Int?
    private let failAt: Int?
    private var callCount = 0
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var queueLabels: [String] = []
    private var qosClasses: [qos_class_t] = []
    private var mainThread = false

    init(holdAt: Int? = nil, failAt: Int? = nil) {
        self.holdAt = holdAt
        self.failAt = failAt
    }

    var calls: Int { lock.withLock { callCount } }
    var isHolding: Bool { lock.withLock { continuation != nil } }
    /// The dispatch queue label of every call, in order.
    var labels: [String] { lock.withLock { queueLabels } }
    var qos: [qos_class_t] { lock.withLock { qosClasses } }
    var calledOnMainThread: Bool { lock.withLock { mainThread } }

    var call: CoreMLSeparationEngine.PredictionCall {
        let call: CoreMLSeparationEngine.PredictionCall = { _, options in try await self.predict(options) }
        return call
    }

    func release() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume()
    }

    private struct InjectedFailure: Error {}

    private func predict(_ options: MLPredictionOptions) async throws -> any MLFeatureProvider {
        let label = String(cString: __dispatch_queue_get_label(nil))
        let qos = qos_class_self()
        let isMain = pthread_main_np() != 0
        let index = lock.withLock { () -> Int in
            callCount += 1
            queueLabels.append(label)
            qosClasses.append(qos)
            mainThread = mainThread || isMain
            return callCount - 1
        }
        if index == holdAt {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if released { return true }
                    continuation = waiter
                    return false
                }
                if resumeNow { waiter.resume() }
            }
        }
        if index == failAt { throw InjectedFailure() }
        return try MLDictionaryFeatureProvider(dictionary: options.outputBackings)
    }
}

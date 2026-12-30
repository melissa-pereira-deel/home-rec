//
//  Pipeline.swift
//  StemsSpike
//
//  A whole synthetic track through the model, as the engine (f4) will run it:
//  pass 1 for whole-track statistics, then per segment: window, normalise,
//  STFT, predict, iSTFT of each source plus the time branch, centre-trim,
//  weighted overlap-add, and emit the finalised frames de-normalised. The
//  stems are not written anywhere; each emitted block is only inspected for
//  clipping and then dropped, so memory stays flat however long the track is.
//
//  This is not parity-checked against Demucs (that is f4's job). It exists to
//  time the network inside a realistic duty cycle, to measure footprint over
//  5 and 60 minutes, and to count clipping in the separated stems.
//
//  Time accounting, so RTF is honest:
//    · predict  = Core ML prediction calls only        → RTF_net
//    · overhead = window fill + normalise, STFT, iSTFT, overlap-add, emit
//    · RTF_total = (predict + overhead) / audio duration
//    · synthesis (rendering the synthetic music) is excluded from every RTF:
//      the app reads a file instead, which a5/f4 measure.
//

import Accelerate
import Foundation

struct PipelineOptions: Codable, Sendable {
    var minutes: Double
    var master: SyntheticMusic.Master
    var units: Units
    var useBackings: Bool
    var drainPools: Bool
    var windowMinutes: Double
    /// Megabytes deliberately allocated, touched and kept per segment: the slope metric's own control.
    var leakMBPerSegment: Double
    /// Replaces the overlap in the model's metadata.
    var overlap: Double?
    /// Replaces the whole-track level in the model's metadata.
    var targetRMSDBFS: Double?
}

struct StemClip: Codable, Sendable {
    var stem: String
    var peakDBFS: Double
    var samplesOverFullScale: Int
    var fractionOverFullScale: Double
}

struct ClipReport: Codable, Sendable {
    var stems: [StemClip]
    var segments: Int
    var segmentsWithAClippedStem: Int
    /// The gain that would keep every stem at or below full scale (≤ 1).
    var outputGainToAvoidClipping: Double
}

struct WindowStat: Codable, Sendable {
    var startMinute: Double
    var endMinute: Double
    var predictions: Int
    var rtfNet: Double
    var rtfTotal: Double
    var predictP50: Double
    var predictP99: Double
    var predictMax: Double
    var thermalAtEnd: String
}

struct PipelineResult: Codable, Sendable {
    var options: PipelineOptions
    var geometry: ModelGeometry
    var conditionsBefore: Conditions
    var conditionsAfter: Conditions
    var modelLoadSeconds: Double
    var firstPredictionSeconds: Double
    var frames: Int
    var audioSeconds: Double
    var chunks: Int
    var synthesisSeconds: Double
    var predictSeconds: Double
    var overheadSeconds: Double
    var wallSecondsExcludingSynthesis: Double
    var rtfNet: Double
    var rtfOverhead: Double
    var rtfTotal: Double
    /// The same three over the second half of the audio (G5 reads the last 30 of 60 minutes).
    var rtfNetSecondHalf: Double
    var rtfTotalSecondHalf: Double
    var predictLatency: Distribution?
    var windows: [WindowStat]
    var clip: ClipReport
    var mixPeakDBFS: Double
    var mixRMSDBFS: Double
    var footprint: FootprintSummary
    var outputCopyCount: Int
}

/// Renders the synthetic track through a small cache of stride-sized pages, so
/// the overlapping part of consecutive windows is synthesised once.
nonisolated final class TrackSource {
    let music: SyntheticMusic
    let track: LoadedTrack?
    let totalFrames: Int
    private let pageSize: Int
    private var pages: [Int: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>)] = [:]
    private(set) var synthesisSeconds = 0.0

    init(music: SyntheticMusic, track: LoadedTrack?, totalFrames: Int, pageSize: Int) {
        self.music = music
        self.track = track
        self.totalFrames = totalFrames
        self.pageSize = pageSize
    }

    deinit {
        for (l, r) in pages.values { l.deallocate(); r.deallocate() }
    }

    /// Copies frames `[start, start + count)` (inside the track) into two planar runs.
    func read(start: Int, count: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        var position = start
        while position < start + count {
            let index = position / pageSize
            let page = self.page(index)
            let offset = position - index * pageSize
            let n = min(pageSize - offset, start + count - position)
            (left + (position - start)).update(from: page.0 + offset, count: n)
            (right + (position - start)).update(from: page.1 + offset, count: n)
            position += n
        }
    }

    private func page(_ index: Int) -> (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) {
        if let cached = pages[index] { return cached }
        if pages.count >= 3, let oldest = pages.keys.min() {
            let (l, r) = pages.removeValue(forKey: oldest)!
            l.deallocate(); r.deallocate()
        }
        let l = UnsafeMutablePointer<Float>.allocate(capacity: pageSize)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: pageSize)
        let start = index * pageSize
        let n = max(0, min(pageSize, totalFrames - start))
        l.initialize(repeating: 0, count: pageSize)
        r.initialize(repeating: 0, count: pageSize)
        let t0 = monotonicSeconds()
        if let track {
            track.left.withUnsafeBufferPointer { l.update(from: $0.baseAddress! + start, count: n) }
            track.right.withUnsafeBufferPointer { r.update(from: $0.baseAddress! + start, count: n) }
        } else {
            music.render(start: start, count: n, left: l, right: r)
        }
        synthesisSeconds += monotonicSeconds() - t0
        pages[index] = (l, r)
        return (l, r)
    }
}

/// Fills a model's inputs with one window of synthetic music, normalised by the
/// window's own statistics (fine for timing and determinism, where only
/// realistic magnitudes matter), and its STFT.
final class SegmentInputMaker {
    let spectrogram: any SegmentSpectrogram
    let normalises: Bool
    let music: SyntheticMusic

    init(_ geometry: ModelGeometry, master: SyntheticMusic.Master = .normal) throws {
        spectrogram = try geometry.makeSpectrogram()
        normalises = geometry.normalisesTrack
        music = SyntheticMusic(master: master)
    }

    func fill(_ model: SegmentModel, trackOffset: Int) {
        let n = model.segmentFrames
        music.render(start: trackOffset, count: n, left: model.mix, right: model.mix + n)
        defer {
            spectrogram.forward(UnsafeBufferPointer(start: model.mix, count: 2 * n), length: n,
                                into: UnsafeMutableBufferPointer(start: model.spec, count: model.specCount))
        }
        guard normalises else { return }
        var mean = 0.0
        for i in 0..<n { mean += Double(model.mix[i] + model.mix[n + i]) / 2 }
        mean /= Double(n)
        var m2 = 0.0
        for i in 0..<n {
            let d = Double(model.mix[i] + model.mix[n + i]) / 2 - mean
            m2 += d * d
        }
        let scale = (m2 / Double(n - 1)).squareRoot() + 1e-8
        var negMean = Float(-mean)
        var inverse = Float(1 / scale)
        vDSP_vsadd(model.mix, 1, &negMean, model.mix, 1, vDSP_Length(2 * n))
        vDSP_vsmul(model.mix, 1, &inverse, model.mix, 1, vDSP_Length(2 * n))
    }
}

/// A decoded file, for separating real input instead of the synthetic track.
struct LoadedTrack {
    var left: [Float]
    var right: [Float]
}

/// Receives finished frames in order: stem, channel, samples.
typealias StemSink = (Int, Int, UnsafeBufferPointer<Float>) throws -> Void

/// Runs one whole track. Called in a child process so the footprint ledger is this run's alone.
func runPipeline(compiledModel: URL, options: PipelineOptions, track: LoadedTrack? = nil, sink: StemSink? = nil,
                 log: (String) -> Void) async throws -> PipelineResult {
    let sampler = FootprintSampler()
    let baseline = readFootprint()?.current ?? 0
    let conditionsBefore = Conditions.read()
    let sr = Double(SyntheticMusic.sampleRate)
    let total = track?.left.count ?? Int(options.minutes * 60 * sr)
    let names = ["drums", "bass", "other", "vocals"]

    let loadStart = monotonicSeconds()
    let model = try await SegmentModel.load(compiledAt: compiledModel, units: options.units,
                                            useBackings: options.useBackings, drainPools: options.drainPools)
    let modelLoadSeconds = monotonicSeconds() - loadStart
    var geometry = model.geometry
    if let overlap = options.overlap { geometry.overlap = overlap }
    if let target = options.targetRMSDBFS { geometry.targetRMSDBFS = target }
    let plan = SegmentPlan(totalFrames: total, segmentLength: geometry.segmentFrames, overlap: geometry.overlap)
    let length = geometry.segmentFrames
    let stride = plan.stride
    let spectrogram = try geometry.makeSpectrogram()
    let music = SyntheticMusic(master: options.master)

    // Pass 1: whole-track statistics of the mono mix (as `separate.py`), plus mix peak and RMS.
    let statsSource = TrackSource(music: music, track: track, totalFrames: total, pageSize: stride)
    var count = 0.0, mean = 0.0, m2 = 0.0, sumSquares = 0.0
    var peak: Float = 0
    var musicLevel = MusicLevel()
    do {
        let block = 65_536
        let l = UnsafeMutablePointer<Float>.allocate(capacity: block)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { l.deallocate(); r.deallocate() }
        var position = 0
        while position < total {
            let n = min(block, total - position)
            statsSource.read(start: position, count: n, left: l, right: r)
            musicLevel.accumulate(left: l, right: r, count: n)
            var blockMean = 0.0
            for i in 0..<n { blockMean += Double(l[i] + r[i]) / 2 }
            blockMean /= Double(n)
            var blockM2 = 0.0
            for i in 0..<n {
                let d = Double(l[i] + r[i]) / 2 - blockMean
                blockM2 += d * d
                sumSquares += Double(l[i]) * Double(l[i]) + Double(r[i]) * Double(r[i])
                peak = max(peak, abs(l[i]), abs(r[i]))
            }
            // Chan et al. merge of (count, mean, m2).
            let nb = Double(n)
            let delta = blockMean - mean
            let merged = count + nb
            mean += delta * nb / merged
            m2 += blockM2 + delta * delta * count * nb / merged
            count = merged
            position += n
        }
    }
    let std = (m2 / max(1, count - 1)).squareRoot()
    // The network sees (x − mean) / scale; both are undone on the stems.
    var scale: Float = geometry.normalisesTrack ? Float(std + 1e-8) : 1
    let rms = (sumSquares / Double(2 * max(1, total))).squareRoot()
    // The app's rule, unless a level was asked for: the measuring scripts set theirs against the whole track.
    let levelRMS = options.targetRMSDBFS == nil
        ? MusicLevel.levelRMS(wholeTrack: rms, music: musicLevel.rootMeanSquare) : rms
    if let target = geometry.targetRMSDBFS, rms > 0 { scale = Float(levelRMS / pow(10, target / 20)) }
    let trackMean = geometry.normalisesTrack ? Float(mean) : 0
    log("pass 1 done: \(fmt(options.minutes, 0)) min, mix peak \(fmt(20 * log10(Double(peak)), 2)) dBFS")

    // Pass 2.
    let source = TrackSource(music: music, track: track, totalFrames: total, pageSize: stride)
    let accCapacity = length + stride
    let sources = SegmentModel.sources
    let channels = SegmentModel.channels
    let acc = UnsafeMutablePointer<Float>.allocate(capacity: sources * channels * accCapacity)
    acc.initialize(repeating: 0, count: sources * channels * accCapacity)
    let weightSum = UnsafeMutablePointer<Float>.allocate(capacity: accCapacity)
    weightSum.initialize(repeating: 0, count: accCapacity)
    let stemScratch = UnsafeMutablePointer<Float>.allocate(capacity: channels * length)
    let emitScratch = UnsafeMutablePointer<Float>.allocate(capacity: accCapacity)
    defer {
        acc.deallocate(); weightSum.deallocate(); stemScratch.deallocate(); emitScratch.deallocate()
    }
    let weights = plan.weights

    var predictSeconds = 0.0, overheadSeconds = 0.0
    var latencies: [Double] = []
    var stemPeaks = [Float](repeating: 0, count: sources)
    var stemOver = [Int](repeating: 0, count: sources)
    var segmentsWithClip = 0
    var windows: [WindowStat] = []
    var windowPredict = 0.0, windowOverhead = 0.0, windowAudio = 0.0
    var windowLatencies: [Double] = []
    var windowStart = 0.0
    var halfPredict = 0.0, halfOverhead = 0.0, halfAudio = 0.0
    var firstPrediction = 0.0
    let windowFrames = options.windowMinutes * 60 * sr
    var leaked: [UnsafeMutableRawPointer] = []
    defer { for block in leaked { block.deallocate() } }
    let wallStart = monotonicSeconds()
    let synthesisAtStart = source.synthesisSeconds

    for k in 0..<plan.chunkCount {
        let chunk = plan.chunk(k)
        // Window: zeros outside the track, normalised real samples inside.
        let t0 = monotonicSeconds()
        let synthBefore = source.synthesisSeconds
        model.mix.update(repeating: 0, count: model.mixCount)
        source.read(start: chunk.sourceRange.lowerBound, count: chunk.sourceRange.count,
                    left: model.mix + chunk.padLeft, right: model.mix + length + chunk.padLeft)
        for c in 0..<channels {
            let base = model.mix + c * length + chunk.padLeft
            var negMean = -trackMean
            var inverse = 1 / scale
            vDSP_vsadd(base, 1, &negMean, base, 1, vDSP_Length(chunk.sourceRange.count))
            vDSP_vsmul(base, 1, &inverse, base, 1, vDSP_Length(chunk.sourceRange.count))
        }
        spectrogram.forward(UnsafeBufferPointer(start: model.mix, count: model.mixCount), length: length,
                            into: UnsafeMutableBufferPointer(start: model.spec, count: model.specCount))
        let synthInChunk = source.synthesisSeconds - synthBefore
        let t1 = monotonicSeconds()

        let latency = try await model.predict()
        if k == 0 { firstPrediction = latency }

        // Post: per source iSTFT + time branch, trim, weight, accumulate.
        let t2 = monotonicSeconds()
        let specOut = UnsafeBufferPointer(start: UnsafePointer(model.specOut), count: model.specOutCount)
        for s in 0..<sources {
            spectrogram.inverse(specOut, stem: s, length: length,
                                into: UnsafeMutableBufferPointer(start: stemScratch, count: channels * length))
            if let wave = model.waveOut {
                vDSP_vadd(stemScratch, 1, wave + s * channels * length, 1, stemScratch, 1, vDSP_Length(channels * length))
            }
            for c in 0..<channels {
                let trimmed = stemScratch + c * length + chunk.trimLeft
                let target = acc + (s * channels + c) * accCapacity
                weights.withUnsafeBufferPointer { w in
                    vDSP_vma(trimmed, 1, w.baseAddress!, 1, target, 1, target, 1, vDSP_Length(chunk.length))
                }
            }
        }
        weights.withUnsafeBufferPointer { w in
            vDSP_vadd(weightSum, 1, w.baseAddress!, 1, weightSum, 1, vDSP_Length(chunk.length))
        }

        // Emit the frames no later chunk touches: de-normalise and count clipping.
        let emitCount = plan.finalisedThrough(afterChunk: k) - chunk.offset
        var clippedHere = false
        for s in 0..<sources {
            for c in 0..<channels {
                let target = acc + (s * channels + c) * accCapacity
                vDSP_vdiv(weightSum, 1, target, 1, emitScratch, 1, vDSP_Length(emitCount))
                var gain = scale
                var offset = trackMean
                vDSP_vsmsa(emitScratch, 1, &gain, &offset, emitScratch, 1, vDSP_Length(emitCount))
                try sink?(s, c, UnsafeBufferPointer(start: UnsafePointer(emitScratch), count: emitCount))
                var peakHere: Float = 0
                vDSP_maxmgv(emitScratch, 1, &peakHere, vDSP_Length(emitCount))
                stemPeaks[s] = max(stemPeaks[s], peakHere)
                if peakHere > 1 {
                    var low: Float = -1, high: Float = 1
                    var lowCount: vDSP_Length = 0, highCount: vDSP_Length = 0
                    vDSP_vclipc(emitScratch, 1, &low, &high, emitScratch, 1, vDSP_Length(emitCount), &lowCount, &highCount)
                    stemOver[s] += Int(lowCount + highCount)
                    clippedHere = true
                }
            }
        }
        if clippedHere { segmentsWithClip += 1 }
        if k + 1 < plan.chunkCount {
            for row in 0..<(sources * channels) {
                let target = acc + row * accCapacity
                target.update(from: target + stride, count: accCapacity - stride)
                (target + accCapacity - stride).update(repeating: 0, count: stride)
            }
            weightSum.update(from: weightSum + stride, count: accCapacity - stride)
            (weightSum + accCapacity - stride).update(repeating: 0, count: stride)
        }
        if options.leakMBPerSegment > 0 {
            let bytes = Int(options.leakMBPerSegment * 1_048_576)
            let block = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16384)
            block.initializeMemory(as: UInt8.self, repeating: 0xA5, count: bytes)
            leaked.append(block)
        }
        let t3 = monotonicSeconds()

        let overhead = (t1 - t0 - synthInChunk) + (t3 - t2)
        predictSeconds += latency
        overheadSeconds += overhead
        latencies.append(latency)
        let audio = Double(emitCount) / sr
        let doneSeconds = Double(chunk.offset + emitCount) / sr
        sampler.setProgress(audioSeconds: doneSeconds)
        if Double(chunk.offset) >= Double(total) / 2 {
            halfPredict += latency; halfOverhead += overhead; halfAudio += audio
        }
        windowPredict += latency; windowOverhead += overhead; windowAudio += audio
        windowLatencies.append(latency)
        let windowEnded = Double(chunk.offset + emitCount) >= windowStart + windowFrames || k + 1 == plan.chunkCount
        if windowEnded, let d = Distribution(windowLatencies) {
            windows.append(WindowStat(
                startMinute: windowStart / sr / 60, endMinute: doneSeconds / 60, predictions: d.count,
                rtfNet: windowPredict / windowAudio, rtfTotal: (windowPredict + windowOverhead) / windowAudio,
                predictP50: d.p50, predictP99: d.p99, predictMax: d.max,
                thermalAtEnd: thermalName(ProcessInfo.processInfo.thermalState)))
            log(String(format: "  %5.1f–%5.1f min: RTF_net %.4f, RTF_total %.4f, p50 %.0f ms, thermal %@",
                       windowStart / sr / 60, doneSeconds / 60, windowPredict / windowAudio,
                       (windowPredict + windowOverhead) / windowAudio, d.p50 * 1000, windows.last!.thermalAtEnd))
            windowStart = Double(chunk.offset + emitCount)
            windowPredict = 0; windowOverhead = 0; windowAudio = 0; windowLatencies = []
        }
    }
    let wall = monotonicSeconds() - wallStart - (source.synthesisSeconds - synthesisAtStart)
    let audioSeconds = Double(total) / sr
    let samples = sampler.stop()
    let ledger = readFootprint()?.lifetimePeak ?? 0
    let perStemSamples = Double(total * channels)
    let maxPeak = Double(stemPeaks.max() ?? 0)
    return PipelineResult(
        options: options,
        geometry: geometry,
        conditionsBefore: conditionsBefore,
        conditionsAfter: Conditions.read(),
        modelLoadSeconds: modelLoadSeconds,
        firstPredictionSeconds: firstPrediction,
        frames: total,
        audioSeconds: audioSeconds,
        chunks: plan.chunkCount,
        synthesisSeconds: statsSource.synthesisSeconds + source.synthesisSeconds,
        predictSeconds: predictSeconds,
        overheadSeconds: overheadSeconds,
        wallSecondsExcludingSynthesis: wall,
        rtfNet: predictSeconds / audioSeconds,
        rtfOverhead: overheadSeconds / audioSeconds,
        rtfTotal: (predictSeconds + overheadSeconds) / audioSeconds,
        rtfNetSecondHalf: halfAudio > 0 ? halfPredict / halfAudio : 0,
        rtfTotalSecondHalf: halfAudio > 0 ? (halfPredict + halfOverhead) / halfAudio : 0,
        predictLatency: Distribution(latencies),
        windows: windows,
        clip: ClipReport(
            stems: (0..<sources).map { s in
                StemClip(stem: names[s], peakDBFS: 20 * log10(Double(stemPeaks[s])),
                         samplesOverFullScale: stemOver[s],
                         fractionOverFullScale: Double(stemOver[s]) / perStemSamples)
            },
            segments: plan.chunkCount,
            segmentsWithAClippedStem: segmentsWithClip,
            outputGainToAvoidClipping: maxPeak > 1 ? 1 / maxPeak : 1),
        mixPeakDBFS: 20 * log10(Double(peak)),
        mixRMSDBFS: 10 * log10(sumSquares / (2 * Double(total))),
        footprint: FootprintSummary(samples: samples, ledgerPeak: ledger, baseline: baseline, warmupAudioMinutes: 2),
        outputCopyCount: model.outputCopyCount
    )
}

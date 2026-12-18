//
//  Measurements.swift
//  StemsSpike
//
//  The in-process measurements: warm latency, the thermally soaked latency
//  (R-PAUSE), cancellation of an async prediction, determinism, and GPU vs
//  CPU agreement. Each works on a loaded `SegmentModel` with realistic inputs
//  from `SegmentInputMaker`.
//

import Foundation

// MARK: - Inputs held ready

/// A few prepared input sets, so latency loops copy inputs in (a few ms, not
/// timed) instead of synthesising and transforming each one.
final class PreparedInputs {
    private var sets: [(mix: [Float], spec: [Float])] = []

    init(model: SegmentModel, maker: SegmentInputMaker, count: Int) {
        for i in 0..<count {
            maker.fill(model, trackOffset: 1_000_000 + i * 7_000_003)
            sets.append((Array(UnsafeBufferPointer(start: model.mix, count: SegmentModel.mixCount)),
                         Array(UnsafeBufferPointer(start: model.spec, count: SegmentModel.specCount))))
        }
    }

    func load(_ index: Int, into model: SegmentModel) {
        let set = sets[index % sets.count]
        set.mix.withUnsafeBufferPointer { model.mix.update(from: $0.baseAddress!, count: $0.count) }
        set.spec.withUnsafeBufferPointer { model.spec.update(from: $0.baseAddress!, count: $0.count) }
    }
}

// MARK: - Warm latency

struct LatencyResult: Codable, Sendable {
    var units: Units
    var warmupDiscarded: Int
    var latency: Distribution?
    /// Per prediction, seconds, in order.
    var samples: [Double]
    var thermalBefore: String
    var thermalAfter: String
}

func measureWarmLatency(model: SegmentModel, inputs: PreparedInputs, warmup: Int, count: Int) async throws -> LatencyResult {
    let before = thermalName(ProcessInfo.processInfo.thermalState)
    for i in 0..<warmup {
        inputs.load(i, into: model)
        try await model.predict()
    }
    var samples: [Double] = []
    for i in 0..<count {
        inputs.load(i, into: model)
        samples.append(try await model.predict())
    }
    return LatencyResult(units: model.units, warmupDiscarded: warmup, latency: Distribution(samples), samples: samples,
                         thermalBefore: before, thermalAfter: thermalName(ProcessInfo.processInfo.thermalState))
}

// MARK: - Sustained (thermally soaked)

struct SoakMinute: Codable, Sendable {
    var minute: Int
    var predictions: Int
    var median: Double
    var p99: Double
    var thermal: String
}

struct SoakResult: Codable, Sendable {
    var units: Units
    var requestedMinutes: Double
    var elapsedSeconds: Double
    var predictions: Int
    var minutes: [SoakMinute]
    /// First whole minute from which every minute's median stays within ±3 % of the last three minutes' median.
    var soakedFromMinute: Int?
    /// True when that stable stretch lasts ≥ 3 minutes and the run lasted ≥ 5.
    var soaked: Bool
    /// Latencies after `soakedFromMinute` (or the second half if never stable): the R-PAUSE figure.
    var sustained: Distribution?
    var sustainedRTFNet: Double?
    var firstMinuteMedian: Double?
    var thermalStates: [String: Int]
    /// Per prediction: seconds since start and latency.
    var trace: [[Double]]
}

func measureSoak(model: SegmentModel, inputs: PreparedInputs, minutes: Double, log: (String) -> Void) async throws -> SoakResult {
    let start = monotonicSeconds()
    var trace: [[Double]] = []
    var thermals: [String] = []
    var i = 0
    var lastLog = start
    while monotonicSeconds() - start < minutes * 60 {
        inputs.load(i, into: model)
        let latency = try await model.predict()
        trace.append([monotonicSeconds() - start, latency])
        thermals.append(thermalName(ProcessInfo.processInfo.thermalState))
        i += 1
        if monotonicSeconds() - lastLog >= 60 {
            lastLog = monotonicSeconds()
            let recent = trace.suffix(50).map { $0[1] }
            log(String(format: "  soak %4.1f min: %d predictions, recent median %.0f ms, thermal %@",
                       (lastLog - start) / 60, i, (median(recent) ?? 0) * 1000, thermals.last!))
        }
    }
    let elapsed = monotonicSeconds() - start
    var perMinute: [SoakMinute] = []
    let wholeMinutes = Int(elapsed / 60)
    for m in 0..<wholeMinutes {
        let indices = trace.indices.filter { Int(trace[$0][0] / 60) == m }
        guard let d = Distribution(indices.map { trace[$0][1] }) else { continue }
        perMinute.append(SoakMinute(minute: m, predictions: d.count, median: d.p50, p99: d.p99,
                                    thermal: thermals[indices.last!]))
    }
    var soakedFrom: Int?
    if perMinute.count >= 3, let reference = median(perMinute.suffix(3).map(\.median)) {
        for candidate in perMinute.indices {
            if perMinute[candidate...].allSatisfy({ abs($0.median / reference - 1) <= 0.03 }) {
                soakedFrom = perMinute[candidate].minute
                break
            }
        }
    }
    let soaked = soakedFrom.map { wholeMinutes - $0 >= 3 } == true && elapsed >= 5 * 60
    let fromSeconds = Double(soakedFrom ?? 0) * 60
    let sustainedSamples = soakedFrom != nil
        ? trace.filter { $0[0] >= fromSeconds }.map { $0[1] }
        : trace.suffix(trace.count / 2).map { $0[1] }
    let sustained = Distribution(sustainedSamples)
    let strideSeconds = Double(SpectrogramConfig.htdemucs.stride) / Double(SyntheticMusic.sampleRate)
    return SoakResult(
        units: model.units, requestedMinutes: minutes, elapsedSeconds: elapsed, predictions: trace.count,
        minutes: perMinute, soakedFromMinute: soakedFrom, soaked: soaked, sustained: sustained,
        sustainedRTFNet: sustained.map { $0.p50 / strideSeconds },
        firstMinuteMedian: perMinute.first?.median,
        thermalStates: Dictionary(thermals.map { ($0, 1) }, uniquingKeysWith: +),
        trace: trace)
}

// MARK: - Cancellation

struct CancelTrial: Codable, Sendable {
    /// From the moment the task called Core ML to cancel(); 0 when cancelled before the call.
    var offsetSeconds: Double
    /// From cancel() to the task returning.
    var returnAfterCancel: Double
    /// From the call to the task returning.
    var totalSeconds: Double
    /// "completed", "CancellationError" or the error's domain and code.
    var outcome: String
    /// The prediction had already returned when cancel() ran (the wait overshot); excluded from the verdict.
    var finishedBeforeCancel: Bool
    /// What the call would still have needed: the uncancelled median minus `offsetSeconds`.
    var remainingIfUncancelled: Double
    /// The next, uncancelled prediction's latency: inflated if the cancelled one kept the GPU busy.
    var followUpLatency: Double
}

struct CancelRow: Codable, Sendable {
    var offsetFraction: Double
    var targetOffsetSeconds: Double
    var trials: [CancelTrial]
    /// Counted over the trials cancelled while the call was still running.
    var judged: Int
    var threwCancellation: Int
    var completedAnyway: Int
    var otherErrors: Int
    var finishedBeforeCancel: Int
    var returnAfterCancel: Distribution?
    var followUp: Distribution?
    var expectedRemaining: Double
}

struct CancelResult: Codable, Sendable {
    var units: Units
    var referenceMedianLatency: Double
    var rows: [CancelRow]
    var verdict: String
}

/// When the trial's task called Core ML and when the call returned. Main-actor
/// state: the task body runs on the main actor (it inherits it).
final class CallTimes {
    var started = 0.0
    var ended = 0.0
}

/// When the cancelling timer fired; written on the timer's queue, read after the task returned.
nonisolated final class CancelStamp: @unchecked Sendable {
    private let lock = NSLock()
    private var time: Double?

    func mark() {
        lock.lock()
        time = monotonicSeconds()
        lock.unlock()
    }

    var markedAt: Double? {
        lock.lock()
        defer { lock.unlock() }
        return time
    }
}

func measureCancellation(model: SegmentModel, inputs: PreparedInputs, medianLatency: Double, trials: Int) async throws -> CancelResult {
    var rows: [CancelRow] = []
    for fraction in [0.0, 0.1, 0.5, 0.9] {
        let offset = fraction * medianLatency
        var results: [CancelTrial] = []
        for trial in 0..<trials {
            inputs.load(trial, into: model)
            let times = CallTimes()
            let task = Task { () -> String in
                times.started = monotonicSeconds()
                defer { times.ended = monotonicSeconds() }
                do {
                    try await model.predict()
                    return "completed"
                } catch is CancellationError {
                    return "CancellationError"
                } catch {
                    let ns = error as NSError
                    return "\(ns.domain) \(ns.code)"
                }
            }
            var cancelledAt: Double
            var returned: Double
            let outcome: String
            if offset > 0 {
                // Let the task reach Core ML, then cancel `offset` after that moment from a
                // strict, zero-leeway timer on a user-interactive queue. A sleep on this
                // utility-QoS actor overshot 9 ms by 35 ms even with zero tolerance.
                while times.started == 0 { await Task.yield() }
                let stamp = CancelStamp()
                let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInteractive))
                timer.schedule(deadline: .now() + max(0, times.started + offset - monotonicSeconds()), leeway: .nanoseconds(0))
                timer.setEventHandler { [task] in
                    stamp.mark()
                    task.cancel()
                }
                timer.resume()
                outcome = await task.value
                returned = monotonicSeconds()
                timer.cancel()
                cancelledAt = stamp.markedAt ?? returned
            } else {
                cancelledAt = monotonicSeconds()
                task.cancel()
                outcome = await task.value
                returned = monotonicSeconds()
            }
            if cancelledAt > returned { cancelledAt = returned }
            let actualOffset = offset > 0 ? cancelledAt - times.started : 0
            inputs.load(trial + 1, into: model)
            let followUp = try await model.predict()
            results.append(CancelTrial(
                offsetSeconds: actualOffset, returnAfterCancel: returned - cancelledAt,
                totalSeconds: returned - (times.started > 0 ? times.started : cancelledAt), outcome: outcome,
                finishedBeforeCancel: times.ended > 0 && times.ended <= cancelledAt,
                remainingIfUncancelled: max(0, medianLatency - actualOffset), followUpLatency: followUp))
        }
        let judged = results.filter { !$0.finishedBeforeCancel }
        rows.append(CancelRow(
            offsetFraction: fraction, targetOffsetSeconds: offset, trials: results, judged: judged.count,
            threwCancellation: judged.filter { $0.outcome == "CancellationError" }.count,
            completedAnyway: judged.filter { $0.outcome == "completed" }.count,
            otherErrors: judged.filter { $0.outcome != "completed" && $0.outcome != "CancellationError" }.count,
            finishedBeforeCancel: results.count - judged.count,
            returnAfterCancel: Distribution(judged.map(\.returnAfterCancel)),
            followUp: Distribution(judged.map(\.followUpLatency)),
            expectedRemaining: median(judged.map(\.remainingIfUncancelled)) ?? 0))
    }
    return CancelResult(units: model.units, referenceMedianLatency: medianLatency, rows: rows,
                        verdict: cancellationVerdict(rows, median: medianLatency))
}

/// Plain-language reading of the rows. A cancelled prediction "honoured"
/// cancellation only if it returned well before it would have finished; it
/// "really stopped" only if the next prediction is not slowed by leftover work.
/// Throwing `CancellationError` is not enough: Core ML may throw it only after
/// running the whole prediction.
func cancellationVerdict(_ rows: [CancelRow], median: Double) -> String {
    var parts: [String] = []
    for row in rows {
        let n = row.judged
        let returnMedian = row.returnAfterCancel?.p50 ?? 0
        let total = Distribution(row.trials.filter { !$0.finishedBeforeCancel }.map(\.totalSeconds))?.p50 ?? 0
        let followMedian = row.followUp?.p50 ?? 0
        let counts = "\(row.threwCancellation)/\(n) threw CancellationError, \(row.completedAnyway)/\(n) returned a result, "
            + "\(row.otherErrors)/\(n) other errors"
            + (row.finishedBeforeCancel > 0 ? " (\(row.finishedBeforeCancel) more had finished before cancel)" : "")
        if row.offsetFraction == 0 {
            let immediate = returnMedian < 0.1 * median
            parts.append("cancelled before the call: \(counts); returned \(ms(returnMedian)) ms after cancel → "
                + (immediate && row.threwCancellation == n ? "Core ML checks cancellation before it starts"
                                                           : "Core ML started the work anyway"))
            continue
        }
        var text = "cancelled at \(Int(row.offsetFraction * 100)) %: \(counts); returned \(ms(returnMedian)) ms after cancel "
            + "with \(ms(row.expectedRemaining)) ms of work left (call took \(ms(total)) ms vs \(ms(median)) ms uncancelled)"
        if row.expectedRemaining < 0.02 {
            text += " → too close to the end to tell"
        } else if returnMedian <= 0.25 * row.expectedRemaining {
            text += followMedian > median * 1.25
                ? " → returned early, but the GPU work continued (next prediction \(ms(followMedian)) ms)"
                : " → honoured: returned early and the work stopped"
        } else {
            text += " → not honoured: the prediction ran to completion"
                + (row.threwCancellation > n / 2 ? ", then threw CancellationError and discarded the result" : "")
        }
        parts.append(text)
    }
    return parts.joined(separator: "\n")
}

// MARK: - Determinism

struct SegmentRecord: Codable, Sendable, Equatable {
    var index: Int
    var trackOffset: Int
    var hash: String
    var sources: [SourceSummary]
}

struct Mismatch: Codable, Sendable {
    var index: Int
    var pass: String
    var maxEnergyDifference: Double
    /// Worst per-stem SNR between two fresh predictions of the segment (dB), when recomputed.
    var rerunSNR: Double?
    var gross: Bool
}

struct DeterminismResult: Codable, Sendable {
    var units: Units
    var segments: Int
    var pass2Order: String
    var pass2Mismatches: [Int]
    var pass3CrossProcessMismatches: [Int]?
    var pass3Error: String?
    var mismatches: [Mismatch]
    var grossMismatches: Int
    var selfTestAlteredHashDetected: Bool
    var bitwiseIdentical: Bool
}

func segmentOffsets(_ count: Int) -> [Int] {
    (0..<count).map { $0 * SpectrogramConfig.htdemucs.stride }
}

func determinismPass(model: SegmentModel, maker: SegmentInputMaker, order: [Int]) async throws -> [SegmentRecord] {
    var records: [SegmentRecord] = []
    let offsets = segmentOffsets(order.count)
    for index in order {
        maker.fill(model, trackOffset: offsets[index])
        try await model.predict()
        records.append(SegmentRecord(index: index, trackOffset: offsets[index], hash: model.outputHash(),
                                     sources: model.outputSummary()))
    }
    return records.sorted { $0.index < $1.index }
}

/// Indices whose hash differs between two passes.
func compareRecords(_ a: [SegmentRecord], _ b: [SegmentRecord]) -> [Int] {
    let byIndex = Dictionary(uniqueKeysWithValues: b.map { ($0.index, $0) })
    return a.compactMap { record in byIndex[record.index]?.hash == record.hash ? nil : record.index }
}

func maxEnergyDifference(_ a: SegmentRecord?, _ b: SegmentRecord?) -> Double {
    guard let a, let b else { return .nan }
    return zip(a.sources, b.sources).map { x, y in
        x.energy == 0 && y.energy == 0 ? 0 : abs(x.energy - y.energy) / max(x.energy, y.energy)
    }.max() ?? 0
}

/// Worst per-stem SNR between two fresh predictions of one segment.
func rerunSNR(model: SegmentModel, maker: SegmentInputMaker, trackOffset: Int) async throws -> Double {
    let perSource = SegmentModel.channels * SegmentModel.segmentFrames
    let a = UnsafeMutablePointer<Float>.allocate(capacity: SegmentModel.sources * perSource)
    let b = UnsafeMutablePointer<Float>.allocate(capacity: SegmentModel.sources * perSource)
    defer { a.deallocate(); b.deallocate() }
    maker.fill(model, trackOffset: trackOffset)
    try await model.predict()
    model.stems(using: maker.spectrogram, into: a)
    maker.fill(model, trackOffset: trackOffset)
    try await model.predict()
    model.stems(using: maker.spectrogram, into: b)
    return (0..<SegmentModel.sources).map { s in
        snrDB(reference: UnsafeBufferPointer(start: a + s * perSource, count: perSource),
              test: UnsafeBufferPointer(start: b + s * perSource, count: perSource))
    }.min() ?? .infinity
}

// MARK: - GPU vs CPU

struct UnitAgreement: Codable, Sendable {
    var segments: Int
    /// Worst stem per segment, dB, GPU against CPU.
    var worstPerSegment: [Double]
    var worst: Double
    /// Mean over segments of each stem's SNR (drums, bass, other, vocals).
    var meanPerStem: [Double]
}

func measureUnitAgreement(gpu: SegmentModel, cpu: SegmentModel, maker: SegmentInputMaker, segments: Int) async throws -> UnitAgreement {
    let perSource = SegmentModel.channels * SegmentModel.segmentFrames
    let a = UnsafeMutablePointer<Float>.allocate(capacity: SegmentModel.sources * perSource)
    let b = UnsafeMutablePointer<Float>.allocate(capacity: SegmentModel.sources * perSource)
    defer { a.deallocate(); b.deallocate() }
    var worst: [Double] = []
    var sums = [Double](repeating: 0, count: SegmentModel.sources)
    // Spread over the track: every 17th segment position.
    for offset in (0..<segments).map({ $0 * 17 * SpectrogramConfig.htdemucs.stride }) {
        maker.fill(gpu, trackOffset: offset)
        try await gpu.predict()
        gpu.stems(using: maker.spectrogram, into: a)
        maker.fill(cpu, trackOffset: offset)
        try await cpu.predict()
        cpu.stems(using: maker.spectrogram, into: b)
        let snrs = (0..<SegmentModel.sources).map { s in
            snrDB(reference: UnsafeBufferPointer(start: b + s * perSource, count: perSource),
                  test: UnsafeBufferPointer(start: a + s * perSource, count: perSource))
        }
        worst.append(snrs.min() ?? .infinity)
        for s in snrs.indices { sums[s] += snrs[s] }
    }
    return UnitAgreement(segments: worst.count, worstPerSegment: worst, worst: worst.min() ?? .nan,
                         meanPerStem: sums.map { $0 / Double(max(1, worst.count)) })
}

//
//  Footprint.swift
//  StemsSpike
//
//  Physical footprint, the figure jetsam and Activity Monitor use. It counts
//  compressed pages and Metal/IOSurface allocations, which RSS misses, so it
//  is the one that decides whether an 8 GB Mac starts swapping or kills us.
//
//  `ledger_phys_footprint_peak` is the kernel's own lifetime peak for the
//  task, so it cannot miss a spike between two samples; it also cannot be
//  reset, which is why each footprint run happens in its own child process.
//  The 100 ms samples give the shape over time (and the slope).
//
//  The sampler runs on its own `Thread`, not the concurrency pool: it sleeps
//  between reads, and a sleeping pool thread would steal a worker from the
//  code being measured.
//

import Darwin
import Foundation

nonisolated struct FootprintReading: Sendable {
    var current: UInt64
    var lifetimePeak: UInt64
}

nonisolated func readFootprint() -> FootprintReading? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard status == KERN_SUCCESS else { return nil }
    return FootprintReading(current: info.phys_footprint, lifetimePeak: UInt64(max(0, info.ledger_phys_footprint_peak)))
}

nonisolated struct FootprintSample: Codable, Sendable {
    /// Seconds since the sampler started.
    var t: Double
    var bytes: UInt64
    /// Audio seconds the pipeline had finished when the sample was taken.
    var audioSeconds: Double
}

/// Samples the footprint every `interval` seconds on a dedicated thread.
nonisolated final class FootprintSampler: @unchecked Sendable {
    // Guarded by `lock`: the sampler thread appends, the owner reads at stop.
    private let lock = NSLock()
    private var samples: [FootprintSample] = []
    private var progress = 0.0
    private var running = true
    private let interval: Double
    private let started = monotonicSeconds()
    private let done = DispatchGroup()

    init(interval: Double = 0.1) {
        self.interval = interval
        done.enter()
        let thread = Thread { [self] in
            while true {
                lock.lock()
                let keepGoing = running
                lock.unlock()
                if !keepGoing { break }
                takeSample()
                usleep(useconds_t(interval * 1_000_000))
            }
            takeSample()
            done.leave()
        }
        thread.name = "footprint-sampler"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func takeSample() {
        guard let reading = readFootprint() else { return }
        lock.lock()
        samples.append(FootprintSample(t: monotonicSeconds() - started, bytes: reading.current, audioSeconds: progress))
        lock.unlock()
    }

    func setProgress(audioSeconds: Double) {
        lock.lock()
        progress = audioSeconds
        lock.unlock()
    }

    /// Stops the thread (after one last sample) and returns every sample.
    func stop() -> [FootprintSample] {
        lock.lock()
        running = false
        lock.unlock()
        done.wait()
        lock.lock()
        defer { lock.unlock() }
        return samples
    }
}

/// What a footprint run reports.
nonisolated struct FootprintSummary: Codable, Sendable {
    var sampleCount: Int
    var sampledPeakBytes: UInt64
    /// The kernel's lifetime peak for the process (includes everything before the run too).
    var ledgerPeakBytes: UInt64
    /// Footprint just before the measured work started.
    var baselineBytes: UInt64
    /// Least-squares slope after the first `warmupAudioMinutes` of audio, MB per audio minute.
    var slopeMBPerAudioMinute: Double?
    /// The same samples against wall-clock time, MB per wall minute.
    var slopeMBPerWallMinute: Double?
    var warmupAudioMinutes: Double
    /// `/usr/bin/time -l`'s "peak memory footprint" for the same child, filled by the parent.
    var timeToolPeakBytes: UInt64?
    /// [audio minutes, MB], thinned to at most 400 points, for plotting.
    var series: [[Double]]

    init(samples: [FootprintSample], ledgerPeak: UInt64, baseline: UInt64, warmupAudioMinutes: Double) {
        sampleCount = samples.count
        sampledPeakBytes = samples.map(\.bytes).max() ?? 0
        ledgerPeakBytes = ledgerPeak
        baselineBytes = baseline
        self.warmupAudioMinutes = warmupAudioMinutes
        let late = samples.filter { $0.audioSeconds >= warmupAudioMinutes * 60 }
        let mbs = late.map { Double($0.bytes) / 1_048_576 }
        slopeMBPerAudioMinute = leastSquaresSlope(x: late.map { $0.audioSeconds / 60 }, y: mbs)
        slopeMBPerWallMinute = leastSquaresSlope(x: late.map { $0.t / 60 }, y: mbs)
        timeToolPeakBytes = nil
        let step = max(1, samples.count / 400)
        series = Swift.stride(from: 0, to: samples.count, by: step).map {
            [samples[$0].audioSeconds / 60, Double(samples[$0].bytes) / 1_048_576]
        }
    }
}

/// The sampler's own proof that it sees what it should: allocate and touch
/// 500 MB in 50 MB steps; the reported peak must rise by 500 ± 30 MB.
nonisolated struct FootprintSelfTest: Codable, Sendable {
    var expectedRiseMB: Double
    var sampledRiseMB: Double
    var ledgerRiseMB: Double
    var passed: Bool

    static func run() -> FootprintSelfTest {
        let sampler = FootprintSampler(interval: 0.02)
        usleep(100_000)
        let before = readFootprint()
        let step = 50 << 20
        var blocks: [UnsafeMutableRawPointer] = []
        for _ in 0..<10 {
            let block = UnsafeMutableRawPointer.allocate(byteCount: step, alignment: 16384)
            // Touch every page with a non-zero value so the pages are really resident.
            block.initializeMemory(as: UInt8.self, repeating: 0xA5, count: step)
            blocks.append(block)
            usleep(60_000)
        }
        usleep(150_000)
        let after = readFootprint()
        let samples = sampler.stop()
        for block in blocks { block.deallocate() }
        let baseline = Double(samples.first?.bytes ?? 0)
        let sampledPeak = Double(samples.map(\.bytes).max() ?? 0)
        let sampledRise = (sampledPeak - baseline) / 1_048_576
        let ledgerRise = Double((after?.lifetimePeak ?? 0) &- (before?.current ?? 0)) / 1_048_576
        let passed = abs(sampledRise - 500) <= 30 && abs(ledgerRise - 500) <= 30
        return FootprintSelfTest(expectedRiseMB: 500, sampledRiseMB: sampledRise, ledgerRiseMB: ledgerRise, passed: passed)
    }
}

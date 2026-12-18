//
//  Stats.swift
//  StemsSpike
//
//  Small statistics helpers. Percentiles use the nearest-rank method
//  (the ⌈p·n⌉-th smallest value), so a reported p99 is always a latency that
//  was actually observed; with fewer than 100 samples p99 is the maximum, and
//  the report says how many samples each figure rests on.
//

import Foundation

/// Seconds on a monotonic clock that keeps counting while the process runs.
nonisolated func monotonicSeconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
}

nonisolated struct Distribution: Codable, Sendable {
    var count: Int
    var min: Double
    var p50: Double
    var p95: Double
    var p99: Double
    var max: Double
    var mean: Double

    init?(_ values: [Double]) {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        func rank(_ p: Double) -> Double {
            let index = Int((p * Double(sorted.count)).rounded(.up)) - 1
            return sorted[Swift.max(0, Swift.min(sorted.count - 1, index))]
        }
        count = sorted.count
        min = sorted[0]
        p50 = rank(0.50)
        p95 = rank(0.95)
        p99 = rank(0.99)
        max = sorted[sorted.count - 1]
        mean = sorted.reduce(0, +) / Double(sorted.count)
    }
}

/// Least-squares slope of `y` against `x`; nil for fewer than 3 points or no spread in `x`.
nonisolated func leastSquaresSlope(x: [Double], y: [Double]) -> Double? {
    guard x.count == y.count, x.count >= 3 else { return nil }
    let n = Double(x.count)
    let mx = x.reduce(0, +) / n
    let my = y.reduce(0, +) / n
    var sxy = 0.0
    var sxx = 0.0
    for (a, b) in zip(x, y) {
        sxy += (a - mx) * (b - my)
        sxx += (a - mx) * (a - mx)
    }
    guard sxx > 0 else { return nil }
    return sxy / sxx
}

nonisolated func median(_ values: [Double]) -> Double? {
    Distribution(values)?.p50
}

/// `10·log10(Σref² / Σ(ref − x)²)`; +∞ when identical.
nonisolated func snrDB(reference: UnsafeBufferPointer<Float>, test: UnsafeBufferPointer<Float>) -> Double {
    precondition(reference.count == test.count)
    var signal = 0.0
    var noise = 0.0
    for i in 0..<reference.count {
        let r = Double(reference[i])
        let d = r - Double(test[i])
        signal += r * r
        noise += d * d
    }
    if noise == 0 { return .infinity }
    return 10 * log10(signal / noise)
}

/// A JSON-safe rendering of a Double that may be infinite.
nonisolated func jsonNumber(_ value: Double) -> Double? {
    value.isFinite ? value : nil
}

nonisolated func ms(_ seconds: Double) -> String { String(format: "%.1f", seconds * 1000) }
nonisolated func fmt(_ value: Double, _ digits: Int = 3) -> String { String(format: "%.\(digits)f", value) }
nonisolated func mb(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
nonisolated func mb(_ bytes: Double) -> String { String(format: "%.1f", bytes / 1_048_576) }

//
//  Report.swift
//  StemsSpike
//
//  REPORT.md: the gates of §1.1 as this run measured them, the R-PAUSE rung
//  the numbers imply, then every table. A non-binding machine is labelled as
//  such at the top and in every gate row; only an 8 GB M1 can pass or fail
//  G5–G8 for real.
//

import Foundation

private func row(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }

private func verdict(_ pass: Bool?) -> String {
    guard let pass else { return "not measured" }
    return pass ? "PASS" : "FAIL"
}

private func s(_ seconds: Double?) -> String { seconds.map { fmt($0, 3) + " s" } ?? "n/a" }
private func dist(_ d: Distribution?) -> String {
    guard let d else { return "n/a" }
    return "p50 \(ms(d.p50)) · p95 \(ms(d.p95)) · p99 \(ms(d.p99)) · max \(ms(d.max)) ms (n = \(d.count))"
}

/// The G6 figures R-PAUSE reads, and the rung they imply.
struct RPauseReading {
    var sustainedP99: Double?
    var warmCacheLoadPlusFirstP99: Double?
    var warmCacheSamples: Int
    var cancellationHonoured: Bool?
    var rung: String
}

func rPauseReading(_ r: SpikeReport) -> RPauseReading {
    let p99 = r.soak?.sustained?.p99
    let loads = Distribution(r.warmCacheLoads.map(\.loadPlusFirstSeconds))
    // Honoured = a prediction already running returns early; judged only where enough work is left to tell.
    let honoured: Bool? = r.cancellation.flatMap { result in
        let judged = result.rows.filter { $0.offsetFraction > 0 && $0.expectedRemaining >= 0.02 }
        guard !judged.isEmpty else { return nil }
        return judged.allSatisfy { ($0.returnAfterCancel?.p50 ?? .infinity) <= 0.25 * $0.expectedRemaining }
    }
    var rung: String
    if let p99 {
        if p99 <= 1.0 {
            rung = "**Rung 1** (p99 \(ms(p99)) ms ≤ 1.0 s): in-process v1 as designed, provided a4's F1 is clean."
        } else {
            rung = "**Rung 2** (p99 \(ms(p99)) ms > 1.0 s): stay in-process if a4's F1 is clean on the 8 GB M1; "
                + "g2's bound becomes p99 + 10 % = \(fmt(p99 * 1.1, 2)) s, for Melissa to tick."
        }
        rung += " Rungs 3 and 4 depend on a4's glitch counts, not on these numbers."
    } else {
        rung = "No sustained p99: the soak did not run."
    }
    return RPauseReading(sustainedP99: p99, warmCacheLoadPlusFirstP99: loads?.p99, warmCacheSamples: loads?.count ?? 0,
                         cancellationHonoured: honoured, rung: rung)
}

func renderMarkdown(_ r: SpikeReport) -> String {
    var out: [String] = []
    let m = r.machine
    let label = r.binding ? "BINDING machine class (8 GB M1)" : "\(m.shortName), NON-BINDING"
    out.append("# BL-189a2 spike results: \(r.model.variant) on \(m.chip), \(m.memoryBytes >> 30) GB (\(label))")
    out.append("")
    if !r.binding {
        out.append("> **Non-binding.** The gates bind on an 8 GB M1 only. These numbers show the tool works and give a "
            + "best case; they do not pass or fail BL-189a2.")
        out.append("")
    }
    out.append("Started \(r.startedAt) · finished \(r.finishedAt.isEmpty ? "(in progress)" : r.finishedAt)"
        + (r.label.map { " · label: \($0)" } ?? ""))
    out.append("")
    out.append("Machine: \(m.hardwareModel), \(m.chip) (\(m.performanceCores)P + \(m.efficiencyCores)E), GPU \(m.gpu), "
        + "\(m.memoryBytes >> 30) GB, macOS \(m.macOSVersion) (\(m.macOSBuild)), up \(fmt(m.secondsSinceBoot / 60, 0)) min"
        + (r.settings.afterReboot ? " (run marked as following a reboot)" : ""))
    if let first = r.phases.first, let last = r.phases.last {
        out.append("")
        out.append("Conditions: power \(first.before.powerSource) → \(last.after.powerSource); Low Power Mode "
            + "\(first.before.lowPowerMode) → \(last.after.lowPowerMode); thermal \(first.before.thermalState) → "
            + "\(last.after.thermalState); memory pressure \(first.before.memoryPressure) → \(last.after.memoryPressure); "
            + "swap used \(mb(first.before.swapUsedBytes)) → \(mb(last.after.swapUsedBytes)) MB")
    }
    out.append("")
    let model = r.model
    out.append("Model: `\(model.path)`, \(mb(model.packageBytes)) MB"
        + (model.compiledBytes.map { ", compiled \(mb($0)) MB" } ?? "")
        + (model.packageSHA256.map { ", content SHA-256 `\($0)`" } ?? "")
        + (model.matchesA1.map { $0 ? " (matches a1's record)" : " (**differs from a1's record**)" } ?? ""))
    out.append("Units: `.cpuAndGPU` (and `.cpuOnly` for the CPU row), `allowLowPrecisionAccumulationOnGPU = false` asserted. "
        + "Every measurement ran in a child process at QoS `\(r.settings.qos)` (the engine's QoS is `.utility`, ruling #7).")
    if !r.errors.isEmpty {
        out.append("")
        out.append("**Errors:**")
        for error in r.errors { out.append("- \(error)") }
    }

    // Gates.
    out.append("")
    out.append("## Gates (§1.1) as measured here")
    out.append("")
    out.append(row(["Gate", "Measure", "Value", "Threshold", r.binding ? "Result" : "Would be (non-binding)"]))
    out.append(row(["---", "---", "---", "---", "---"]))
    let long = r.pipelineLong
    let short = r.pipelineShort
    if let long {
        let half = long.audioSeconds / 120
        out.append(row(["G5", "sustained RTF_total, last \(fmt(half, 0)) of \(fmt(long.audioSeconds / 60, 0)) min",
                        fmt(long.rtfTotalSecondHalf, 4), "≤ 0.15 (8 GB M1)", verdict(long.rtfTotalSecondHalf <= 0.15)]))
    }
    if let short {
        out.append(row(["G5 (info)", "warm RTF_total, \(fmt(short.audioSeconds / 60, 0)) min", fmt(short.rtfTotal, 4),
                        "≤ 0.08 (Pro, warm)", verdict(short.rtfTotal <= 0.08)]))
    }
    let pause = rPauseReading(r)
    out.append(row(["G6", "sustained p99 of one prediction", pause.sustainedP99.map { ms($0) + " ms" } ?? "n/a",
                    "≤ 0.5 s target, > 0.95 s escalates", verdict(pause.sustainedP99.map { $0 <= 0.5 })]))
    out.append(row(["G6", "warm-cache load + first prediction, p99 of \(pause.warmCacheSamples)",
                    pause.warmCacheLoadPlusFirstP99.map { ms($0) + " ms" } ?? "n/a", "report", "info"]))
    out.append(row(["G6", "a running async prediction returns early when its Task is cancelled",
                    pause.cancellationHonoured.map { $0 ? "yes" : "no (it runs to completion)" } ?? "n/a", "report", "info"]))
    if let compile = r.compile, let first = r.firstLoadAfterCompile {
        let total = compile.compileSeconds + first.loadSeconds
        out.append(row(["G7", "compile + first load (\(r.settings.afterReboot ? "after reboot" : "NOT after a reboot"))",
                        "\(fmt(compile.compileSeconds, 2)) + \(fmt(first.loadSeconds, 2)) = \(fmt(total, 2)) s",
                        "≤ 60 s", verdict(total <= 60)]))
    }
    let limit = 1.5 * 1_073_741_824.0
    let peaks = [short, long].compactMap { $0?.footprint.ledgerPeakBytes }
    if let peak = peaks.max() {
        out.append(row(["G8", "peak phys_footprint (kernel ledger)", "\(mb(peak)) MB", "≤ 1536 MB", verdict(Double(peak) <= limit)]))
    }
    if let short, let long {
        let diff = Double(long.footprint.ledgerPeakBytes) - Double(short.footprint.ledgerPeakBytes)
        out.append(row(["G8", "\(fmt(long.audioSeconds / 60, 0))-min peak − \(fmt(short.audioSeconds / 60, 0))-min peak", "\(mb(diff)) MB", "≤ 100 MB", verdict(abs(diff) <= 100 * 1_048_576)]))
        if let slope = long.footprint.slopeMBPerAudioMinute {
            out.append(row(["G8", "slope after 2 min (per audio minute)", "\(fmt(slope, 3)) MB/min", "≤ 1 MB/min",
                            verdict(slope <= 1)]))
        }
    }
    if let det = r.determinism {
        out.append(row(["G4", "gross mismatches (SNR < 40 dB or energy > 1 %)", "\(det.grossMismatches)", "0",
                        verdict(det.grossMismatches == 0)]))
    }
    if let agreement = r.unitAgreement {
        out.append(row(["G4", "GPU vs CPU worst stem SNR", "\(fmt(agreement.worst, 1)) dB", "≥ 60 dB (FP32)",
                        verdict(agreement.worst >= 60)]))
    }
    if let loud = r.pipelineLoud {
        let clipped = loud.clip.stems.map(\.samplesOverFullScale).reduce(0, +)
        out.append(row(["#15", "clip incidence, loud master", "\(clipped) samples; \(loud.clip.segmentsWithAClippedStem)/\(loud.clip.segments) segments",
                        "report", "info"]))
    }

    out.append("")
    out.append("## R-PAUSE (§1.5)")
    out.append("")
    out.append(pause.rung)
    if !r.binding {
        out.append("")
        out.append("This rung is what these numbers *would* imply if they held on the 8 GB M1. They will not: expect "
            + "the M1 to be several times slower. Only its run decides.")
    }

    // Loads.
    out.append("")
    out.append("## Compile and load (G7, G6)")
    out.append("")
    out.append(row(["Case", "Process", "Load", "First prediction", "Load + first", "Second prediction"]))
    out.append(row(["---", "---", "---", "---", "---", "---"]))
    if let compile = r.compile {
        out.append(row(["compileModel(at:)", "fresh", s(compile.compileSeconds), "", "", ""]))
    }
    if let first = r.firstLoadAfterCompile {
        out.append(row(["first load after compile", "fresh", s(first.loadSeconds), s(first.firstPredictionSeconds),
                        s(first.loadPlusFirstSeconds), s(first.secondPredictionSeconds)]))
    }
    for (i, load) in r.coldLoads.enumerated() {
        out.append(row(["fresh copy #\(i + 1) (new path)", "fresh", s(load.loadSeconds), s(load.firstPredictionSeconds),
                        s(load.loadPlusFirstSeconds), s(load.secondPredictionSeconds)]))
    }
    for (name, loads) in [("warm cache (same path)", r.warmCacheLoads)] {
        for (label, d) in [("load", Distribution(loads.map(\.loadSeconds))),
                           ("load + first", Distribution(loads.map(\.loadPlusFirstSeconds)))] {
            if let d {
                out.append(row(["\(name), \(label)", "fresh ×\(d.count)", "p50 \(s(d.p50)) · p99 \(s(d.p99)) · max \(s(d.max))", "", "", ""]))
            }
        }
    }

    // Latency.
    out.append("")
    out.append("## Latency of one prediction")
    out.append("")
    out.append("- Warm, GPU: \(dist(r.warmLatencyGPU?.latency)) (after \(r.warmLatencyGPU?.warmupDiscarded ?? 0) discarded)")
    out.append("- Warm, CPU only: \(dist(r.warmLatencyCPU?.latency))")
    if let other = r.otherQoS {
        out.append("- For comparison at QoS `\(other.qos)`: GPU \(dist(other.gpu?.latency)); CPU only \(dist(other.cpu?.latency))")
    }
    if let soak = r.soak {
        out.append("- **Sustained, GPU (soaked): \(dist(soak.sustained))**")
        out.append("  - \(soak.predictions) back-to-back predictions over \(fmt(soak.elapsedSeconds / 60, 1)) min; "
            + "steady RTF_net at the sustained median: \(soak.sustainedRTFNet.map { fmt($0, 4) } ?? "n/a")")
        out.append("  - Soak rule: from the first whole minute after which every minute's median stays within ±3 % of the "
            + "median of the last three minutes; soaked if that stretch is ≥ 3 min and the run ≥ 5 min. "
            + "Here: from minute \(soak.soakedFromMinute.map(String.init) ?? "none") → soaked = \(soak.soaked)"
            + (soak.soakedFromMinute == nil ? " (sustained figure = second half of the run)" : "") + ".")
        out.append("  - Thermal states seen: " + soak.thermalStates.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", "))
        out.append("")
        out.append(row(["Minute", "Predictions", "Median", "p99", "Thermal"]))
        out.append(row(["---", "---", "---", "---", "---"]))
        for minute in soak.minutes {
            out.append(row(["\(minute.minute)", "\(minute.predictions)", ms(minute.median) + " ms", ms(minute.p99) + " ms", minute.thermal]))
        }
    }

    // Cancellation.
    if let cancel = r.cancellation {
        out.append("")
        out.append("## Cancellation of an async prediction (G6)")
        out.append("")
        out.append("`Task { try await model.prediction(from:options:) }`, cancelled at a fraction of the warm median "
            + "(\(ms(cancel.referenceMedianLatency)) ms); then one uncancelled prediction, whose latency shows whether "
            + "the cancelled one kept the GPU busy.")
        out.append("")
        out.append(row(["Cancelled at", "Trials", "CancellationError", "Completed", "Other error", "Return after cancel (p50 / max)", "Time left if uncancelled", "Next prediction p50"]))
        out.append(row(["---", "---", "---", "---", "---", "---", "---", "---"]))
        for rowData in cancel.rows {
            out.append(row([
                rowData.offsetFraction == 0 ? "before start" : "\(Int(rowData.offsetFraction * 100)) % (\(ms(rowData.targetOffsetSeconds)) ms)",
                "\(rowData.judged)" + (rowData.finishedBeforeCancel > 0 ? " (+\(rowData.finishedBeforeCancel) done before cancel)" : ""), "\(rowData.threwCancellation)", "\(rowData.completedAnyway)", "\(rowData.otherErrors)",
                "\(ms(rowData.returnAfterCancel?.p50 ?? 0)) / \(ms(rowData.returnAfterCancel?.max ?? 0)) ms",
                "\(ms(rowData.expectedRemaining)) ms", "\(ms(rowData.followUp?.p50 ?? 0)) ms",
            ]))
        }
        out.append("")
        for line in cancel.verdict.split(separator: "\n") { out.append("- \(line)") }
    }

    // Pipelines.
    let pipelines: [(String, PipelineResult?)] = [
        ("GPU, normal mix, short", r.pipelineShort), ("GPU, normal mix, long", r.pipelineLong),
        ("GPU, loud master", r.pipelineLoud), ("GPU, control: no backings, no pools", r.flatnessControl),
        ("CPU only, normal mix", r.pipelineCPU),
    ]
    out.append("")
    out.append("## Whole-track runs: RTF, footprint, clipping")
    out.append("")
    out.append("RTF_net = Σ prediction time ÷ audio time. RTF_total adds window fill, normalisation, STFT, iSTFT and "
        + "overlap-add (not synthesis of the test audio, and not file I/O or resampling). Footprint is `phys_footprint`; "
        + "the ledger peak is the kernel's lifetime peak for that child process, the slope is least squares after the "
        + "first 2 audio minutes.")
    out.append("")
    out.append("Predict p99 and max include each run's first prediction in a fresh process.")
    out.append("")
    out.append(row(["Run", "Audio", "Segments", "RTF_net", "RTF_total", "2nd-half RTF_total", "Predict p50 / p99",
                    "Peak (ledger)", "Peak (sampled)", "Peak (/usr/bin/time)", "Slope MB/audio-min", "Slope MB/wall-min", "Copies"]))
    out.append(row(Array(repeating: "---", count: 13)))
    for (name, p) in pipelines {
        guard let p else { continue }
        out.append(row([
            name, "\(fmt(p.audioSeconds / 60, 0)) min", "\(p.chunks)", fmt(p.rtfNet, 4), fmt(p.rtfTotal, 4),
            fmt(p.rtfTotalSecondHalf, 4),
            "\(ms(p.predictLatency?.p50 ?? 0)) / \(ms(p.predictLatency?.p99 ?? 0)) ms",
            "\(mb(p.footprint.ledgerPeakBytes)) MB", "\(mb(p.footprint.sampledPeakBytes)) MB",
            p.footprint.timeToolPeakBytes.map { "\(mb($0)) MB" } ?? "n/a",
            p.footprint.slopeMBPerAudioMinute.map { fmt($0, 3) } ?? "n/a",
            p.footprint.slopeMBPerWallMinute.map { fmt($0, 3) } ?? "n/a",
            "\(p.outputCopyCount)",
        ]))
    }
    if let long = r.pipelineLong, !long.windows.isEmpty {
        out.append("")
        out.append("Long run per window:")
        out.append("")
        out.append(row(["Audio minutes", "Predictions", "RTF_net", "RTF_total", "Predict p50 / p99 / max", "Thermal at end"]))
        out.append(row(["---", "---", "---", "---", "---", "---"]))
        for w in long.windows {
            out.append(row(["\(fmt(w.startMinute, 1))–\(fmt(w.endMinute, 1))", "\(w.predictions)", fmt(w.rtfNet, 4),
                            fmt(w.rtfTotal, 4), "\(ms(w.predictP50)) / \(ms(w.predictP99)) / \(ms(w.predictMax)) ms", w.thermalAtEnd]))
        }
    }
    if let cpu = r.pipelineCPU, let gpu = r.pipelineShort {
        out.append("")
        out.append("RTF sanity (units honoured): CPU RTF_net \(fmt(cpu.rtfNet, 4)) vs GPU \(fmt(gpu.rtfNet, 4)) → "
            + (cpu.rtfNet > gpu.rtfNet ? "CPU slower, as expected." : "**CPU not slower: the units may not be honoured.**"))
    }
    if let control = r.flatnessControl, let normal = r.pipelineShort {
        out.append("")
        out.append("Flatness non-vacuity: with output backings and autorelease pools off, the slope is "
            + "\(control.footprint.slopeMBPerAudioMinute.map { fmt($0, 3) } ?? "n/a") MB/audio-min (vs "
            + "\(normal.footprint.slopeMBPerAudioMinute.map { fmt($0, 3) } ?? "n/a") with them) and Core ML copied "
            + "outputs \(control.outputCopyCount) times. A flat control means Core ML recycles its own buffers.")
    }
    if let leak = r.slopeControl, let slope = leak.footprint.slopeMBPerAudioMinute {
        let expected = leak.options.leakMBPerSegment * 60 * Double(SpectrogramConfig.htdemucs.segmentFrames)
            / Double(SpectrogramConfig.htdemucs.stride) / (Double(SpectrogramConfig.htdemucs.segmentFrames) / Double(SyntheticMusic.sampleRate))
        out.append("")
        out.append("Slope metric control: a deliberate leak of \(fmt(leak.options.leakMBPerSegment, 0)) MB per segment "
            + "(expected \(fmt(expected, 1)) MB/audio-min) was measured as \(fmt(slope, 1)) MB/audio-min → "
            + (abs(slope / expected - 1) <= 0.2 ? "PASS (± 20 %): the metric sees a leak." : "FAIL: the metric does not see a known leak."))
    }
    if let selfTest = r.footprintSelfTest {
        out.append("")
        out.append("Footprint sampler self-test: 500 MB allocated and touched in 50 MB steps; the sampler saw "
            + "\(fmt(selfTest.sampledRiseMB, 1)) MB and the ledger \(fmt(selfTest.ledgerRiseMB, 1)) MB → \(selfTest.passed ? "PASS" : "FAIL") (± 30 MB).")
    }

    // Clipping.
    out.append("")
    out.append("## Clip incidence (ruling #15)")
    out.append("")
    out.append(row(["Run", "Mix peak / RMS", "Stem peaks (drums, bass, other, vocals)", "Samples over full scale", "Segments with a clipped stem", "Gain to avoid clipping"]))
    out.append(row(["---", "---", "---", "---", "---", "---"]))
    for (name, p) in pipelines {
        guard let p, p.options.useBackings else { continue }
        out.append(row([
            name, "\(fmt(p.mixPeakDBFS, 2)) / \(fmt(p.mixRMSDBFS, 1)) dBFS",
            p.clip.stems.map { fmt($0.peakDBFS, 2) }.joined(separator: ", ") + " dBFS",
            p.clip.stems.map { "\($0.samplesOverFullScale)" }.joined(separator: ", "),
            "\(p.clip.segmentsWithAClippedStem) / \(p.clip.segments)",
            fmt(p.clip.outputGainToAvoidClipping, 4),
        ]))
    }

    // Determinism.
    if let det = r.determinism {
        out.append("")
        out.append("## Determinism (G4)")
        out.append("")
        out.append("- \(det.segments) segments; pass 1 in order, pass 2 in the same process in a \(det.pass2Order), pass 3 in a fresh process.")
        out.append("- Bitwise differences: pass 2 \(det.pass2Mismatches.count), pass 3 "
            + (det.pass3CrossProcessMismatches.map { "\($0.count)" } ?? "not run (\(det.pass3Error ?? "?"))") + ".")
        out.append("- Non-bitwise segments re-checked by SNR of two fresh predictions: \(det.mismatches.count); gross: \(det.grossMismatches).")
        out.append("- Self-test (one altered hash must be exactly one mismatch): \(det.selfTestAlteredHashDetected ? "PASS" : "FAIL").")
    }
    if let agreement = r.unitAgreement {
        out.append("- GPU vs CPU over \(agreement.segments) segments: worst stem \(fmt(agreement.worst, 1)) dB; mean per stem "
            + agreement.meanPerStem.map { fmt($0, 1) }.joined(separator: " / ") + " dB (drums / bass / other / vocals).")
    }

    out.append("")
    out.append("## Phases")
    out.append("")
    out.append(row(["Phase", "Seconds", "Thermal", "Memory pressure", "Swap used"]))
    out.append(row(["---", "---", "---", "---", "---"]))
    for p in r.phases {
        out.append(row([p.name, fmt(p.seconds, 1), "\(p.before.thermalState) → \(p.after.thermalState)",
                        "\(p.before.memoryPressure) → \(p.after.memoryPressure)",
                        "\(mb(p.before.swapUsedBytes)) → \(mb(p.after.swapUsedBytes)) MB"]))
    }
    out.append("")
    return out.joined(separator: "\n")
}

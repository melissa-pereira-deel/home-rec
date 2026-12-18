//
//  Run.swift
//  StemsSpike
//
//  `stems-spike run`: every measurement in one go.
//
//  Every measurement runs in a child process launched at one explicit quality
//  of service (`--qos`, default `utility`, the QoS the engine will run at per
//  ruling #7). That matters: a first version ran some phases in the parent and
//  some in children, and the CPU path was 2× slower in the children, because
//  a `Process` child does not inherit the Terminal's QoS and the scheduler put
//  its threads on efficiency cores. Fixing the QoS for every phase makes the
//  numbers comparable with each other and with the app. One extra phase
//  repeats warm latency at `userInitiated`, for information.
//
//  Order is chosen for the thermals. Loads and short measurements come first,
//  on a cool machine; the 60-minute run then heats the GPU, and the soak
//  follows it directly so the sustained latency is measured hot and settled.
//  Only one child runs at a time, so two models never compete for memory on an
//  8 GB Mac.
//
//  A phase that fails is recorded under `errors` and the run continues: a
//  borrowed machine's session should never be lost to one bad phase.
//

import Foundation

struct RunSettings: Codable, Sendable {
    var qos: String
    var soakMinutes: Double
    var shortMinutes: Double
    var longMinutes: Double
    var latencyPredictions: Int
    var warmup: Int
    var cancelTrials: Int
    var determinismSegments: Int
    var coldLoads: Int
    var warmLoads: Int
    var cpuPredictions: Int
    var unitAgreementSegments: Int
    var skipCPU: Bool
    var afterReboot: Bool
    var quick: Bool
    /// Phase keys to run (`--only cancel,soak`); nil runs everything.
    var only: [String]?

    static let phaseKeys = ["compile", "loads", "latency", "cancel", "determinism", "footprint", "soak", "clip",
                            "control", "cpu", "qos"]

    init(_ args: Arguments) throws {
        quick = args.flags.contains("quick")
        only = args.values["only"].map { $0.split(separator: ",").map(String.init) }
        if let unknown = only?.first(where: { !Self.phaseKeys.contains($0) }) {
            throw SpikeError.badArguments("--only: unknown phase \(unknown); phases: \(Self.phaseKeys.joined(separator: ","))")
        }
        qos = args.values["qos"] ?? "utility"
        guard qualityOfService(named: qos) != nil else {
            throw SpikeError.badArguments("--qos must be utility, userInitiated, default or background")
        }
        soakMinutes = try args.double("soak-minutes", default: quick ? 1 : 10)
        shortMinutes = try args.double("short-minutes", default: quick ? 2 : 5)
        longMinutes = try args.double("long-minutes", default: quick ? 6 : 60)
        latencyPredictions = try args.int("latency-predictions", default: quick ? 20 : 200)
        warmup = try args.int("warmup", default: 3)
        cancelTrials = try args.int("cancel-trials", default: quick ? 4 : 20)
        determinismSegments = try args.int("segments", default: quick ? 12 : 200)
        coldLoads = try args.int("cold-loads", default: quick ? 2 : 5)
        warmLoads = try args.int("warm-loads", default: quick ? 3 : 10)
        cpuPredictions = try args.int("cpu-predictions", default: quick ? 4 : 30)
        unitAgreementSegments = try args.int("agreement-segments", default: quick ? 2 : 10)
        skipCPU = args.flags.contains("skip-cpu")
        afterReboot = args.flags.contains("after-reboot")
    }
}

func qualityOfService(named name: String) -> QualityOfService? {
    switch name {
    case "utility": return .utility
    case "userInitiated": return .userInitiated
    case "default": return .default
    case "background": return .background
    default: return nil
    }
}

struct ModelInfo: Codable, Sendable {
    var path: String
    var variant: String
    var isPackage: Bool
    var packageSHA256: String?
    /// a1's recorded hash for this variant, read from `<variant>.convert.json` beside the package.
    var a1PackageSHA256: String?
    var matchesA1: Bool?
    var packageBytes: UInt64
    var compiledBytes: UInt64?
}

struct Phase: Codable, Sendable {
    var name: String
    var seconds: Double
    var before: Conditions
    var after: Conditions
}

struct SpikeReport: Codable, Sendable {
    var tool = "stems-spike (BL-189a2)"
    var startedAt: String
    var finishedAt: String = ""
    var label: String?
    var binding: Bool
    var machine: MachineFacts
    var settings: RunSettings
    var model: ModelInfo
    var phases: [Phase] = []
    var errors: [String] = []

    var compile: CompileResult?
    var firstLoadAfterCompile: LoadResult?
    var coldLoads: [LoadResult] = []
    var warmCacheLoads: [LoadResult] = []
    var warmLatencyGPU: LatencyResult?
    var cancellation: CancelResult?
    var determinism: DeterminismResult?
    var footprintSelfTest: FootprintSelfTest?
    var pipelineShort: PipelineResult?
    var pipelineLong: PipelineResult?
    var soak: SoakResult?
    var pipelineLoud: PipelineResult?
    var flatnessControl: PipelineResult?
    var slopeControl: PipelineResult?
    var warmLatencyCPU: LatencyResult?
    var unitAgreement: UnitAgreement?
    var pipelineCPU: PipelineResult?
    var otherQoS: QoSComparison?
}

/// Warm latency again at `userInitiated`, for comparison with the run's QoS.
struct QoSComparison: Codable, Sendable {
    var qos: String
    var gpu: LatencyResult?
    var cpu: LatencyResult?
}

/// The QoS every child is launched at; set once by the runner.
var childQoS: QualityOfService = .utility

final class Runner {
    let args: Arguments
    let settings: RunSettings
    let modelURL: URL
    let outDir: URL
    let workDir: URL
    var report: SpikeReport
    /// The compiled model every phase uses.
    let compiled: URL

    init(_ args: Arguments) throws {
        self.args = args
        settings = try RunSettings(args)
        childQoS = qualityOfService(named: settings.qos) ?? .utility
        modelURL = URL(fileURLWithPath: try args.string("model")).standardizedFileURL
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw SpikeError.badArguments("no model at \(modelURL.path)")
        }
        let machine = MachineFacts.read()
        let variant = modelURL.deletingPathExtension().lastPathComponent
        let now = Date()
        let stamp = now.formatted(.iso8601.year().month().day().dateSeparator(.dash)) + "-"
            + now.formatted(.iso8601.time(includingFractionalSeconds: false).timeSeparator(.omitted)).prefix(4)
        if let out = args.values["out"] {
            outDir = URL(fileURLWithPath: out).standardizedFileURL
        } else {
            outDir = modelURL.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("a2-results")
                .appendingPathComponent("\(stamp)-\(machine.hardwareModel)-\(variant)")
        }
        workDir = FileManager.default.temporaryDirectory.appendingPathComponent("stems-spike-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let isPackage = modelURL.pathExtension == "mlpackage"
        var info = ModelInfo(path: modelURL.lastPathComponent, variant: variant, isPackage: isPackage,
                             packageBytes: directoryBytes(modelURL))
        if isPackage {
            info.packageSHA256 = try? packageContentHash(modelURL)
            let facts = modelURL.deletingLastPathComponent().appendingPathComponent("\(variant).convert.json")
            if let data = try? Data(contentsOf: facts),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                info.a1PackageSHA256 = object["packageSHA256"] as? String
                info.matchesA1 = info.a1PackageSHA256.map { $0 == info.packageSHA256 }
            }
        }
        compiled = isPackage ? workDir.appendingPathComponent("compiled/\(variant).mlmodelc") : modelURL
        report = SpikeReport(startedAt: now.formatted(.iso8601), label: args.values["label"],
                             binding: machine.isBindingMachine, machine: machine, settings: settings, model: info)
    }

    func phase(_ key: String, _ name: String, _ body: () async throws -> Void) async {
        // The compile always runs when given a package: every other phase needs its output.
        if let only = settings.only, !only.contains(key), key != "compile" { return }
        say("▶ \(name)")
        let before = Conditions.read()
        let start = monotonicSeconds()
        do {
            try await body()
        } catch {
            report.errors.append("\(name): \(error)")
            say("  ✗ \(name) failed: \(error)")
        }
        let seconds = monotonicSeconds() - start
        report.phases.append(Phase(name: name, seconds: seconds, before: before, after: Conditions.read()))
        say("  done in \(fmt(seconds, 1)) s, thermal \(thermalName(ProcessInfo.processInfo.thermalState))")
        try? save()
    }

    /// Runs `child-phase <name>` on the compiled model.
    private func childPhase<T: Decodable>(_ type: T.Type, _ name: String, _ extra: [String] = [],
                                          qos: QualityOfService? = nil) async throws -> T {
        try await launchChild(type, ["child-phase", name, "--model", compiled.path,
                                     "--work", workDir.path] + extra, workDir: workDir, qos: qos).value
    }

    func run() async throws {
        defer { try? FileManager.default.removeItem(at: workDir) }
        let m = report.machine
        say("stems-spike: \(m.chip), \(m.memoryBytes >> 30) GB, macOS \(m.macOSVersion) (\(m.macOSBuild)), model \(report.model.path), QoS \(settings.qos)")
        say(report.binding ? "This is the binding machine class (8 GB M1)." : "NON-BINDING machine: numbers are information only.")
        if let matches = report.model.matchesA1 {
            say(matches ? "Package hash matches a1's record." : "⚠️ Package hash differs from a1's record.")
        }
        say("Results: \(outDir.path)")
        let gpu = Units.cpuAndGPU.rawValue

        // 1. Compile, then loads in fresh processes.
        if report.model.isPackage {
            await phase("compile", "compile") {
                let out = try await launchChild(CompileResult.self, ["child-compile", "--package", modelURL.path,
                                                                     "--dest", compiled.path], workDir: workDir)
                report.compile = out.value
                report.model.compiledBytes = out.value.compiledBytes
                say("  compileModel: \(fmt(out.value.compileSeconds, 2)) s")
            }
            await phase("loads", "first load after compile") {
                let out = try await launchChild(LoadResult.self, ["child-load", "--model", compiled.path, "--units", gpu],
                                                workDir: workDir)
                report.firstLoadAfterCompile = out.value
                say("  load \(fmt(out.value.loadSeconds, 2)) s + first prediction \(fmt(out.value.firstPredictionSeconds, 3)) s")
            }
        }
        await phase("loads", "cold loads: a fresh copy of the compiled model each time (×\(settings.coldLoads))") {
            for i in 0..<settings.coldLoads {
                let copy = workDir.appendingPathComponent("cold-\(i)-\(UUID().uuidString).mlmodelc")
                try FileManager.default.copyItem(at: compiled, to: copy)
                defer { try? FileManager.default.removeItem(at: copy) }
                let out = try await launchChild(LoadResult.self, ["child-load", "--model", copy.path, "--units", gpu],
                                                workDir: workDir)
                report.coldLoads.append(out.value)
                say("  #\(i + 1): load \(fmt(out.value.loadSeconds, 2)) s + first \(fmt(out.value.firstPredictionSeconds, 3)) s")
            }
        }
        await phase("loads", "warm-cache loads: the same compiled model (×\(settings.warmLoads))") {
            for i in 0..<settings.warmLoads {
                let out = try await launchChild(LoadResult.self, ["child-load", "--model", compiled.path, "--units", gpu],
                                                workDir: workDir)
                report.warmCacheLoads.append(out.value)
                say("  #\(i + 1): load \(fmt(out.value.loadSeconds, 2)) s + first \(fmt(out.value.firstPredictionSeconds, 3)) s")
            }
        }

        // 2. Warm latency, cancellation, determinism.
        await phase("latency", "warm latency, GPU (\(settings.latencyPredictions) predictions)") {
            let result = try await childPhase(LatencyResult.self, "latency", [
                "--units", gpu, "--warmup", "\(settings.warmup)", "--count", "\(settings.latencyPredictions)"])
            report.warmLatencyGPU = result
            if let d = result.latency { say("  p50 \(ms(d.p50)) ms, p99 \(ms(d.p99)) ms, max \(ms(d.max)) ms") }
        }
        await phase("cancel", "cancellation (4 offsets × \(settings.cancelTrials))") {
            let median = report.warmLatencyGPU?.latency?.p50 ?? 0
            let result = try await childPhase(CancelResult.self, "cancel", [
                "--trials", "\(settings.cancelTrials)", "--median", "\(median)"])
            report.cancellation = result
            for line in result.verdict.split(separator: "\n") { say("  \(line)") }
        }
        await phase("determinism", "determinism (\(settings.determinismSegments) segments × 3 passes)") {
            let result = try await childPhase(DeterminismResult.self, "determinism", [
                "--segments", "\(settings.determinismSegments)", "--out", outDir.path])
            report.determinism = result
            say("  bitwise differences: pass 2 \(result.pass2Mismatches.count), pass 3 "
                + "\(result.pass3CrossProcessMismatches.map { "\($0.count)" } ?? "n/a"); gross \(result.grossMismatches)")
        }

        // 3. Footprint runs, then the soak straight after the long one.
        await phase("footprint", "footprint sampler self-test") {
            let out = try await launchChild(FootprintSelfTest.self, ["child-selftest"], workDir: workDir)
            report.footprintSelfTest = out.value
            say("  500 MB allocated: sampler saw \(fmt(out.value.sampledRiseMB, 0)) MB, ledger \(fmt(out.value.ledgerRiseMB, 0)) MB → \(out.value.passed ? "PASS" : "FAIL")")
        }
        await phase("footprint", "whole track \(fmt(settings.shortMinutes, 0)) min, GPU") {
            report.pipelineShort = try await pipeline(minutes: settings.shortMinutes, master: .normal, units: .cpuAndGPU)
        }
        await phase("footprint", "whole track \(fmt(settings.longMinutes, 0)) min, GPU") {
            report.pipelineLong = try await pipeline(minutes: settings.longMinutes, master: .normal, units: .cpuAndGPU)
        }
        await phase("soak", "soak: back-to-back predictions for \(fmt(settings.soakMinutes, 0)) min, GPU") {
            let result = try await childPhase(SoakResult.self, "soak", ["--minutes", "\(settings.soakMinutes)"])
            report.soak = result
            if let d = result.sustained {
                say("  sustained p50 \(ms(d.p50)) ms, p95 \(ms(d.p95)) ms, p99 \(ms(d.p99)) ms; soaked: \(result.soaked)")
            }
        }
        await phase("clip", "clip incidence: loud master, \(fmt(settings.shortMinutes, 0)) min, GPU") {
            report.pipelineLoud = try await pipeline(minutes: settings.shortMinutes, master: .loud, units: .cpuAndGPU)
        }
        await phase("control", "flatness control: no output backings, no autorelease pools") {
            report.flatnessControl = try await pipeline(minutes: settings.shortMinutes, master: .normal, units: .cpuAndGPU,
                                                        extra: ["--no-backings", "--no-pools"])
            // A known leak, so the slope metric is shown to see one: 4 MB per segment is
            // 4 × 60 / 5.85 ≈ 41 MB per audio minute, well above the metric's noise.
            report.slopeControl = try await pipeline(minutes: settings.shortMinutes, master: .normal, units: .cpuAndGPU,
                                                     extra: ["--leak-mb-per-segment", "4"])
        }

        // 4. The CPU row, and the QoS comparison.
        if !settings.skipCPU {
            await phase("cpu", "CPU only: warm latency (\(settings.cpuPredictions)) and GPU-vs-CPU agreement (\(settings.unitAgreementSegments) segments)") {
                let result = try await childPhase(AgreementPhaseResult.self, "agreement", [
                    "--segments", "\(settings.unitAgreementSegments)", "--cpu-predictions", "\(settings.cpuPredictions)"])
                report.warmLatencyCPU = result.cpuLatency
                report.unitAgreement = result.agreement
                if let d = result.cpuLatency.latency { say("  CPU p50 \(ms(d.p50)) ms, p99 \(ms(d.p99)) ms") }
                say("  GPU vs CPU worst stem SNR \(fmt(result.agreement.worst, 1)) dB")
            }
            await phase("cpu", "whole track \(fmt(settings.shortMinutes, 0)) min, CPU only") {
                report.pipelineCPU = try await pipeline(minutes: settings.shortMinutes, master: .normal, units: .cpuOnly)
            }
        }
        let other = settings.qos == "userInitiated" ? "utility" : "userInitiated"
        await phase("qos", "warm latency at \(other) QoS, for comparison") {
            var comparison = QoSComparison(qos: other)
            let otherQoS = qualityOfService(named: other)
            comparison.gpu = try await childPhase(LatencyResult.self, "latency", [
                "--units", gpu, "--warmup", "\(settings.warmup)", "--count", "\(max(10, settings.latencyPredictions / 4))"],
                qos: otherQoS)
            if !settings.skipCPU {
                comparison.cpu = try await childPhase(LatencyResult.self, "latency", [
                    "--units", Units.cpuOnly.rawValue, "--warmup", "1", "--count", "\(max(4, settings.cpuPredictions / 3))"],
                    qos: otherQoS)
            }
            report.otherQoS = comparison
            say("  GPU p50 \(comparison.gpu?.latency.map { ms($0.p50) } ?? "n/a") ms, CPU p50 \(comparison.cpu?.latency.map { ms($0.p50) } ?? "n/a") ms")
        }

        report.finishedAt = Date().formatted(.iso8601)
        try save()
        say("Wrote \(outDir.appendingPathComponent("results.json").path)")
        say("Wrote \(outDir.appendingPathComponent("REPORT.md").path)")
    }

    private func pipeline(minutes: Double, master: SyntheticMusic.Master, units: Units, extra: [String] = []) async throws -> PipelineResult {
        let out = try await launchChild(PipelineResult.self, [
            "child-pipeline", "--model", compiled.path, "--units", units.rawValue,
            "--minutes", String(minutes), "--master", master.rawValue,
        ] + extra, workDir: workDir, timeTool: true)
        var result = out.value
        result.footprint.timeToolPeakBytes = out.timeToolPeak
        say("  RTF_net \(fmt(result.rtfNet, 4)), RTF_total \(fmt(result.rtfTotal, 4)); peak footprint \(mb(result.footprint.ledgerPeakBytes)) MB; "
            + "slope \(result.footprint.slopeMBPerAudioMinute.map { fmt($0, 2) } ?? "n/a") MB/audio-min; "
            + "clipped stem samples \(result.clip.stems.map(\.samplesOverFullScale).reduce(0, +))")
        return result
    }

    /// Writes results.json and REPORT.md. A copy always goes to a temporary folder
    /// that outlives the run first: on this M4 Max, writes into the results folder
    /// once failed with EINTR after a long stall, and a borrowed machine's session
    /// must not be lost to that. The real folder is retried a few times.
    func save() throws {
        let data = try jsonEncoder.encode(report)
        let markdown = renderMarkdown(report)
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
        try data.write(to: fallbackDir.appendingPathComponent("results.json"))
        try markdown.write(to: fallbackDir.appendingPathComponent("REPORT.md"), atomically: true, encoding: .utf8)
        var lastError: (any Error)?
        for attempt in 0..<4 {
            if attempt > 0 { usleep(500_000) }
            do {
                try data.write(to: outDir.appendingPathComponent("results.json"))
                try markdown.write(to: outDir.appendingPathComponent("REPORT.md"), atomically: true, encoding: .utf8)
                return
            } catch {
                lastError = error
            }
        }
        say("  ⚠️ could not write to \(outDir.path) (\(lastError.map { "\($0)" } ?? "?")); a copy is in \(fallbackDir.path)")
        throw lastError ?? SpikeError.child("save failed")
    }

    /// Survives the run (unlike `workDir`), so a failed write to `outDir` loses nothing.
    var fallbackDir: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("stems-spike-results-\(outDir.lastPathComponent)")
    }
}

// MARK: - Determinism, run inside a child

/// Pass 1 in order, pass 2 in a fixed shuffle in the same process, pass 3 in a
/// fresh (grandchild) process; every non-bitwise segment is re-checked by SNR.
func runDeterminism(model: SegmentModel, maker: SegmentInputMaker, segments n: Int, compiled: URL,
                    workDir: URL, outDir: URL?) async throws -> DeterminismResult {
    let pass1 = try await determinismPass(model: model, maker: maker, order: Array(0..<n))
    var order = Array(0..<n)
    var state: UInt64 = 0x5EED
    for i in stride(from: n - 1, to: 0, by: -1) {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        order.swapAt(i, Int(state >> 33) % (i + 1))
    }
    let pass2 = try await determinismPass(model: model, maker: maker, order: order)
    let pass2Mismatches = compareRecords(pass1, pass2)
    say("    pass 2 (same process, shuffled order): \(pass2Mismatches.count) of \(n) differ bitwise")

    // The comparison must be able to fail: one altered hash must be exactly one mismatch.
    var altered = pass1
    if !altered.isEmpty { altered[altered.count / 2].hash = String(repeating: "0", count: 64) }
    let selfTest = compareRecords(pass1, altered) == (pass1.isEmpty ? [] : [pass1[pass1.count / 2].index])

    let referenceURL = workDir.appendingPathComponent("determinism-pass1-\(UUID().uuidString).json")
    try jsonEncoder.encode(pass1).write(to: referenceURL)
    defer { try? FileManager.default.removeItem(at: referenceURL) }
    if let outDir { try? jsonEncoder.encode(pass1).write(to: outDir.appendingPathComponent("determinism-pass1.json")) }
    var pass3: ChildDeterminismResult?
    var pass3Error: String?
    do {
        pass3 = try await launchChild(ChildDeterminismResult.self, ["child-determinism", "--model", compiled.path,
                                                                    "--reference", referenceURL.path],
                                      workDir: workDir).value
        say("    pass 3 (fresh process): \(pass3!.mismatches.count) of \(n) differ bitwise")
    } catch {
        pass3Error = "\(error)"
    }

    var mismatches: [Mismatch] = []
    let byIndex1 = Dictionary(uniqueKeysWithValues: pass1.map { ($0.index, $0) })
    let byIndex2 = Dictionary(uniqueKeysWithValues: pass2.map { ($0.index, $0) })
    let byIndex3 = Dictionary(uniqueKeysWithValues: (pass3?.records ?? []).map { ($0.index, $0) })
    for (label, indices, other) in [("pass2", pass2Mismatches, byIndex2), ("pass3", pass3?.mismatches ?? [], byIndex3)] {
        for index in indices {
            let energy = maxEnergyDifference(byIndex1[index], other[index])
            let snr = try await rerunSNR(model: model, maker: maker, trackOffset: byIndex1[index]?.trackOffset ?? 0)
            mismatches.append(Mismatch(index: index, pass: label, maxEnergyDifference: energy, rerunSNR: snr,
                                       gross: snr < 40 || energy > 0.01))
        }
    }
    return DeterminismResult(
        units: .cpuAndGPU, segments: n, pass2Order: "fixed shuffle (LCG seed 0x5EED)",
        pass2Mismatches: pass2Mismatches, pass3CrossProcessMismatches: pass3?.mismatches, pass3Error: pass3Error,
        mismatches: mismatches, grossMismatches: mismatches.filter(\.gross).count,
        selfTestAlteredHashDetected: selfTest,
        bitwiseIdentical: pass2Mismatches.isEmpty && (pass3?.mismatches.isEmpty ?? false))
}

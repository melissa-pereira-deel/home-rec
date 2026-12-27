//
//  Children.swift
//  StemsSpike
//
//  Measurements that need a fresh process: compile, cold and warm-cache
//  loads (a relaunch is the case being measured), the footprint runs (the
//  kernel's peak ledger cannot be reset, so each run gets its own process),
//  and the cross-process determinism pass. The parent re-runs its own
//  executable with a hidden `child-*` command; the child writes one JSON file.
//

import CoreML
import Foundation

struct Arguments {
    var positional: [String] = []
    var values: [String: String] = [:]
    var flags: Set<String> = []

    /// `--key value` pairs; a `--key` followed by another `--key` (or nothing) is a flag.
    init(_ raw: [String]) {
        var i = 0
        while i < raw.count {
            let item = raw[i]
            if item.hasPrefix("--") {
                let key = String(item.dropFirst(2))
                if i + 1 < raw.count, !raw[i + 1].hasPrefix("--") {
                    values[key] = raw[i + 1]
                    i += 2
                    continue
                }
                flags.insert(key)
            } else {
                positional.append(item)
            }
            i += 1
        }
    }

    func string(_ key: String) throws -> String {
        guard let value = values[key] else { throw SpikeError.badArguments("missing --\(key)") }
        return value
    }

    func double(_ key: String, default fallback: Double) throws -> Double {
        guard let text = values[key] else { return fallback }
        guard let value = Double(text), value >= 0 else { throw SpikeError.badArguments("--\(key) needs a number") }
        return value
    }

    func int(_ key: String, default fallback: Int) throws -> Int {
        guard let text = values[key] else { return fallback }
        guard let value = Int(text), value >= 0 else { throw SpikeError.badArguments("--\(key) needs a whole number") }
        return value
    }
}

let jsonEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
    return encoder
}()

let jsonDecoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
    return decoder
}()

// MARK: - Child side

struct CompileResult: Codable, Sendable {
    var compileSeconds: Double
    var compiledBytes: UInt64
}

struct LoadResult: Codable, Sendable {
    var units: Units
    var loadSeconds: Double
    var firstPredictionSeconds: Double
    var secondPredictionSeconds: Double
    /// Load plus first prediction: what an attempt pays before its first unit of work.
    var loadPlusFirstSeconds: Double
}

struct ChildDeterminismResult: Codable, Sendable {
    var records: [SegmentRecord]
    var mismatches: [Int]
}

struct AgreementPhaseResult: Codable, Sendable {
    var cpuLatency: LatencyResult
    var agreement: UnitAgreement
}

/// The in-process measurements, each in its own child.
func runPhase(_ args: Arguments) async throws -> Data {
    let name = args.positional.first ?? ""
    let url = URL(fileURLWithPath: try args.string("model"))
    let workDir = URL(fileURLWithPath: try args.string("work"))
    switch name {
    case "latency":
        let units = Units(rawValue: try args.string("units")) ?? .cpuAndGPU
        let model = try await SegmentModel.load(compiledAt: url, units: units)
        let maker = try SegmentInputMaker(model.geometry)
        let inputs = PreparedInputs(model: model, maker: maker, count: 4)
        return try jsonEncoder.encode(try await measureWarmLatency(
            model: model, inputs: inputs, warmup: try args.int("warmup", default: 3), count: try args.int("count", default: 200)))
    case "cancel":
        let model = try await SegmentModel.load(compiledAt: url, units: .cpuAndGPU)
        let maker = try SegmentInputMaker(model.geometry)
        let inputs = PreparedInputs(model: model, maker: maker, count: 4)
        var median = try args.double("median", default: 0)
        if median == 0 {
            median = try await measureWarmLatency(model: model, inputs: inputs, warmup: 3, count: 20).latency?.p50 ?? 0.1
        } else {
            for i in 0..<3 { inputs.load(i, into: model); try await model.predict() }
        }
        return try jsonEncoder.encode(try await measureCancellation(
            model: model, inputs: inputs, medianLatency: median, trials: try args.int("trials", default: 20)))
    case "determinism":
        let model = try await SegmentModel.load(compiledAt: url, units: .cpuAndGPU)
        let maker = try SegmentInputMaker(model.geometry)
        return try jsonEncoder.encode(try await runDeterminism(
            model: model, maker: maker, segments: try args.int("segments", default: 200), compiled: url,
            workDir: workDir, outDir: args.values["out"].map { URL(fileURLWithPath: $0) }))
    case "soak":
        let model = try await SegmentModel.load(compiledAt: url, units: .cpuAndGPU)
        let maker = try SegmentInputMaker(model.geometry)
        let inputs = PreparedInputs(model: model, maker: maker, count: 4)
        return try jsonEncoder.encode(try await measureSoak(
            model: model, inputs: inputs, minutes: try args.double("minutes", default: 10)) { say("  \($0)") })
    case "agreement":
        let cpu = try await SegmentModel.load(compiledAt: url, units: .cpuOnly)
        let maker = try SegmentInputMaker(cpu.geometry)
        let inputs = PreparedInputs(model: cpu, maker: maker, count: 4)
        let latency = try await measureWarmLatency(model: cpu, inputs: inputs, warmup: 1,
                                                   count: try args.int("cpu-predictions", default: 30))
        let gpu = try await SegmentModel.load(compiledAt: url, units: .cpuAndGPU)
        let agreement = try await measureUnitAgreement(gpu: gpu, cpu: cpu, maker: maker,
                                                       segments: try args.int("segments", default: 10))
        return try jsonEncoder.encode(AgreementPhaseResult(cpuLatency: latency, agreement: agreement))
    default:
        throw SpikeError.badArguments("unknown phase \(name)")
    }
}

func runChild(_ command: String, _ args: Arguments) async throws {
    // Grandchildren (the cross-process determinism pass) run at this process's QoS.
    childQoS = currentQualityOfService()
    let resultURL = URL(fileURLWithPath: try args.string("result"))
    tuning = Set((args.values["tune"] ?? "").split(separator: ",").map(String.init))
    let data: Data
    switch command {
    case "child-compile":
        let package = URL(fileURLWithPath: try args.string("package"))
        let destination = URL(fileURLWithPath: try args.string("dest"))
        let start = monotonicSeconds()
        let compiled = try await MLModel.compileModel(at: package)
        let seconds = monotonicSeconds() - start
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: compiled, to: destination)
        data = try jsonEncoder.encode(CompileResult(compileSeconds: seconds, compiledBytes: directoryBytes(destination)))

    case "child-load":
        let url = URL(fileURLWithPath: try args.string("model"))
        let units = Units(rawValue: try args.string("units")) ?? .cpuAndGPU
        let start = monotonicSeconds()
        let model = try await SegmentModel.load(compiledAt: url, units: units)
        let load = monotonicSeconds() - start
        let maker = try SegmentInputMaker(model.geometry)
        maker.fill(model, trackOffset: 3_000_000)
        let first = try await model.predict()
        let second = try await model.predict()
        data = try jsonEncoder.encode(LoadResult(units: units, loadSeconds: load, firstPredictionSeconds: first,
                                                 secondPredictionSeconds: second, loadPlusFirstSeconds: load + first))

    case "child-pipeline":
        let url = URL(fileURLWithPath: try args.string("model"))
        let options = PipelineOptions(
            minutes: try args.double("minutes", default: 5),
            master: SyntheticMusic.Master(rawValue: args.values["master"] ?? "normal") ?? .normal,
            units: Units(rawValue: args.values["units"] ?? "cpuAndGPU") ?? .cpuAndGPU,
            useBackings: !args.flags.contains("no-backings"),
            drainPools: !args.flags.contains("no-pools"),
            windowMinutes: try args.double("window-minutes", default: 5),
            leakMBPerSegment: try args.double("leak-mb-per-segment", default: 0),
            overlap: args.values["overlap"].flatMap(Double.init))
        let result = try await runPipeline(compiledModel: url, options: options) { say("    \($0)") }
        data = try jsonEncoder.encode(result)

    case "child-determinism":
        let url = URL(fileURLWithPath: try args.string("model"))
        let reference = try jsonDecoder.decode([SegmentRecord].self,
                                               from: Data(contentsOf: URL(fileURLWithPath: try args.string("reference"))))
        let model = try await SegmentModel.load(compiledAt: url, units: .cpuAndGPU)
        let maker = try SegmentInputMaker(model.geometry)
        let records = try await determinismPass(model: model, maker: maker, order: Array(0..<reference.count))
        data = try jsonEncoder.encode(ChildDeterminismResult(records: records, mismatches: compareRecords(reference, records)))

    case "child-selftest":
        data = try jsonEncoder.encode(FootprintSelfTest.run())

    case "child-phase":
        data = try await runPhase(args)

    default:
        throw SpikeError.badArguments("unknown command \(command)")
    }
    try data.write(to: resultURL)
}

// MARK: - Parent side

struct ChildOutput<T: Decodable> {
    var value: T
    /// `/usr/bin/time -l`'s "peak memory footprint", when run under it.
    var timeToolPeak: UInt64?
}

/// Runs this executable as a child and decodes its JSON result. Its stdout
/// passes through (progress lines); its stderr goes to a file, where
/// `/usr/bin/time -l` writes its report.
func launchChild<T: Decodable>(_ type: T.Type, _ arguments: [String], workDir: URL, timeTool: Bool = false,
                               qos: QualityOfService? = nil) async throws -> ChildOutput<T> {
    guard let executable = Bundle.main.executableURL else { throw SpikeError.child("cannot find my own executable") }
    let id = UUID().uuidString
    let resultURL = workDir.appendingPathComponent("child-\(id).json")
    let stderrURL = workDir.appendingPathComponent("child-\(id).stderr")
    FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
    let stderr = try FileHandle(forWritingTo: stderrURL)
    defer {
        try? stderr.close()
        try? FileManager.default.removeItem(at: resultURL)
        try? FileManager.default.removeItem(at: stderrURL)
    }
    let process = Process()
    let childArguments = arguments + ["--result", resultURL.path]
        + (tuning.isEmpty ? [] : ["--tune", tuning.sorted().joined(separator: ",")])
    if timeTool {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/time")
        process.arguments = ["-l", executable.path] + childArguments
    } else {
        process.executableURL = executable
        process.arguments = childArguments
    }
    process.standardError = stderr
    process.qualityOfService = qos ?? childQoS
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        process.terminationHandler = { _ in continuation.resume() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            continuation.resume(throwing: error)
        }
    }
    let errorText = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
    guard process.terminationStatus == 0, let data = try? Data(contentsOf: resultURL) else {
        let tail = errorText.split(separator: "\n").suffix(8).joined(separator: "\n")
        throw SpikeError.child("\(arguments.first ?? "child") exited with status \(process.terminationStatus): \(tail)")
    }
    var peak: UInt64?
    for line in errorText.split(separator: "\n") where line.contains("peak memory footprint") {
        peak = line.split(separator: " ").first.flatMap { UInt64($0) }
    }
    return ChildOutput(value: try jsonDecoder.decode(T.self, from: data), timeToolPeak: peak)
}

/// Progress for the person running the session, with a timestamp.
nonisolated func say(_ text: String) {
    let stamp = Date().formatted(date: .omitted, time: .standard)
    print("[\(stamp)] \(text)")
    fflush(stdout)
}

/// The calling thread's QoS class, as a `QualityOfService`.
func currentQualityOfService() -> QualityOfService {
    switch qos_class_self() {
    case QOS_CLASS_USER_INTERACTIVE: return .userInteractive
    case QOS_CLASS_USER_INITIATED: return .userInitiated
    case QOS_CLASS_UTILITY: return .utility
    case QOS_CLASS_BACKGROUND: return .background
    default: return .default
    }
}

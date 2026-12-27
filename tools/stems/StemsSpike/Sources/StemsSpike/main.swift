//
//  main.swift
//  StemsSpike
//
//  BL-189a2: speed, latency, footprint, determinism, cancellation and clip
//  incidence of the converted HTDemucs model, measured in a Swift process with
//  the app's concurrency settings. See README.md for how to run it.
//

import Foundation

let usage = """
    stems-spike run --model <htdemucs-v1.mlpackage | .mlmodelc> [--out <dir>] [options]

    Runs every measurement and writes results.json and REPORT.md to --out
    (default: <model folder>/../a2-results/<date>-<hw.model>-<variant>/).

    Options (defaults in brackets):
      --soak-minutes N         back-to-back predictions for the sustained latency [10]
      --short-minutes N        short whole-track run (footprint, warm RTF, clipping) [5]
      --long-minutes N         long whole-track run (footprint flatness, sustained RTF) [60]
      --latency-predictions N  warm latency sample size [200]
      --segments N             determinism segments per pass [200]
      --cancel-trials N        trials per cancellation offset [20]
      --cold-loads N / --warm-loads N   fresh-process loads [5 / 10]
      --cpu-predictions N      CPU-only latency sample size [30]
      --agreement-segments N   GPU-vs-CPU SNR segments [10]
      --skip-cpu               skip the CPU-only row
      --after-reboot           record that this run started right after a reboot (G7)
      --label TEXT             free text stored in the report
      --quick                  a short smoke run of every phase (minutes, not an hour)
      --qos NAME               QoS of every measurement: utility (the engine's), userInitiated, default [utility]
      --only a,b               run only these phases: loads, latency, cancel, determinism, footprint,
                               soak, clip, control, cpu, qos (to repeat one that failed)

    stems-spike separate --model <package> --in <audio file> --out <folder> [--overlap X] [--limit-seconds S]
                               one file through the measured pipeline, one WAV per stem

    stems-spike selftest       the footprint sampler's self-test only
    """

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "help"
let parsed = Arguments(Array(arguments.dropFirst()))

do {
    switch command {
    case "run":
        let runner = try Runner(parsed)
        try await runner.run()
    case "separate":
        try await runSeparate(parsed)
    case "selftest":
        let result = FootprintSelfTest.run()
        print(String(data: try jsonEncoder.encode(result), encoding: .utf8) ?? "")
        exit(result.passed ? 0 : 1)
    case let child where child.hasPrefix("child-"):
        try await runChild(child, parsed)
    default:
        print(usage)
        exit(command == "help" || command == "--help" ? 0 : 2)
    }
} catch {
    FileHandle.standardError.write(Data("stems-spike: \(error)\n".utf8))
    exit(1)
}

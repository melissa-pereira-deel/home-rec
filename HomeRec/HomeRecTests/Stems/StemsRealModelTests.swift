//
//  StemsRealModelTests.swift
//  HomeRecTests
//
//  A minute of synthetic music through the app's own wiring with a real
//  separation model, on the GPU. Not part of any normal run: no model is in the
//  repository, so it is skipped unless its archive is named, through the prefix
//  xcodebuild strips on the way to the test host:
//
//      TEST_RUNNER_HR_STEMS_MODEL_ARCHIVE=/path/to/model.aar xcodebuild test … \
//          -only-testing:HomeRecTests/StemsRealModelTests
//
//  It asserts what must hold for any model and prints what is worth comparing
//  between two. The path is never printed.
//

#if DEBUG
import AVFoundation
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsRealModelTests {

    private nonisolated static var archivePath: String? {
        ProcessInfo.processInfo.environment["HR_STEMS_MODEL_ARCHIVE"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Four parts that a separator could tell apart: a kick and a hat, a bass
    /// line, chords, and a voice-like tone with vibrato over them.
    private static func band(sampleRate: Double, frames: Int) -> (Int, Int) -> Float {
        var rng = StemFixtures.SplitMix64(state: 0x64)
        let noise = (0..<65_536).map { _ in Double(rng.nextSigned()) }
        let roots = [55.0, 43.65, 65.41, 49.0]
        return { channel, frame in
            let t = Double(frame) / sampleRate
            let beat = t.truncatingRemainder(dividingBy: 0.5)
            let half = (t + 0.25).truncatingRemainder(dividingBy: 0.5)
            let root = roots[Int(t / 2) % 4]
            let kick = 0.45 * exp(-beat * 18) * sin(2 * .pi * (50 * beat + 6 * (1 - exp(-beat * 40))))
            let hat = 0.10 * exp(-half * 60) * noise[(frame &* 3 &+ channel &* 7919) & 65_535]
            let bass = 0.18 * tanh(2 * sin(2 * .pi * root * t))
            let chord = [4.0, 5.04, 6.0].reduce(0.0) { $0 + 0.05 * sin(2 * .pi * root * $1 * t + Double(channel)) }
            let phase = 2 * .pi * 440 * t + 1.2 * sin(2 * .pi * 5.5 * t)
            let voice = 0.10 * (0.5 + 0.5 * sin(2 * .pi * 0.3 * t)) * (sin(phase) + 0.5 * sin(2 * phase) + 0.3 * sin(3 * phase))
            let fade = min(1, Double(min(frame, frames - 1 - frame)) / 4096)
            return Float(fade * (kick + hat + bass + chord + voice))
        }
    }

    @Test("A minute of music, the app's wiring and a real model",
          .enabled(if: archivePath != nil, "HR_STEMS_MODEL_ARCHIVE names no model"))
    func aMinuteOfMusic() async throws {
        let archive = URL(fileURLWithPath: try #require(Self.archivePath))
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        rig.usesTheAppsCoreML = true
        rig.defaults.set(archive.path, forKey: StemsFeature.devArchivePathDefaultsKey)
        rig.defaults.set(try EngineFixtures.sha256(archive), forKey: StemsFeature.devArchiveSHA256DefaultsKey)

        let idle = EngineFixtures.physicalFootprint()
        var started = ContinuousClock.now
        var peak = idle
        await rig.launch()
        await waitUntil("the model to be installed", timeout: .seconds(100)) {
            peak = max(peak, EngineFixtures.physicalFootprint())
            return rig.models.isModelReady
        }
        let installing = (time: ContinuousClock.now - started, peak: peak, kernel: EngineFixtures.peakPhysicalFootprint())

        let seconds = 60.0
        let take = try await rig.writeTake(seconds: seconds, signal: Self.band(sampleRate: 48_000, frames: 48_000 * 60))
        await rig.record(take, seconds: seconds)
        let before = EngineFixtures.physicalFootprint()
        started = .now
        peak = before
        await rig.passDelaysAfterTake()
        await waitUntil("the job to end", timeout: .seconds(100)) {
            peak = max(peak, EngineFixtures.physicalFootprint())
            return rig.queue.lastOutcome != nil
        }
        let splitting = (time: ContinuousClock.now - started, peak: peak, kernel: EngineFixtures.peakPhysicalFootprint())
        try #require(rig.queue.lastOutcome?.outcome == .done)
        let engine = try #require(rig.performer.works.last?.engine as? CoreMLSeparationEngine)
        let report = try #require(await engine.lastRunReport)

        let mix = try EngineFixtures.double(EngineFixtures.readMix(take))
        let gain = Double(rig.queue.jobs.first?.gain?.outputGain ?? 1)
        var stems: [StemKind: [[Float]]] = [:]
        let layout = try StemLayout.plan(forMix: take, stems: StemKind.standardSet, format: .wav)
        var levels: [String] = []
        for stem in layout.stems {
            let audio = try StemRenderFixtures.read(rig.stemsFolder(of: take).appendingPathComponent(layout.fileName(for: stem)))
            #expect(audio.map(\.count) == mix.map(\.count))
            let power = audio.joined().reduce(0.0) { $0 + Double($1) * Double($1) } / Double(audio[0].count * 2)
            levels.append("\(stem) \(String(format: "%.1f", 10 * log10(max(power, 1e-12)))) dBFS")
            stems[stem] = audio
        }
        #expect(stems.count == 4)
        let mean = mix.joined().reduce(0, +) / Double(mix[0].count * 2)
        let expected = mix.map { $0.map { gain * ($0 + 3 * mean) } }
        let sum = EngineFixtures.snrDB(reference: expected, test: EngineFixtures.sum(stems))
        // The model shares the mix out between its stems; it is not built to
        // give it all back. This only tells a separation from a wiring fault.
        #expect(sum > 10, "\(sum) dB")
        #expect(rig.temporaryFolders.isEmpty)

        func megabytes(_ bytes: Int64) -> Int64 { bytes / 1_048_576 }
        print("""
            [g4-real] model \(rig.models.modelReference ?? "-")
            [g4-real] install \(installing.time), footprint \(megabytes(idle)) MB idle, \(megabytes(installing.peak)) MB peak
            [g4-real] kernel's peak since the process began: \(megabytes(installing.kernel)) MB after the install, \(megabytes(splitting.kernel)) MB after the split
            [g4-real] split \(splitting.time) for \(Int(seconds)) s, footprint \(megabytes(before)) MB before, \(megabytes(splitting.peak)) MB peak
            [g4-real] \(report.outputCopies) outputs copied in \(report.predictions) predictions
            [g4-real] sum-back \(String(format: "%.1f", sum)) dB at gain \(gain); \(levels.joined(separator: ", "))
            """)
    }
}
#endif

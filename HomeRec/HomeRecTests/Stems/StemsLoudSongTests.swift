//
//  StemsLoudSongTests.swift
//  HomeRecTests
//
//  How often a song has to be split twice because a stem passed the ceiling,
//  with a real model and the app's own engine, render job and writer, on the
//  GPU. A measurement: skipped unless a model and a folder of songs are named.
//  Neither is ever in the repository; `tools/stems/python/loud_songs.py` makes
//  the songs, and measures many more of them than a debug build has time for.
//
//      TEST_RUNNER_HR_STEMS_MODEL_ARCHIVE=/path/to/model.aar \
//      TEST_RUNNER_HR_STEMS_SONGS_FOLDER=/path/to/songs xcodebuild test … \
//          -only-testing:HomeRecTests/StemsLoudSongTests
//
//  Synthetic songs only: it prints the files' names.
//

import CoreML
import Foundation
import os
import Testing
@testable import HomeRec

@Suite(.serialized)
struct StemsLoudSongTests {

    private static func path(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The songs' file names; one test case each, so that each has its own time limit.
    private static let songs: [String] = path("HR_STEMS_SONGS_FOLDER").map { folder in
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
    } ?? []

    @Test("Whether a loud song is split twice",
          .enabled(if: path("HR_STEMS_MODEL_ARCHIVE") != nil && !songs.isEmpty,
                   "HR_STEMS_MODEL_ARCHIVE or HR_STEMS_SONGS_FOLDER names nothing"),
          arguments: songs)
    func whetherALoudSongIsSplitTwice(name: String) async throws {
        let archive = URL(fileURLWithPath: try #require(Self.path("HR_STEMS_MODEL_ARCHIVE")))
        let folder = URL(fileURLWithPath: try #require(Self.path("HR_STEMS_SONGS_FOLDER")), isDirectory: true)
        let work = try StemFixtures.makeTemporaryDirectory("loud")
        defer { try? FileManager.default.removeItem(at: work) }
        let compiled = try await MLModel.compileModel(at: StemFixtures.extract(
            archive, into: work.appendingPathComponent("staging"), maxEntryBytes: 512 << 20, maxTotalBytes: 1 << 30))
        defer { try? FileManager.default.removeItem(at: compiled) }
        let loader = CoreMLSeparationEngine.loader(compiledModelAt: compiled, computeUnits: .cpuAndGPU)
        let contract = try StemModelContract(validating: await loader().modelDescription)
        let engine = try CoreMLSeparationEngine(model: EngineFixtures.model, contract: contract, loadModel: loader)
        let ceiling = StemWriter.ceiling(for: .wav16)

        // The stems are written beside the song: a copy, in a folder that goes.
        let song = work.appendingPathComponent(name)
        try FileManager.default.copyItem(at: folder.appendingPathComponent(name), to: song)
        let request = try StemRenderFixtures.request(forMix: song)
        let layout = try StemRenderFixtures.layout(for: request, format: .wav, stems: engine.stems)

        let started = ContinuousClock.now
        let firstRun = OSAllocatedUnfairLock<Duration?>(initialState: nil)
        let result = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: layout, ditherSeed: 1, onGainChosen: { _ in
                firstRun.withLock { $0 = ContinuousClock.now - started }
            })
        let whole = ContinuousClock.now - started

        // What each stem's peak was before the common gain, over the ceiling.
        var over: [String] = []
        for stem in layout.stems {
            let samples = try StemRenderFixtures.read(layout.temporaryFileURL(for: stem)).joined()
            let peak = samples.reduce(Float(0)) { max($0, abs($1)) } / result.outputGain
            let decibels = 20 * log10(Double(max(peak, 1e-6) / ceiling))
            over.append("\(stem.rawValue)=\(String(format: "%.2f", decibels))")
        }
        #expect((result.engineRuns == 2) == (result.outputGain < 1))
        #expect(result.clampedSamples == 0)
        let first = firstRun.withLock { $0 } ?? whole
        print("[loud] song=\(song.deletingPathExtension().lastPathComponent) runs=\(result.engineRuns) "
              + "gain=\(result.outputGain) \(over.joined(separator: " ")) clamped=\(result.clampedSamples) "
              + "audio=\(Double(request.frameCount) / request.sampleRate) first=\(first / .seconds(1)) whole=\(whole / .seconds(1))")
    }
}

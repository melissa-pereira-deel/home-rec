//
//  StemsReferenceModelTests.swift
//  HomeRecTests
//
//  The engine with a real model against that model's own PyTorch forward pass:
//  the same tracks, the same level rule, Demucs's overlap-add in both. Skipped
//  unless both the model and the reference are named; neither is ever in the
//  repository. `tools/stems/python/scformer_real.py app-references` writes the
//  folder: `<track>.wav`, and `<track>-<stem>.wav` for each stem, 32-bit float.
//
//      TEST_RUNNER_HR_STEMS_MODEL_ARCHIVE=/path/to/model.aar \
//      TEST_RUNNER_HR_STEMS_REFERENCE_FOLDER=/path/to/references xcodebuild test … \
//          -only-testing:HomeRecTests/StemsReferenceModelTests
//

import CoreML
import Foundation
import Testing
@testable import HomeRec

@Suite(.serialized)
struct StemsReferenceModelTests {

    /// Every stem of every track (a5's G1). The worst are nearly empty stems,
    /// where Core ML's own rounding on the CPU comes within a few decibels of
    /// it: just under 60 on another Mac may be that, if the songs pass.
    private static let thresholdDB = 60.0
    /// Every stem of a full song. Rounding is far below this; a window one
    /// sample off isn't.
    private static let songThresholdDB = 80.0
    private static let songs = 101...105

    private static func path(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 }
    }

    private static let isNamed = path("HR_STEMS_MODEL_ARCHIVE") != nil && path("HR_STEMS_REFERENCE_FOLDER") != nil

    @Test("The engine equals PyTorch",
          .enabled(if: isNamed, "HR_STEMS_MODEL_ARCHIVE or HR_STEMS_REFERENCE_FOLDER names nothing"),
          arguments: [StemComputeUnits.cpuOnly, .cpuAndGPU])
    func theEngineEqualsPyTorch(units: StemComputeUnits) async throws {
        let archive = URL(fileURLWithPath: try #require(Self.path("HR_STEMS_MODEL_ARCHIVE")))
        let folder = URL(fileURLWithPath: try #require(Self.path("HR_STEMS_REFERENCE_FOLDER")), isDirectory: true)
        let work = try StemFixtures.makeTemporaryDirectory("reference")
        defer { try? FileManager.default.removeItem(at: work) }
        let compiled = try await MLModel.compileModel(at: StemFixtures.extract(archive, into: work.appendingPathComponent("staging")))
        defer { try? FileManager.default.removeItem(at: compiled) }
        let loader = CoreMLSeparationEngine.loader(compiledModelAt: compiled, computeUnits: units)
        let contract = try StemModelContract(validating: await loader().modelDescription)
        let engine = try CoreMLSeparationEngine(model: EngineFixtures.model, contract: contract, loadModel: loader)

        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let tracks = files.map { $0.deletingPathExtension().lastPathComponent }.filter { !$0.contains("-") }.sorted()
        try #require(!tracks.isEmpty)
        let songs = Set(Self.songs.map { "band_\($0)" })
        #expect(songs.isSubset(of: tracks), "the folder lacks some of the songs")
        var (worst, worstOfSongs) = (Double.infinity, Double.infinity)
        for track in tracks {
            let request = try EngineFixtures.request(for: folder.appendingPathComponent("\(track).wav"))
            let result = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request)
            let report = try #require(await engine.lastRunReport)
            var line: [String] = []
            for source in contract.sources {
                let reference = try EngineFixtures.readMix(folder.appendingPathComponent("\(track)-\(source.rawValue).wav"))
                let snr = EngineFixtures.snrDB(reference: EngineFixtures.double(reference),
                                               test: try #require(result.stems[source]))
                #expect(snr >= Self.thresholdDB, "\(track), \(source.rawValue): \(snr) dB")
                worst = min(worst, snr)
                if songs.contains(track) {
                    #expect(snr >= Self.songThresholdDB, "\(track), a full song, \(source.rawValue): \(snr) dB")
                    worstOfSongs = min(worstOfSongs, snr)
                }
                line.append("\(source.rawValue) \(String(format: "%.1f", snr))")
            }
            print("[reference] \(units) \(track): \(line.joined(separator: ", ")) dB; "
                  + "\(report.outputCopies) copies in \(report.predictions) predictions")
        }
        print("[reference] \(units) worst of \(tracks.count) tracks: \(String(format: "%.1f", worst)) dB, of the songs: \(String(format: "%.1f", worstOfSongs)) dB")
    }
}

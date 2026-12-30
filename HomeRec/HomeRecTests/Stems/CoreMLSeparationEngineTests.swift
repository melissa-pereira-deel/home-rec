//
//  CoreMLSeparationEngineTests.swift
//  HomeRecTests
//
//  The engine end to end on the committed stand-ins, `.cpuOnly`, through real
//  WAV, FLAC and M4A files written by the app's encoders: the numerics match a
//  whole-track re-statement of the chain, the stems come back at exactly the
//  mix's length and sum back to it, `outputGain` scales them, and the run ends
//  early, before any model loads, for a silent take or a changed file.
//
//  Thresholds follow ruling #10 (at least 10 dB below the measured value and
//  at least 20 dB above the nearest mutation); both numbers sit beside each.
//

import AVFoundation
import CoreML
import Foundation
import Testing
@testable import HomeRec

@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
final class CoreMLSeparationEngineTests {

    private let directory: URL

    init() throws {
        directory = try StemFixtures.makeTemporaryDirectory("engine")
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Geometry

    @Test func theDSPConfigurationIsTheModelGeometryFieldByField() async throws {
        let contract = try await EngineFixtures.contract("gains")
        let geometry = contract.geometry
        let config = CoreMLSeparationEngine.spectrogramConfig(for: geometry)

        // Same stored fields, same names, same order: a field added to one
        // type and not the other fails here.
        let geometryFields = Mirror(reflecting: geometry).children.map { $0.label ?? "" }
        let configFields = Mirror(reflecting: config).children.map { $0.label ?? "" }
        #expect(geometryFields == configFields)

        #expect(config.sampleRate == geometry.sampleRate)
        #expect(config.segmentFrames == geometry.segmentFrames)
        #expect(config.overlap == geometry.overlap)
        #expect(config.transitionPower == geometry.transitionPower)
        #expect(config.nfft == geometry.nfft)
        #expect(config.hop == geometry.hop)
        #expect(config.framing == geometry.framing)
        #expect(config.sourceCount == geometry.sourceCount)
        #expect(config.audioChannels == geometry.audioChannels)
        #expect(config.frequencyBins == geometry.frequencyBins)
        #expect(config.segmentSpectrogramFrames == geometry.spectrogramFrames)
        // The stand-in's half-second segment, not the `.htdemucs` preset.
        #expect(config.segmentFrames == 22_050)
        #expect(config != .htdemucs)
        try config.validate()

        let engine = try await EngineFixtures.engine("gains")
        #expect(engine.spectrogramConfig == config)
    }

    @Test func aGeometryTheDSPCannotRunIsRefusedWhenTheEngineIsMade() throws {
        // A valid contract (hop = nfft / 4) with an FFT size vDSP has no setup for.
        let contract = try StemModelContract(metadata: [
            "homerec.io": "cac-stft-htdemucs-v1", "homerec.sampleRate": "44100",
            "homerec.segmentFrames": "22050", "homerec.nfft": "4000", "homerec.hop": "1000",
            "homerec.overlap": "0.25", "homerec.sources": "drums,bass,other,vocals",
            "homerec.framing": "htdemucs",
        ])
        #expect(throws: SeparationError.modelContractMismatch) {
            _ = try CoreMLSeparationEngine(model: EngineFixtures.model, contract: contract,
                                           loadModel: { throw SeparationError.modelUnavailable })
        }
    }

    @Test func theEngineNamesItsModelAndListsStemsInPresentationOrder() async throws {
        let engine = try await EngineFixtures.engine("gains")
        #expect(engine.model.description == "standin@1.0.0")
        // The model's own order is drums, bass, other, vocals.
        #expect(engine.contract.sources == [.drums, .bass, .other, .vocals])
        #expect(engine.stems == StemKind.standardSet)
    }

    // MARK: Numerics

    // Measured on an Apple Silicon Mac (CPU FP32), per stem: 137.3–137.8 dB.
    // Nearest mutations measured: normalising after the padding, 35–45 dB;
    // transition weights replaced by 1, 20–26 dB; de-normalising each branch
    // on its own, 13–14 dB; no division by Σw, 9 dB; stems mapped by
    // position, below 0 dB.
    @Test func theStemsMatchTheWholeTrackChain() async throws {
        let sampleRate = 44_100.0
        let frames = 132_300   // 3 s: 8 segments, the last one short and centred
        let url = try await EngineFixtures.writeMix(.m4a, sampleRate: sampleRate, frames: frames, in: directory,
                                              signal: EngineFixtures.offsetAndSwelling(sampleRate: sampleRate))
        let request = try EngineFixtures.request(for: url)
        let engine = try await EngineFixtures.engine("mixer")

        let separation = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request)

        // M4A is already at the model's rate: no converter on either leg.
        let report = try #require(await engine.lastRunReport)
        #expect(report.inputResamplerIsIdentity == true)
        #expect(report.predictions > 0)
        #expect(report.outputCopies == 0, "Core ML wrote into the engine's own arrays")
        let reference = try EngineFixtures.referenceSeparation(
            mix: try EngineFixtures.readMix(url), model: "mixer", contract: engine.contract)
        for stem in engine.stems {
            let measured = EngineFixtures.snrDB(reference: try #require(reference[stem]),
                                                test: try #require(separation.stems[stem]))
            print("[f4-metric] reference \(stem) = \(String(format: "%.1f", measured)) dB")
            #expect(measured >= 100, "\(stem): \(measured) dB")
        }
    }

    // Sum of the stems against the mix, `gains` stand-in (its source gains
    // sum to 1 in each branch). Measured: 57.0 dB for WAV 48 kHz, FLAC 48 kHz
    // and M4A 44.1 kHz alike. The gap to perfect is Demucs's own STFT framing
    // (`inverse(forward(x))` is short at every segment's edges; the NumPy
    // re-statement of the chain gives the same 57 dB), not the engine.
    // Nearest mutation measured: no division by Σw, 8.4 dB; one resampler
    // shared by the four stems fails the run (`.resamplingFailed`).
    @Test(arguments: [
        (EngineFixtures.MixFormat.wav, 48_000.0),
        (.flac, 48_000.0),
        (.m4a, 44_100.0),
    ])
    func stemsHaveTheMixsExactLengthAndSumBackToIt(format: EngineFixtures.MixFormat, writtenAt rate: Double) async throws {
        let frames = Int(rate * 4.3)
        let url = try await EngineFixtures.writeMix(format, sampleRate: rate, frames: frames, in: directory,
                                              signal: EngineFixtures.musicLike(sampleRate: rate, frames: frames))
        let request = try EngineFixtures.request(for: url)
        let engine = try await EngineFixtures.engine("gains")

        let separation = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request)

        // Exactly the mix's `AVAudioFile` length, in every stem and channel.
        let length = try AVAudioFile(forReading: url).length
        #expect(request.frameCount == length)
        for stem in engine.stems {
            #expect(separation.stems[stem]?.map { Int64($0.count) } == [length, length])
        }
        let report = try #require(await engine.lastRunReport)
        #expect(report.ending == .finished)
        #expect(report.framesDelivered == length)
        #expect(report.inputResamplerIsIdentity == (request.sampleRate == 44_100))
        #expect(report.predictions == report.segmentCount)

        // Progress: analysing first, monotonic, and 1.0 only after the last block.
        let fractions = separation.progress.compactMap { event -> Double? in
            if case .progress(_, let fraction) = event { return fraction } else { return nil }
        }
        #expect(separation.progress.first == .progress(.analysing, fraction: 0))
        #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(fractions.last == 1)
        #expect(fractions.dropLast().allSatisfy { $0 < 1 })
        #expect(separation.progressAfterLastBlock == separation.progress.count - 1)

        let mix = try EngineFixtures.readMix(url)
        let measured = EngineFixtures.snrDB(reference: EngineFixtures.double(mix),
                                            test: EngineFixtures.sum(separation.stems))
        print("[f4-metric] sum \(format) \(Int(rate)) = \(String(format: "%.1f", measured)) dB")
        #expect(measured >= 45, "\(measured) dB")
    }

    // Measured: exact (+∞ dB; scaling by 0.5 is exact in binary floating
    // point). Mutation measured: gain ignored, 0 dB.
    @Test func outputGainScalesEveryStem() async throws {
        let rate = 48_000.0
        let frames = 96_000
        let url = try await EngineFixtures.writeMix(.wav, sampleRate: rate, frames: frames, in: directory,
                                              signal: EngineFixtures.offsetAndSwelling(sampleRate: rate))
        let engine = try await EngineFixtures.engine("gains")
        let unity = try EngineFixtures.request(for: url)
        let half = try EngineFixtures.request(for: url, outputGain: 0.5)

        let full = try await EngineFixtures.collect(engine.separate(unity), engine: engine, request: unity)
        let halved = try await EngineFixtures.collect(engine.separate(half), engine: engine, request: half)

        for stem in engine.stems {
            let expected = try #require(full.stems[stem]).map { $0.map { Double($0) * 0.5 } }
            let measured = EngineFixtures.snrDB(reference: expected, test: try #require(halved.stems[stem]))
            print("[f4-metric] gain \(stem) = \(String(format: "%.1f", measured)) dB")
            #expect(measured >= 100, "\(stem): \(measured) dB")
        }
    }

    // MARK: Ending before the model loads

    @Test(arguments: [(0.0, true), (-61.0, true), (-59.0, false)])
    func aSilentTakeEndsAfterTheStatisticsPassWithoutLoadingTheModel(peakDBFS: Double, isSilent: Bool) async throws {
        let rate = 48_000.0
        let amplitude = peakDBFS == 0 ? 0 : Float(pow(10, peakDBFS / 20))
        // A 1 kHz tone: the peak is taken after the resampler, at the model's
        // rate, so the level must survive it.
        let url = try await EngineFixtures.writeMix(.wav, sampleRate: rate, frames: 48_000, in: directory) { _, frame in
            amplitude * Float(sin(2 * Double.pi * 1_000 * Double(frame) / rate + 0.3))
        }
        let probe = ModelProbe()
        let engine = try await EngineFixtures.engine("gains", probe: probe)
        let request = try EngineFixtures.request(for: url)
        let run = engine.separate(request)

        var events: [SeparationEvent] = []
        var failure: (any Error)?
        do {
            for try await event in run { events.append(event) }
        } catch {
            failure = error
        }

        if isSilent {
            #expect(failure as? SeparationError == .silentInput)
            #expect(events.allSatisfy { if case .progress(.analysing, _) = $0 { true } else { false } })
            #expect(probe.loads == 0)
        } else {
            #expect(failure == nil)
            #expect(probe.loads == 1)
        }
        #expect(await engine.isIdle)
    }

    @Test func aMixThatGrowsBetweenThePassesEndsWithInputChanged() async throws {
        let url = try await EngineFixtures.writeMix(.wav, sampleRate: 48_000, frames: 96_000, in: directory,
                                              signal: EngineFixtures.musicLike(sampleRate: 48_000, frames: 96_000))
        let probe = ModelProbe()
        let engine = try await EngineFixtures.engine("gains", probe: probe)
        let request = try EngineFixtures.request(for: url)
        let identity = FileIdentity(atPath: url.path)
        let run = engine.separate(request)

        var iterator = run.makeAsyncIterator()
        // Pull through the statistics pass, up to its closing progress event.
        while let event = try await iterator.next(),
              event != .progress(.analysing, fraction: CoreMLSeparationJob.analysisShare) {}
        try EngineFixtures.appendSilence(toWAV: url, frames: 4_800)
        #expect(FileIdentity(atPath: url.path) == identity)   // the same file, only longer

        await #expect(throws: SeparationError.inputChanged) { _ = try await iterator.next() }
        #expect(probe.loads == 0)
        #expect(await engine.isIdle)
    }

    @Test func aMixThatIsNotTheRequestedOneEndsWithInputChangedAtOpen() async throws {
        let signal = EngineFixtures.musicLike(sampleRate: 48_000, frames: 48_000)
        let url = try await EngineFixtures.writeMix(.wav, sampleRate: 48_000, frames: 48_000, in: directory, signal: signal)
        let other = try await EngineFixtures.writeMix(.wav, sampleRate: 48_000, frames: 48_000, in: directory, signal: signal)
        let engine = try await EngineFixtures.engine("gains")
        let measured = try EngineFixtures.request(for: url)

        let longer = SeparationRequest(mixURL: url, frameCount: measured.frameCount + 1, sampleRate: measured.sampleRate,
                                   channelCount: 2, mixIdentity: measured.mixIdentity)
        var replaced = measured
        replaced.mixIdentity = FileIdentity(atPath: other.path)

        for request in [longer, replaced] {
            var iterator = engine.separate(request).makeAsyncIterator()
            await #expect(throws: SeparationError.inputChanged) { _ = try await iterator.next() }
        }
        #expect(await engine.isIdle)
    }

    @Test func aModelThatContradictsTheInstalledContractIsRefusedAndReleased() async throws {
        // What the installer recorded says 50 % overlap; the model says 25 %.
        let installed = try StemModelContract(metadata: [
            "homerec.io": "cac-stft-htdemucs-v1", "homerec.sampleRate": "44100",
            "homerec.segmentFrames": "22050", "homerec.nfft": "4096", "homerec.hop": "1024",
            "homerec.overlap": "0.5", "homerec.sources": "drums,bass,other,vocals",
            "homerec.framing": "htdemucs",
        ])
        let url = try await EngineFixtures.writeMix(.wav, sampleRate: 48_000, frames: 48_000, in: directory,
                                              signal: EngineFixtures.musicLike(sampleRate: 48_000, frames: 48_000))
        let probe = ModelProbe()
        let engine = try await EngineFixtures.engine("gains", probe: probe, contract: installed)
        let request = try EngineFixtures.request(for: url)

        await #expect(throws: SeparationError.modelContractMismatch) {
            for try await _ in engine.separate(request) {}
        }
        #expect(probe.loads == 1)
        #expect(probe.modelsAlive == 0)
    }
}

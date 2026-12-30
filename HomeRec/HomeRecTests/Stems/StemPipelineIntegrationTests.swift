//
//  StemPipelineIntegrationTests.swift
//  HomeRecTests
//
//  The pieces of BL-189 working together, with nothing faked but time: a real
//  take file goes through the real queue, runner, performer, render job,
//  writer and Core ML engine (a committed stand-in, `.cpuOnly`) and comes out
//  as a committed stems folder beside the take. Then the interlock end to
//  end: a take that starts mid-attempt stops it, nothing is committed, the
//  engine is free before the take has finished starting, and the job
//  completes after the take, keeping the gain its first attempt chose.
//
//  Every take is synthetic and generated here; no audio is committed. The
//  10.5 s length is the shortest a take may be and still be split
//  (`StemsPolicy.minimumDuration` is 10 s, read from the file itself).
//

import Testing
import Foundation
import AVFoundation
@testable import HomeRec

@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct StemPipelineIntegrationTests {

    // MARK: Helpers

    /// The committed folder's audio, checked file by file against the take.
    private func expectStems(
        in folder: URL,
        of take: URL,
        takeFormat: AudioFormat,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> [StemKind: [[Float]]] {
        let mix = try AVAudioFile(forReading: take)
        // Names as the layout spells them, the same plan the runner made.
        let layout = try StemLayout.plan(forMix: take, stems: StemKind.standardSet, format: takeFormat)
        let format = layout.fileFormat
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(Set(names) == Set(layout.stems.map(layout.fileName(for:))), sourceLocation: sourceLocation)
        #expect(names.count == 4, sourceLocation: sourceLocation)

        var stems: [StemKind: [[Float]]] = [:]
        for stem in layout.stems {
            let url = folder.appendingPathComponent(layout.fileName(for: stem))
            let file = try AVAudioFile(forReading: url)
            #expect(file.length == mix.length, "\(stem)", sourceLocation: sourceLocation)
            #expect(file.fileFormat.sampleRate == mix.fileFormat.sampleRate, sourceLocation: sourceLocation)
            #expect(file.fileFormat.channelCount == 2, sourceLocation: sourceLocation)
            switch format {
            case .wav16:
                let header = try StemRenderFixtures.wavHeader(url)
                #expect(header.bits == 16, sourceLocation: sourceLocation)
                #expect(header.rate == Int(mix.fileFormat.sampleRate), sourceLocation: sourceLocation)
                let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)
                #expect(size.int64Value == 44 + mix.length * 4, sourceLocation: sourceLocation)
            case .flac24:
                let info = try StemRenderFixtures.flacStreamInfo(url)
                #expect(info.bits == 24, sourceLocation: sourceLocation)
                #expect(info.rate == Int(mix.fileFormat.sampleRate), sourceLocation: sourceLocation)
                #expect(info.frames == mix.length, sourceLocation: sourceLocation)
            }
            stems[stem] = try StemRenderFixtures.read(url)
        }
        return stems
    }

    /// Nothing is left that only an attempt in progress should have: no
    /// hidden folder, no cleanup entry in memory or on disk.
    private func expectNoTemporaryState(_ rig: StemPipelineRig, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(rig.temporaryFolders().isEmpty, sourceLocation: sourceLocation)
        #expect(rig.queue.pendingCleanup.isEmpty, sourceLocation: sourceLocation)
        await rig.queue.waitUntilSettled()
        #expect(try rig.files.readQueueFile().pendingCleanup.isEmpty, sourceLocation: sourceLocation)
    }

    // MARK: A take becomes stems

    // Sum of the committed, decoded stems against the decoded take, `gains`
    // stand-in. The engine alone measures 57.0 dB on this signal (Demucs's own
    // STFT framing at each segment's edges, see `CoreMLSeparationEngineTests`);
    // the writer adds 16-bit TPDF or 24-bit rounding on top. Measured here:
    // 56.7 dB for WAV and 56.8 dB for FLAC; the bar is about 10 dB under.
    // Mutation measured: the bass stem written as silence, 10.1 dB.
    @Test("A real take becomes a committed stems folder of four files at its exact length, rate and format, summing back to it",
          arguments: [AudioFormat.wav, .flac])
    func aTakeBecomesACommittedStemsFolder(_ format: AudioFormat) async throws {
        let started = ContinuousClock.now
        let rig = try await StemPipelineRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.enqueueTake(format)

        await rig.waitForOutcome("the job to be done")
        #expect(rig.queue.lastOutcome?.outcome == .done)
        let folders = rig.stemsFolders()
        let folder = try #require(folders.first)
        #expect(folders.count == 1)
        #expect(folder.lastPathComponent == take.deletingPathExtension().lastPathComponent + " stems")
        #expect(rig.queue.jobs.count == 1)
        #expect(rig.queue.jobs.first?.phase == .done(folderPath: folder.standardizedFileURL.path))
        #expect(rig.queue.jobs.first?.attempts == 1)
        try await expectNoTemporaryState(rig)

        let stems = try expectStems(in: folder, of: take, takeFormat: format)
        #expect(rig.performer.works.first?.layout.fileFormat == StemFileFormat.for(mix: format))
        let mix = try EngineFixtures.readMix(take)
        let sum = EngineFixtures.snrDB(reference: EngineFixtures.double(mix), test: EngineFixtures.sum(stems))
        print("[w2-metric] sum \(format.rawValue) = \(String(format: "%.1f", sum)) dB")
        #expect(sum >= 47, "\(sum) dB")

        // The engine ran once, to its end, and let go of everything.
        #expect(await rig.engine.lastRunReport?.ending == .finished)
        #expect(await rig.engine.isIdle)
        #expect(rig.models.loads == 1)
        await waitUntil("the model to be released") { rig.models.modelsAlive == 0 }
        // Progress rose to 1 without going back; no gain was needed.
        let progress = rig.performer.progress(ofAttempt: 0)
        #expect(progress.last == 1)
        #expect(progress == progress.sorted())
        #expect(rig.performer.gains(ofAttempt: 0).isEmpty)
        #expect(rig.queue.jobs.first?.gain == nil)
        #expect(rig.runner.maxConcurrentAttempts == 1)
        print("[w2-metric] wall \(format.rawValue) = \(ContinuousClock.now - started)")
    }

    /// The `identity` stand-in gives every stem about twice the take, which
    /// peaks near half of `level`.
    @Test("The log says how often the recording was split: once, or twice when a stem was too loud",
          arguments: [(Float(0.5), 1), (1.5, 2)])
    func theLogSaysHowManyRuns(level: Float, runs: Int) async throws {
        let rig = try await StemPipelineRig(standIn: "identity")
        defer { Task { await rig.tearDown() } }
        try await rig.enqueueTake(.wav, level: level)
        let job = try #require(rig.queue.jobs.first?.id)
        await rig.waitForOutcome("the job to be done")
        #expect(rig.queue.lastOutcome?.outcome == .done)
        #expect(rig.models.loads == runs)
        let line = try #require(try rig.files.logLines(about: job).first { $0.hasPrefix("stems.done ") })
        #expect(line.split(separator: " ").contains("runs=\(runs)"), "\(line)")
    }

    // MARK: The take always wins

    /// The `identity` stand-in gives every stem about twice the take, so this
    /// take clips: the first attempt measures, chooses a gain and starts the
    /// re-run, and the test holds the re-run's first prediction. A take then
    /// starts: the attempt is cancelled inside the transition, the engine
    /// winds down while the take is still starting, nothing is committed. When
    /// the take ends the job restarts from zero with the gain it kept, so it
    /// needs one engine run, not two, and commits.
    @Test("A take starting mid-attempt cancels it, commits nothing, frees the engine before the start completes; the job then completes with the gain it kept")
    func aTakeStartingMidAttemptWinsAndTheJobCompletesAfterIt() async throws {
        let started = ContinuousClock.now
        let rig = try await StemPipelineRig(standIn: "identity", gatedPredictions: true)
        defer { Task { await rig.tearDown() } }
        let predictions = try #require(rig.predictions)
        let models = rig.models
        // The re-run's first prediction: the second model load has happened.
        predictions.holdOnce { _ in models.loads >= 2 }
        // Each stem about twice a take peaking near 0.75: the first pass clips.
        let take = try await rig.enqueueTake(.wav, level: 1.5)

        await waitUntil("the re-run to be mid-segment", timeout: StemPipelineRig.engineTimeout) { predictions.isHolding }
        await waitUntil("the chosen gain to reach the queue") { rig.queue.jobs.first?.gain != nil }
        let kept = try #require(rig.queue.jobs.first?.gain)
        #expect(kept.model == EngineFixtures.model)
        #expect(kept.outputGain > 0.5 && kept.outputGain < 1)
        #expect(rig.performer.gains(ofAttempt: 0) == [kept.outputGain])
        await rig.queue.waitUntilSettled()
        #expect(try rig.files.readQueueFile().jobs.first?.gain == kept, "kept on disk before the re-run finished")
        #expect(rig.temporaryFolders().count == 1)

        final class Seen {
            var cancelledAtStart: Bool?
            var engineIdleDuringStart = false
            var attemptReturnedDuringStart = false
        }
        let seen = Seen()
        rig.controller.onStart = { [rig] in
            // Inside the take's start: the gate has already closed.
            seen.cancelledAtStart = rig.runner.isCurrentAttemptCancelled
            // A segment in flight is waited out, as Core ML's would be.
            predictions.release()
            // One segment's wind-down: bounded well inside the test's time
            // allowance, so a pause that never reaches the engine fails here.
            seen.engineIdleDuringStart = await rig.engineBecomesIdle(within: .seconds(60))
            await waitUntil("the attempt to return while the take starts", timeout: .seconds(60)) {
                rig.runner.currentAttempt == nil
            }
            seen.attemptReturnedDuringStart = rig.runner.currentAttempt == nil
        }
        try await rig.startTake()

        #expect(seen.cancelledAtStart == true, "cancelled inside the transition, before the controller was asked")
        #expect(seen.engineIdleDuringStart)
        #expect(seen.attemptReturnedDuringStart)
        #expect(await rig.engine.lastRunReport?.ending == .cancelled)
        await rig.waitForRunnerIdle()
        #expect(rig.stemsFolders().isEmpty, "nothing is committed")
        try await expectNoTemporaryState(rig)
        #expect(rig.queue.jobs.first?.attempts == 0, "an interrupted attempt is given back")
        #expect(rig.queue.jobs.first?.gain == kept, "the gain survives the pause")
        #expect(rig.queue.status(for: take) == .paused(.recording))
        #expect(rig.queue.lastOutcome == nil)
        #expect(models.loads == 2)

        await rig.stopTake()
        await rig.passResumeDelay()
        await rig.waitForOutcome("the restarted job to be done")

        #expect(rig.queue.lastOutcome?.outcome == .done)
        #expect(rig.performer.works.count == 2)
        #expect(rig.performer.works.last?.knownGain == kept.outputGain)
        #expect(rig.performer.works.last?.request.outputGain == kept.outputGain)
        #expect(models.loads == 3, "the restart skipped the measuring pass")
        #expect(rig.performer.gains(ofAttempt: 1).isEmpty)
        let folder = try #require(rig.stemsFolders().first)
        #expect(rig.stemsFolders().count == 1)
        #expect(rig.queue.jobs.first?.phase == .done(folderPath: folder.standardizedFileURL.path))
        try await expectNoTemporaryState(rig)

        // Gained, not clipped: every stem under the 16-bit ceiling, give or
        // take the one LSB of dither.
        let stems = try expectStems(in: folder, of: take, takeFormat: .wav)
        let peak = stems.values.flatMap { $0.flatMap { $0 } }.map(abs).max() ?? 0
        #expect(peak <= StemWriter.ceiling(for: .wav16) + 1.0001 / 32_767)
        #expect(peak > 0.9, "the gain brought the loudest stem up to the ceiling, not far under it")
        #expect(await rig.engine.isIdle)
        #expect(rig.runner.maxConcurrentAttempts == 1)
        print("[w2-metric] gain \(kept.outputGain) peak \(peak)")
        print("[w2-metric] wall interlock = \(ContinuousClock.now - started)")
    }
}

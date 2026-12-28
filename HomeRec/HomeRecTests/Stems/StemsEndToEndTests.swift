//
//  StemsEndToEndTests.swift
//  HomeRecTests
//
//  The feature as the app builds it, from a stop in the recorder to a folder of
//  stems beside the take: the wiring in `StemsComposition`, the installer fed
//  by the developer's launch arguments, and everything between. Then the four
//  things that may happen in the middle: a take, a quit, the model deleted in
//  the Finder, and the feature being off.
//
//  Takes are synthetic, and 10.5 s long because the shortest take that is split
//  is 10 s.
//

import AVFoundation
import Foundation
import Testing
@testable import HomeRec

#if DEBUG
@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct StemsEndToEndTests {

    /// The four committed files at the take's exact length, and how close they
    /// come to summing back to it.
    ///
    /// Each stem gets the take's own mean added back, as Demucs does, so S of
    /// them sum to `gain · (mix + (S - 1) · mean)`, not to the mix alone.
    private func sumBack(of take: URL, in folder: URL, format: AudioFormat, gain: Double = 1,
                         sourceLocation: SourceLocation = #_sourceLocation) throws -> Double {
        let mix = try EngineFixtures.double(EngineFixtures.readMix(take))
        let layout = try StemLayout.plan(forMix: take, stems: StemKind.standardSet, format: format)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(Set(names) == Set(layout.stems.map(layout.fileName(for:))), sourceLocation: sourceLocation)
        #expect(names.count == 4, sourceLocation: sourceLocation)
        var stems: [StemKind: [[Float]]] = [:]
        for stem in layout.stems {
            let audio = try StemRenderFixtures.read(folder.appendingPathComponent(layout.fileName(for: stem)))
            #expect(audio.map(\.count) == mix.map(\.count), "\(stem)", sourceLocation: sourceLocation)
            stems[stem] = audio
        }
        let frames = Double(mix[0].count)
        let mean = (mix[0].reduce(0, +) + mix[1].reduce(0, +)) / (2 * frames)
        let expected = mix.map { channel in channel.map { gain * ($0 + Double(stems.count - 1) * mean) } }
        return EngineFixtures.snrDB(reference: expected, test: EngineFixtures.sum(stems))
    }

    // Measured: 56.7 dB for both; the framing of the stand-in's
    // half-second segments is the limit. The bar is about 10 dB under.
    @Test("A take stopped in the recorder becomes four stems at its exact length, summing back to it",
          arguments: [AudioFormat.wav, .m4a])
    func aStoppedTakeBecomesStems(_ format: AudioFormat) async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try await rig.launch(installing: "gains")
        #expect(rig.models.modelReference?.hasPrefix("local@") == true)
        #expect(rig.recorder.onTakeFinalized != nil)

        let take = try await rig.writeTake(format)
        let before = try EngineFixtures.sha256(take)
        await rig.record(take, format: format)
        #expect(rig.queue.jobs.map(\.takePath) == [take.path], "queued before the stop returned")
        await rig.passDelaysAfterTake()
        await rig.waitForOutcome(.done)

        let folder = rig.stemsFolder(of: take)
        #expect(rig.stemsFolders == [folder.lastPathComponent])
        #expect(rig.queue.status(for: take) == .done(folder: folder))
        let sum = try sumBack(of: take, in: folder, format: format)
        print("[g4-metric] sum \(format.rawValue) = \(String(format: "%.1f", sum)) dB")
        #expect(sum >= 46, "\(sum) dB")

        #expect(try EngineFixtures.sha256(take) == before, "the take was written to")
        #expect(rig.temporaryFolders.isEmpty)
        await rig.queue.waitUntilSettled()
        #expect(try rig.readQueueFile().pendingCleanup.isEmpty)
        #expect(rig.files.headerReadCount == 1)
        #expect(rig.files.mainThreadCallCount == 0, "a file-system call ran on the main thread")
        #expect(rig.spy.modelsAlive == 0, "a model is still in memory")
        #expect(rig.performer.works.count == 1)

        let report = try #require(rig.diagnostics?())
        #expect(report.capability == .supported(.standard))
        #expect(report.modelReference == rig.models.modelReference)
        #expect(report.installState == rig.models.state)
        #expect(report.lastOutcome?.outcome == .done)
    }

    /// The gate and the delays, on one run: the take cancels the attempt
    /// inside its own start, nothing lands beside it, and the job starts over
    /// five seconds after it ends, not before.
    @Test("A take starting mid-job pauses it, and the job finishes after the take")
    func aTakeMidJobPausesIt() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        let predictions = try await GatedPrediction(standIn: "gains")
        rig.predictions = predictions
        try await rig.launch(installing: "gains")
        predictions.holdOnce { $0 >= 3 }
        let take = try await rig.recordTake()
        await rig.passDelaysAfterTake()
        await waitUntil("the job to be mid-segment", timeout: StemsAppRig.splitTimeout) { predictions.isHolding }
        #expect(rig.runner.attemptsStarted == 1)

        final class Seen {
            var cancelled: Bool?
            var mayInstall: Bool?
        }
        let seen = Seen()
        rig.controller.onStart = { [rig] in
            seen.cancelled = rig.runner.isCurrentAttemptCancelled
            seen.mayInstall = rig.models.mayStartWork
        }
        // Too short to be split itself.
        rig.controller.fileURL = rig.saveDirectory.appendingPathComponent("recording_second.wav")
        await rig.recorder.startRecording()
        #expect(rig.recorder.state == .recording, "the take started while a segment was still in flight")
        #expect(seen.cancelled == true, "cancelled inside the transition, before the controller was asked")
        #expect(seen.mayInstall == false, "and the installer was held in the same transition")
        #expect(predictions.isHolding)

        predictions.release()
        await waitUntil("the attempt to return", timeout: StemsAppRig.splitTimeout) {
            rig.runner.currentAttempt == nil && rig.runner.discardsInFlight == 0
        }
        #expect(rig.stemsFolders.isEmpty)
        #expect(rig.temporaryFolders.isEmpty)
        #expect(rig.queue.status(for: take) == .paused(.recording))

        rig.durationClock.advance(by: 3)
        await rig.recorder.stopRecording()
        await waitUntil("the delays after the take, the runner's and the installer's") { rig.clock.sleeperCount == 2 }
        rig.clock.advance(by: 4.9)
        await settle()
        #expect(rig.runner.attemptsStarted == 1, "started within five seconds of a take")
        #expect(!rig.models.mayStartWork)
        rig.clock.advance(by: 0.1)
        await rig.waitForOutcome(.done)

        #expect(rig.runner.attemptsStarted == 2)
        #expect(rig.runner.maxConcurrentAttempts == 1)
        #expect(rig.models.mayStartWork)
        #expect(rig.stemsFolders == [rig.stemsFolder(of: take).lastPathComponent])
        #expect(try sumBack(of: take, in: rig.stemsFolder(of: take), format: .wav) >= 46)
    }

    @Test("Quitting mid-job waits for nothing, and the next launch finishes the job")
    func quittingMidJob() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        let predictions = try await GatedPrediction(standIn: "gains")
        rig.predictions = predictions
        try await rig.launch(installing: "gains")
        predictions.holdOnce { $0 >= 3 }
        let take = try await rig.recordTake()
        await rig.passDelaysAfterTake()
        await waitUntil("the job to be mid-segment", timeout: StemsAppRig.splitTimeout) { predictions.isHolding }

        #expect(AppSafetyGates.isSafeToQuit(rig.recorder), "a job held up the quit")
        #expect(AppSafetyGates.isSafeToInstall(rig.recorder), "a job held up an update")
        rig.quit()
        #expect(rig.runner.isTerminating)
        #expect(rig.runner.isCurrentAttemptCancelled == true)
        #expect(predictions.isHolding, "the quit waited for the segment in flight")

        predictions.release()
        rig.predictions = nil
        await rig.startNextLaunch()
        let saved = try rig.readQueueFile()
        #expect(saved.jobs.map(\.takePath) == [take.path])
        #expect(saved.jobs.first?.attempts == 0, "the quit counted against the job")
        #expect(saved.pendingCleanup.count == 1, "the folder it left is not listed for a sweep")

        // The archive is installed already, so only the delay stands between.
        await rig.launch()
        await waitUntil("the model to be ready") { rig.models.isModelReady }
        #expect(rig.spy.compileCount == 1)
        await waitUntil("the launch delay") { rig.clock.nextDeadline == 10 }
        rig.clock.advance(by: 9.9)
        await settle()
        #expect(rig.runner.attemptsStarted == 0, "started within ten seconds of the launch")
        rig.clock.advance(by: 0.1)
        await rig.waitForOutcome(.done)
        #expect(try sumBack(of: take, in: rig.stemsFolder(of: take), format: .wav) >= 46)
    }

    /// The stems get their name before `queue.json` says so, and the app can
    /// end in between: a crash, a power cut, or a quit during the flush.
    /// `attempts` tells that from a folder this job had no part in.
    @Test("Stems finished as the app ended are found at the next launch, not made again", arguments: [1, 0])
    func endedBetweenTheRenameAndTheQueue(attempts: Int) async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try await rig.launch(installing: "gains")
        let take = try await rig.recordTake()
        await rig.passDelaysAfterTake()
        await rig.waitForOutcome(.done)
        await rig.startNextLaunch()

        var file = try rig.readQueueFile()
        #expect(file.jobs.count == 1)
        file.jobs[0].phase = .queued
        file.jobs[0].attempts = attempts
        file.lastOutcome = nil
        try JSONEncoder().encode(file).write(to: rig.queueFile)

        await rig.launch()
        await waitUntil("the model to be ready") { rig.models.isModelReady }
        await rig.passLaunchDelay()
        await rig.waitForOutcome(.done)

        let folder = rig.stemsFolder(of: take)
        let second = folder.lastPathComponent + " (1)"
        let names = try #require(rig.names(in: rig.saveDirectory))
        #expect(names.contains(second) == (attempts == 0))
        #expect(rig.queue.status(for: take) == .done(folder: attempts == 0
            ? rig.saveDirectory.appendingPathComponent(second, isDirectory: true) : folder))
        #expect(rig.temporaryFolders.isEmpty)
        #expect(try sumBack(of: take, in: folder, format: .wav) >= 46)
    }

    /// Noticed when the app comes forward. The job can't ever run, so it goes,
    /// with the reason a support report needs; the take is not touched.
    @Test("A model deleted by hand mid-job ends the job and turns the queue off")
    func theModelDeletedByHand() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        let predictions = try await GatedPrediction(standIn: "gains")
        rig.predictions = predictions
        try await rig.launch(installing: "gains")
        predictions.holdOnce { $0 >= 3 }
        let take = try await rig.recordTake()
        await rig.passDelaysAfterTake()
        await waitUntil("the job to be mid-segment", timeout: StemsAppRig.splitTimeout) { predictions.isHolding }

        try FileManager.default.removeItem(at: rig.modelsFolder.appending(path: "local"))
        await settle()
        #expect(rig.models.isModelReady, "nobody has looked yet")
        rig.activate()
        await waitUntil("the model to be missed") { rig.models.state == .unavailable }
        #expect(rig.queue.jobs.isEmpty)
        #expect(!rig.queue.isEnabled)
        #expect(rig.queue.lastOutcome?.outcome == .cancelled)
        #expect(rig.queue.lastOutcome?.reason == "model")
        #expect(rig.runner.isCurrentAttemptCancelled == true)

        // The attempt still holds its model: one replacing it must wait.
        #expect(!rig.models.installLocalArchive(try rig.localArchive("bands")), "installed beside a running attempt")
        predictions.release()
        await waitUntil("the attempt to return", timeout: StemsAppRig.splitTimeout) {
            rig.runner.liveAttempts == 0 && rig.runner.discardsInFlight == 0
        }
        #expect(rig.stemsFolders.isEmpty)
        #expect(rig.temporaryFolders.isEmpty)
        #expect(FileManager.default.fileExists(atPath: take.path))

        let next = try await rig.recordTake()
        #expect(rig.queue.status(for: next) == .none)

        // A developer session is on whenever it has a model. At a first launch
        // the store may say "none" before the install, and that turned the
        // queue off just as this did.
        #expect(rig.models.installLocalArchive(try rig.localArchive("bands")))
        // The gate is closed for the delay after that take.
        await waitUntil("the installer's delay") { rig.clock.sleeperCount > 0 }
        rig.clock.advance(by: 5)
        await waitUntil("the new model", timeout: ModelInstallRig.coreMLTimeout) { rig.models.isModelReady }
        #expect(rig.queue.isEnabled)
    }

    /// The engine is built for each attempt from the model installed then.
    @Test("A model replaced between two takes is the one the second take is split with")
    func aReplacedModelIsUsedByTheNextAttempt() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try await rig.launch(installing: "gains")
        let first = rig.models.modelReference
        try await rig.recordTake()
        await rig.passDelaysAfterTake()
        await waitUntil("the first job to be done", timeout: StemsAppRig.splitTimeout) {
            rig.queue.lastOutcome?.outcome == .done && rig.runner.liveAttempts == 0
        }

        #expect(rig.models.installLocalArchive(try rig.localArchive("bands")))
        await waitUntil("the new model", timeout: ModelInstallRig.coreMLTimeout) {
            rig.models.isModelReady && rig.models.modelReference != first
        }
        let take = try await rig.recordTake()
        await rig.passDelaysAfterTake(5)
        await waitUntil("the second job to be done", timeout: StemsAppRig.splitTimeout) {
            if case .done = rig.queue.status(for: take) { true } else { false }
        }

        #expect(rig.performer.works.map(\.engine.model.description) == [first, rig.models.modelReference])
    }

    // MARK: Off

    @Test("With the feature off, a take leaves nothing but its own file", arguments: [true, false])
    func theFeatureOff(connectsFirst: Bool) async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try rig.nameArchive("gains")
        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        if connectsFirst { rig.delegate.connectStems(to: rig.recorder) }
        rig.compose(isEnabled: false)
        if !connectsFirst { rig.delegate.connectStems(to: rig.recorder) }

        let take = try await rig.recordTake()
        rig.activate()
        await settle()

        #expect(rig.delegate.stemsComponents == nil)
        #expect(rig.recorder.onTakeFinalized == nil)
        #expect(rig.diagnostics == nil)
        #expect(rig.monitor.subscriptionCount == 0)
        #expect(rig.names(in: rig.saveDirectory) == [take.lastPathComponent])
        #expect(rig.names(in: rig.appDataFolder) == nil)
        #expect(rig.devLines.isEmpty)
    }

    /// Built, as a later release will be for everyone, but not turned on.
    @Test("Built but not turned on, a take is not queued and nothing is written")
    func builtButNotTurnedOn() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        #expect(!rig.queue.isEnabled)
        let take = try await rig.recordTake()
        await rig.queue.waitUntilSettled()
        #expect(rig.queue.jobs.isEmpty)
        #expect(rig.names(in: rig.saveDirectory) == [take.lastPathComponent])
        #expect(rig.names(in: rig.appDataFolder) == nil)
        #expect(rig.spy.loadCount == 0)
    }
}
#endif

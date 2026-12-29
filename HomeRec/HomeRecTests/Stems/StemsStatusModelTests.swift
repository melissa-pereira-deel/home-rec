//
//  StemsStatusModelTests.swift
//  HomeRecTests
//
//  The line under a recording, over the real queue: which recording it speaks
//  of, when it changes, and what its buttons do. The Settings side needs a
//  whole launch, and is in `StemsStatusWiringTests`.
//

import Combine
import Foundation
import Observation
import Testing
@testable import HomeRec

/// The status model over a loaded queue, with no launch and no model file.
@MainActor
private final class LineRig {
    let harness: StemJobQueueHarness
    let queue: StemJobQueue
    let runner = SpyStemJobRunner()
    let store = TemporaryModelStore()
    let lastRecording = CurrentValueSubject<URL?, Never>(nil)
    let status: StemsStatusModel
    private let answers: Answers

    private final class Answers { var canSplitStems = true }
    var canSplitStems: Bool {
        get { answers.canSplitStems }
        set { answers.canSplitStems = newValue; status.refresh() }
    }

    init(loading file: StemQueueFile? = nil, showing url: URL? = nil, harness: StemJobQueueHarness? = nil) async throws {
        let harness = try harness ?? StemJobQueueHarness()
        self.harness = harness
        if let file { try harness.writeQueueFile(file) }
        queue = harness.makeQueue()
        queue.runner = runner
        let answers = Answers()
        self.answers = answers
        let models = ModelManager(store: store.store, catalog: .shipped,
                                  downloader: ModelDownloader(store: store.store, environment: .live),
                                  notificationCenter: NotificationCenter())
        status = StemsStatusModel(
            models: models, queue: queue,
            preference: StemsStatusModel.Preference(isOn: { true }, set: { _ in }),
            canSplitStems: { answers.canSplitStems },
            openURL: { _ in Issue.record("nothing here opens a page") },
            isAppActive: { true },
            announce: { Issue.record("announced: \($0)") }
        )
        status.bind(recordingGate: Just(true).eraseToAnyPublisher(), isQuitting: { false })
        status.follow(lastRecording: lastRecording)
        lastRecording.send(url)
        await queue.load()
        await settle()
    }

    func cleanUp() {
        harness.cleanUp()
        store.cleanup()
    }

    /// Ends a take, which the recorder then shows.
    func finishTake() async throws -> URL {
        let url = try await harness.finalizeNewTake(into: queue)
        lastRecording.send(url)
        await settle()
        return url
    }

    func beginAttempt(on url: URL) throws -> StemAttempt {
        let job = try #require(queue.jobs.last { $0.takePath == StemPath.canonical(url) })
        return try #require(queue.beginAttempt(jobID: job.id))
    }

    func finish(_ attempt: StemAttempt, with result: StemAttemptResult) async {
        queue.finishAttempt(attempt, with: result)
        await settle()
    }
}

/// Whether what `read` reads changes, from now until the first time it does.
@MainActor
private final class ChangeWatch {
    private(set) var hasChanged = false

    init(_ read: () -> Void) {
        withObservationTracking(read) { [weak self] in
            MainActor.assumeIsolated { self?.hasChanged = true }
        }
    }
}

@MainActor
struct StemsStatusModelTests {
    private let folder = URL(fileURLWithPath: "/tmp/recording stems", isDirectory: true)

    // MARK: - Following a job

    @Test("The line goes from waiting through each percent and pause to nothing, and leaves the folder")
    func followsTheJob() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        #expect(rig.status.recording == .nothing)

        let take = try await rig.finishTake()
        #expect(rig.status.line == .waiting(for: .itsTurn))

        let attempt = try rig.beginAttempt(on: take)
        rig.queue.reportProgress(0.349, for: attempt)
        await settle()
        #expect(rig.status.line?.text == "Stems 34%")

        rig.queue.setPauseReasons([.battery])
        await settle()
        #expect(rig.status.line == .paused(.battery))
        rig.queue.setPauseReasons([])
        await settle()
        #expect(rig.status.line?.text == "Stems 34%")
        #expect(rig.status.savedFolder == nil)

        await rig.finish(attempt, with: .done(folder: folder))
        #expect(rig.status.line == nil)
        #expect(rig.status.savedFolder?.path == folder.path)
    }

    @Test("The percentage never goes back within an attempt, and starts again with the next")
    func percentNeverGoesBack() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        let take = try await rig.finishTake()
        let first = try rig.beginAttempt(on: take)
        rig.queue.reportProgress(0.4, for: first)
        rig.queue.reportProgress(0.38, for: first)
        await settle()
        #expect(rig.status.line == .making(StemsPercent(fraction: 0.4)))

        await rig.finish(first, with: .interrupted)
        let second = try rig.beginAttempt(on: take)
        rig.queue.reportProgress(0.05, for: second)
        await settle()
        #expect(rig.status.line == .making(StemsPercent(fraction: 0.05)))
    }

    /// Without waiting for anything: the name and the line under it are drawn
    /// together, and one from each recording would be a lie.
    @Test("Another recording's job never shows under the one on show, not even for a moment")
    func belongsToTheRecordingOnShow() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        let first = try await rig.finishTake()
        let attempt = try rig.beginAttempt(on: first)
        rig.queue.reportProgress(0.5, for: attempt)
        await settle()
        #expect(rig.status.line?.text == "Stems 50%")

        // A microphone take, say: on show, and never queued.
        let second = try rig.harness.makeTakeFile()
        rig.lastRecording.send(second)
        #expect(rig.status.recording == .nothing)
        rig.queue.reportProgress(0.6, for: attempt)
        await settle()
        #expect(rig.status.recording == .nothing)

        rig.lastRecording.send(nil)
        #expect(rig.status.recording == .nothing)
        rig.lastRecording.send(first)
        #expect(rig.status.line?.text == "Stems 60%")
    }

    @Test("Waiting names another recording only when there is one ahead")
    func waitingBehindAnother() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        let first = try await rig.finishTake()
        _ = try await rig.finishTake()
        #expect(rig.status.line == .waiting(for: .anotherRecording))

        let attempt = try rig.beginAttempt(on: first)
        await settle()
        #expect(rig.status.line == .waiting(for: .anotherRecording))
        // A pause holds the one ahead; this one is still only waiting.
        rig.queue.setPauseReasons([.battery])
        await settle()
        #expect(rig.status.line == .waiting(for: .anotherRecording))
        rig.queue.setPauseReasons([])

        await rig.finish(attempt, with: .done(folder: folder))
        #expect(rig.status.line == .waiting(for: .itsTurn))
    }

    @Test("A waiting recording waits for the setup first, then for another recording, and otherwise for nothing", arguments: [
        (.waitingForRecording, .setup, .setup),
        (.downloading(received: 0, total: 1), .setup, .setup),
        (.preparing, .setup, .setup),
        (.failed(.offline), .failedSetup(.noConnection), .failedSetup(.noConnection)),
        (.failed(.downloadNotAvailable), .failedSetup(.downloadNotAvailable), .failedSetup(.downloadNotAvailable)),
        (.installed(version: "1"), .anotherRecording, .itsTurn),
    ] as [(ModelInstallState, StemsWait, StemsWait)])
    func whyItWaits(model: ModelInstallState, behindAnother: StemsWait, next: StemsWait) {
        #expect(StemsWait(model: model, isBehindAnother: true) == behindAnother)
        #expect(StemsWait(model: model, isBehindAnother: false) == next)
    }

    /// Every pause but the recording's own, with which nothing is shown.
    @Test("A pause is named once the model is ready, and until then the recording waits for the setup",
          arguments: StemsPauseReason.allCases)
    func pausedDuringSetup(_ reason: StemsPauseReason) {
        func shown(_ wait: StemsWait) -> StemsRecordingStatus {
            StemsRecordingStatus(job: .paused(reason), waitingFor: wait, canSplitStems: true)
        }
        for wait in [StemsWait.setup, .failedSetup(.download)] {
            #expect(shown(wait) == (reason == .recording ? .nothing : .line(.waiting(for: wait))))
        }
        for wait in [StemsWait.itsTurn, .anotherRecording] {
            if case .line(.paused) = shown(wait) {} else { #expect(reason == .recording) }
        }
    }

    /// It failed because the model wouldn't load. Said of the recording, Try
    /// again would only change the words.
    @Test("A split that failed with its model says what is wrong with the model; any other failure is the recording's own")
    func failedWithItsModel() {
        func shown(_ failure: StemsFailure, _ wait: StemsWait) -> StemsRecordingStatus {
            StemsRecordingStatus(job: .failed(failure), waitingFor: wait, canSplitStems: true)
        }
        for problem in [StemsModelProblem.download, .noConnection, .downloadNotAvailable] {
            #expect(shown(.engine, .failedSetup(problem)) == .line(.waiting(for: .failedSetup(problem))))
            #expect(shown(.writeFailed, .failedSetup(problem)) == .line(.failed))
        }
        for wait in [StemsWait.setup, .anotherRecording, .itsTurn] { #expect(shown(.engine, wait) == .line(.failed)) }
    }

    @Test("A recording whose drive is away isn't the one being waited for")
    func waitingBehindOneThatIsAway() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        let stick = rig.harness.root.appendingPathComponent("Stick", isDirectory: true)
        try FileManager.default.createDirectory(at: stick, withIntermediateDirectories: true)
        _ = try await rig.harness.finalizeNewTake(into: rig.queue, in: stick)
        let take = try await rig.finishTake()
        #expect(rig.status.line == .waiting(for: .anotherRecording))

        rig.harness.probe.setUnplugged(true, drive: stick)
        #expect(await rig.queue.nextJobForAttempt()?.takePath == StemPath.canonical(take))
        await settle()
        #expect(rig.status.line == .waiting(for: .itsTurn))
    }

    @Test("A Mac that can't split stems shows no line for a job it was given")
    func unsupportedShowsNoLine() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        _ = try await rig.finishTake()
        #expect(rig.status.line != nil)
        rig.canSplitStems = false
        #expect(rig.status.recording == .nothing)
        #expect(rig.status.settings == .hidden)
    }

    // MARK: - Redrawing

    @Test("Progress inside one percent redraws nothing, and the next percent does")
    func redrawsOnlyForAVisibleChange() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        let take = try await rig.finishTake()
        let attempt = try rig.beginAttempt(on: take)
        rig.queue.reportProgress(0.34, for: attempt)
        await settle()

        let line = ChangeWatch { _ = rig.status.line }
        let settings = ChangeWatch { _ = rig.status.settings }
        for step in 1...50 {
            rig.queue.reportProgress(0.34 + Double(step) * 0.0001, for: attempt)
            if step.isMultiple(of: 10) { await settle() }
        }
        #expect(!line.hasChanged)

        rig.queue.reportProgress(0.351, for: attempt)
        await waitUntil("the next percent") { rig.status.line?.text == "Stems 35%" }
        #expect(line.hasChanged)
        #expect(!settings.hasChanged, "a percent on the line redraws Settings")
    }

    // MARK: - Finishing

    @Test("Finished stems are announced once, whichever surface asks first")
    func announcedOnce() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        let take = try await rig.finishTake()
        let attempt = try rig.beginAttempt(on: take)
        await settle()
        #expect(rig.status.savedCount == 0)
        #expect(rig.status.claimSavedAnnouncement() == nil)

        await rig.finish(attempt, with: .done(folder: folder))
        #expect(rig.status.savedCount == 1)
        #expect(rig.status.claimSavedAnnouncement() == "Stems saved")
        #expect(rig.status.claimSavedAnnouncement() == nil)
        rig.status.refresh()
        #expect(rig.status.savedCount == 1)
        #expect(rig.status.claimSavedAnnouncement() == nil)
    }

    @Test("An announcement nobody made is gone once another recording is on show")
    func announcementDoesNotOutliveTheRecording() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        let take = try await rig.finishTake()
        await rig.finish(try rig.beginAttempt(on: take), with: .done(folder: folder))
        #expect(rig.status.savedCount == 1)
        rig.lastRecording.send(try rig.harness.makeTakeFile())
        #expect(rig.status.claimSavedAnnouncement() == nil)
    }

    /// The queue keeps the finished job when the recording on show was never
    /// queued, as a microphone take isn't, and forgets it when it was.
    @Test("Another recording's finished stems are not announced", arguments: [true, false])
    func othersAreNotAnnounced(isShownOneQueued: Bool) async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        let first = try await rig.finishTake()
        if isShownOneQueued {
            _ = try await rig.finishTake()
        } else {
            rig.lastRecording.send(try rig.harness.makeTakeFile())
        }
        await rig.finish(try rig.beginAttempt(on: first), with: .done(folder: folder))
        #expect(rig.status.savedCount == 0)
        #expect(rig.status.savedFolder == nil)
    }

    /// The finished job is remembered for Show in Finder. It is no news.
    @Test("Stems finished in an earlier launch keep their folder and are not announced")
    func restoredStemsAreNotAnnounced() async throws {
        let harness = try StemJobQueueHarness()
        let take = try harness.makeTakeFile()
        // A real one: the queue forgets stems whose folder has gone.
        let folder = harness.saveDirectory.appendingPathComponent("recording stems", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let job = StemJob(id: UUID(), takePath: StemPath.canonical(take), identity: FileIdentity(atPath: take.path),
                          formatRawValue: "wav", enqueuedAt: Date(), attempts: 1,
                          phase: .done(folderPath: folder.path), gain: nil)
        let rig = try await LineRig(loading: StemQueueFile(jobs: [job]), showing: take, harness: harness)
        defer { rig.cleanUp() }
        #expect(rig.status.savedFolder?.path == folder.path)
        #expect(rig.status.savedCount == 0)
        #expect(rig.status.claimSavedAnnouncement() == nil)
    }

    // MARK: - The buttons

    @Test("The ✕ gives up this recording's stems and no other's")
    func cancelIsForThisRecordingOnly() async throws {
        let rig = try await LineRig()
        defer { rig.cleanUp() }
        let first = try await rig.finishTake()
        let attempt = try rig.beginAttempt(on: first)
        _ = try await rig.finishTake()

        rig.status.cancelStems()
        #expect(rig.status.recording == .nothing, "the line must go with the click")
        #expect(rig.queue.jobs.map(\.takePath) == [StemPath.canonical(first)])
        #expect(rig.runner.cancelled.isEmpty)

        rig.lastRecording.send(first)
        rig.status.cancelStems()
        #expect(rig.queue.jobs.isEmpty)
        #expect(rig.runner.cancelled == [attempt])
        #expect(rig.status.savedCount == 0)
    }

    private func rigWithAFailure(_ failure: StemsFailure = .engine) async throws -> (LineRig, URL) {
        let rig = try await LineRig()
        let take = try await rig.finishTake()
        await rig.finish(try rig.beginAttempt(on: take), with: .failed(failure))
        return (rig, take)
    }

    @Test("A failure stays until the ✕")
    func failureIsDismissed() async throws {
        let (rig, _) = try await rigWithAFailure()
        defer { rig.cleanUp() }
        rig.queue.setPauseReasons([.battery])
        rig.queue.setPauseReasons([])
        await settle()
        #expect(rig.status.line == .failed)
        rig.status.cancelStems()
        #expect(rig.status.recording == .nothing)
        #expect(rig.queue.jobs.isEmpty)
    }

    @Test("A failure stays until Try again, which queues the recording at once")
    func failureIsRetried() async throws {
        let (rig, take) = try await rigWithAFailure(.insufficientSpace(requiredBytes: 1_200_000_000))
        defer { rig.cleanUp() }
        #expect(rig.status.line == .noSpace(requiredBytes: 1_200_000_000))
        let wakes = rig.runner.runnableCount
        rig.status.tryStemsAgain()
        #expect(rig.status.line == .waiting(for: .itsTurn))
        #expect(rig.runner.runnableCount == wakes + 1)

        await rig.finish(try rig.beginAttempt(on: take), with: .done(folder: folder))
        #expect(rig.status.savedCount == 1)
    }

    @Test("A failure stays until the next recording")
    func failureGivesWayToTheNextRecording() async throws {
        let (rig, _) = try await rigWithAFailure()
        defer { rig.cleanUp() }
        rig.lastRecording.send(try rig.harness.makeTakeFile())
        #expect(rig.status.recording == .nothing)
    }
}

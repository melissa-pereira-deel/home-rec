//
//  StemJobQueueTests.swift
//  HomeRecTests
//
//  The persisted stems queue: what becomes a job, what survives a relaunch,
//  what a relaunch cleans up, what Stems off forgets, which jobs are refused
//  when an attempt would start, how attempts are counted, and the per-take
//  status the UI binds to. Also that none of it makes a file-system call on
//  the main actor, and that a hung volume costs the queue, never the take.
//
//  Every test runs against its own temporary save folder and app data
//  folder, with real files for takes so `FileIdentity` behaves as on a
//  user's disk. No sleeps: tests wait on the queue's own settle point.
//

import Testing
import Foundation
@testable import HomeRec

@MainActor
struct StemJobQueueTests {

    private let modelA = SeparationModelID(id: "cac-stft-htdemucs-v1", version: "1")
    private let modelB = SeparationModelID(id: "cac-stft-htdemucs-v1", version: "2")

    // MARK: - Enqueue

    @Test("An eligible take becomes one job, confirmed and written off the main actor")
    func eligibleTakeIsPersisted() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()

        let url = try await h.finalizeNewTake(into: queue)

        #expect(queue.jobs.count == 1)
        let file = try h.readQueueFile()
        #expect(file.schema == 1)
        #expect(file.jobs.map(\.takePath) == [url.path])
        #expect(file.jobs.first?.identity == FileIdentity(atPath: url.path))
        #expect(file.jobs.first?.format == .wav)
        #expect(file.jobs.first?.phase == .queued)
        #expect(queue.status(for: url) == .queued)
        #expect(h.probe.mainThreadCallCount == 0)
    }

    struct RefusalRow: Sendable, CustomTestStringConvertible {
        let name: String
        let kind: AudioSourceKind
        let duration: TimeInterval
        let enabled: Bool
        let modelInstalled: Bool
        var testDescription: String { name }
    }

    nonisolated static let refusals: [RefusalRow] = [
        .init(name: "microphone", kind: .microphone, duration: 60, enabled: true, modelInstalled: true),
        .init(name: "9.9 s", kind: .systemAll, duration: 9.9, enabled: true, modelInstalled: true),
        .init(name: "Stems off", kind: .systemAll, duration: 60, enabled: false, modelInstalled: true),
        .init(name: "no model installed", kind: .app, duration: 60, enabled: true, modelInstalled: false),
    ]

    /// The cheap checks run first, on values alone: a refused take costs no
    /// file-system call at all.
    @Test("Ineligible takes enqueue nothing, write nothing and read nothing", arguments: refusals)
    func ineligibleTakeEnqueuesNothing(_ row: RefusalRow) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        h.modelInstalled = row.modelInstalled
        let queue = await h.makeLoadedQueue(isEnabled: row.enabled)
        let url = try h.makeTakeFile()

        queue.takeDidFinalize(h.take(at: url, sourceKind: row.kind, duration: row.duration))
        await queue.waitUntilSettled()

        #expect(queue.jobs.isEmpty)
        #expect(!h.exists(h.queueFileURL))
        #expect(h.probe.identityReadCount == 0)
    }

    /// What is refused for another reason while Stems is on is in `refusals`.
    @Test("Stems counts as the recording stops: turned on before that it is a job, turned off before that it isn't")
    func settingCountsAtStop() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        rig.holdDownloadsHalfway()
        await rig.launch()
        try await rig.recordTake()
        #expect(rig.queue.jobs.isEmpty)

        let turnedOn = try await rig.recordTake { rig.agreeToTheDownload() }
        #expect(rig.queue.jobs.map(\.takePath) == [turnedOn.path])

        try await rig.recordTake {
            rig.status.chooseOff(in: .settings)
            rig.status.confirmOff()
        }
        #expect(rig.storedPreference == false)
        #expect(rig.queue.jobs.isEmpty)
        #expect(rig.files.mainThreadCallCount == 0)
    }

    @Test("Recordings that stop while the model is waited for, downloaded or set up are jobs, and are split once it is ready",
          .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
    func takesDuringSetupBecomeJobs() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        let offer = DownloadHarness(payload: try Data(contentsOf: StemFixtures.url(of: "standin-gains.aar")))
        rig.offer = offer
        rig.holdDownloadsHalfway()
        await rig.launch()
        let whileWaiting = try await rig.recordTake {
            rig.agreeToTheDownload()
            #expect(rig.models.state == .waitingForRecording)
        }
        #expect(rig.queue.jobs.map(\.takePath) == [whileWaiting.path])
        await waitUntil("the transfer") { offer.server.pauses == 1 }

        let whileDownloading = try await rig.recordTake()
        #expect(rig.queue.jobs.map(\.takePath) == [whileWaiting.path, whileDownloading.path])
        let whileSettingUp = try await rig.recordTake {
            offer.server.release()
            await waitUntil("the setting up") { rig.models.state == .preparing }
        }
        #expect(rig.models.state == .preparing)
        #expect(rig.queue.jobs.map(\.takePath) == [whileWaiting.path, whileDownloading.path, whileSettingUp.path])
        await waitUntil("the line") { rig.status.line == .waiting(for: .setup) }

        await rig.passDelaysAfterTake()
        await waitUntil("all to be split", timeout: StemsAppRig.splitTimeout) { rig.status.savedFolder != nil }
        #expect(rig.models.isModelReady)
        for take in [whileWaiting, whileDownloading, whileSettingUp] {
            #expect(rig.names(in: rig.stemsFolder(of: take))?.count == 4)
        }
        #expect(rig.files.mainThreadCallCount == 0)
    }

    /// The recorder reads the file's identity as it creates it. Where that
    /// failed, nothing could tell the take from another file at its path.
    @Test("A take whose file the recorder never identified is refused, though a file is there")
    func unidentifiedTakeIsRefused() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try h.makeTakeFile()

        queue.takeDidFinalize(FinalizedTake(url: url, file: nil, format: .wav, sourceKind: .systemAll, duration: 60))
        await queue.waitUntilSettled()

        #expect(queue.jobs.isEmpty)
        #expect(!h.exists(h.queueFileURL))
        #expect(h.probe.identityReadCount == 0)
    }

    /// A hung network volume: the take's identity read never answers. The
    /// hook still returns at once with a provisional job that can't run, and
    /// the job is confirmed when the volume answers.
    @Test("A hung volume never blocks the hook; the job is confirmed when it answers")
    func hungVolumeNeverBlocksTheHook() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try h.makeTakeFile()
        h.probe.hold()

        queue.takeDidFinalize(h.take(at: url))

        #expect(queue.jobs.count == 1)
        #expect(queue.jobs.first?.identity == nil)
        #expect(queue.status(for: url) == .queued)
        #expect(await queue.nextJobForAttempt() == nil, "a provisional job never runs")
        #expect(h.probe.mainThreadCallCount == 0)

        h.probe.release()
        await queue.waitUntilSettled()

        #expect(queue.jobs.first?.identity == FileIdentity(atPath: url.path))
        #expect(try h.readQueueFile().jobs.first?.identity == FileIdentity(atPath: url.path))
        #expect(await queue.nextJobForAttempt()?.takePath == url.path)
        #expect(h.probe.mainThreadCallCount == 0)
    }

    @Test("A take whose file is gone, or whose volume is too slow, is dropped")
    func unreadableTakeIsDropped() async throws {
        let probe = FileSystemProbe(identityTimeout: 0.5)
        let h = try StemJobQueueHarness(probe: probe)
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()

        let gone = try h.makeTakeFile()
        let take = h.take(at: gone)
        try FileManager.default.removeItem(at: gone)
        queue.takeDidFinalize(take)
        #expect(queue.jobs.count == 1)
        await queue.waitUntilSettled()
        #expect(queue.jobs.isEmpty)
        #expect(queue.lastOutcome?.outcome == .skipped)

        let slow = try h.makeTakeFile()
        probe.hold()
        queue.takeDidFinalize(h.take(at: slow))
        let id = try #require(queue.jobs.first?.id)
        await queue.waitUntilSettled()
        #expect(queue.jobs.isEmpty)
        #expect(try h.readQueueFile().jobs.isEmpty)
        #expect(try h.logLines(about: id).contains { $0.contains("stems.skip") })
    }

    /// The owner's rule: only takes that finish after Stems is turned on.
    @Test("A take finished while Stems was off is never picked up by turning it on")
    func takeFinishedBeforeSwitchOnIsNeverEnqueued() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue(isEnabled: false)
        let early = try await h.finalizeNewTake(into: queue)

        queue.setEnabled(true)
        #expect(queue.jobs.isEmpty)

        let late = try await h.finalizeNewTake(into: queue)
        #expect(queue.jobs.map(\.takePath) == [late.path])
        #expect(queue.status(for: early) == .none)
    }

    @Test("The hook never calls the runner; a confirmed identity and a retry do, later")
    func hookDoesNotCallRunner() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let runner = SpyStemJobRunner()
        queue.runner = runner
        let url = try h.makeTakeFile()

        queue.takeDidFinalize(h.take(at: url))
        #expect(runner.runnableCount == 0)
        await queue.waitUntilSettled()
        #expect(runner.runnableCount == 1)

        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attempt, with: .failed(.engine))
        queue.retry(mix: url)
        #expect(runner.runnableCount == 2)
    }

    @Test("Past 50 jobs the oldest waiting job is dropped")
    func capacityDropsOldestQueued() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        var urls: [URL] = []
        for _ in 0..<51 { urls.append(try await h.finalizeNewTake(into: queue)) }

        #expect(queue.jobs.count == StemsPolicy.maximumJobs)
        #expect(queue.jobs.first?.takePath == urls[1].path)
        #expect(queue.jobs.last?.takePath == urls[50].path)
        #expect(try h.readQueueFile().jobs.count == 50)
        #expect(queue.lastOutcome?.reason == "limit")
    }

    // MARK: - Persistence

    @Test("A relaunch restores jobs in FIFO order with their identity, attempts and gain")
    func persistenceRoundTrip() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let first = await h.makeLoadedQueue()
        let a = try await h.finalizeNewTake(into: first)
        let b = try await h.finalizeNewTake(into: first)
        let attempt = try #require(first.beginAttempt(jobID: first.jobs[0].id))
        first.storeOutputGain(0.8125, model: modelA, forJob: first.jobs[0].id)
        first.finishAttempt(attempt, with: .retryableFailure)
        await first.waitUntilSettled()

        let second = await h.makeLoadedQueue()

        #expect(second.jobs == first.jobs)
        #expect(second.jobs.map(\.takePath) == [a.path, b.path])
        // Full-precision dates: a rounded creation date would look like a
        // different file and drop every job.
        #expect(second.jobs[0].identity == FileIdentity(atPath: a.path))
        #expect(second.jobs[0].attempts == 1)
        #expect(second.outputGain(forJob: second.jobs[0].id, model: modelA) == 0.8125)
        #expect(second.currentAttempt == nil, "an attempt never survives a relaunch")
    }

    @Test("A corrupt file gives an empty queue and is rewritten")
    func corruptFileIsReplaced() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        try h.writeRawQueueFile("{ this is not json")

        let queue = await h.makeLoadedQueue()
        await queue.waitUntilSettled()

        #expect(queue.jobs.isEmpty)
        #expect(try h.readQueueFile() == StemQueueFile())
    }

    @Test("A file from a newer version keeps Stems off: nothing enqueued, run or written")
    func newerSchemaIsLeftAlone() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let newer = #"{"schema":2,"jobs":[{"shape":"unknown to this build"}],"pendingCleanup":[]}"#
        try h.writeRawQueueFile(newer)

        let queue = await h.makeLoadedQueue()
        #expect(queue.isLockedByNewerVersion)
        #expect(!queue.isActive)

        let url = try h.makeTakeFile()
        queue.takeDidFinalize(h.take(at: url))
        await queue.waitUntilSettled()
        #expect(queue.jobs.isEmpty)
        #expect(h.probe.identityReadCount == 0)
        #expect(await queue.nextJobForAttempt() == nil)
        #expect(await queue.recordPendingCleanup(h.saveDirectory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)")) == false)
        queue.setEnabled(false)
        await queue.waitUntilSettled()
        #expect(String(decoding: try Data(contentsOf: h.queueFileURL), as: UTF8.self) == newer)
    }

    @Test("Unknown keys are ignored")
    func unknownKeysAreIgnored() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: seed)
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: h.queueFileURL)) as! [String: Any]
        json["addedLater"] = ["anything": 1]
        try JSONSerialization.data(withJSONObject: json).write(to: h.queueFileURL)

        let queue = await h.makeLoadedQueue()
        #expect(queue.jobs == seed.jobs)
    }

    // MARK: - Launch

    @Test("init does no I/O; load() scans off the main actor")
    func initIsInertAndLoadIsOffMain() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: seed)
        let readsBefore = h.probe.identityReadCount
        let sweepsBefore = h.probe.sweeps.count

        let queue = h.makeQueue()
        #expect(queue.jobs.isEmpty)
        #expect(!queue.isLoaded)
        #expect(h.probe.identityReadCount == readsBefore)
        #expect(h.probe.sweeps.count == sweepsBefore)

        await queue.load()
        #expect(queue.jobs.count == 1)
        #expect(h.probe.sweeps.count == sweepsBefore + 1)
        #expect(h.probe.mainThreadCallCount == 0)
    }

    @Test("Nothing is runnable or written before load() has finished")
    func notRunnableBeforeLoad() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        let a = try await h.finalizeNewTake(into: seed)
        let persisted = try h.readQueueFile()

        let queue = h.makeQueue()
        let runner = SpyStemJobRunner()
        queue.runner = runner
        #expect(await queue.nextJobForAttempt() == nil)
        // A take enqueued before load is not written yet: writing would
        // replace the file before it has been read.
        let early = try await h.finalizeNewTake(into: queue)
        let earlyJob = try #require(queue.jobs.first)
        #expect(queue.beginAttempt(jobID: earlyJob.id) == nil)
        #expect(try h.readQueueFile() == persisted)
        #expect(runner.runnableCount == 0)

        await queue.load()
        #expect(runner.runnableCount == 1)
        #expect(await queue.nextJobForAttempt()?.takePath == a.path)
        #expect(queue.jobs.map(\.takePath) == [a.path, early.path])
    }

    @Test("Takes enqueued before load are merged after the restored jobs, never overwritten")
    func earlyTakesMergeWithRestoredJobs() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        let a = try await h.finalizeNewTake(into: seed)
        let b = try await h.finalizeNewTake(into: seed)
        let attempt = try #require(seed.beginAttempt(jobID: seed.jobs[1].id))
        seed.finishAttempt(attempt, with: .failed(.engine))
        await seed.waitUntilSettled()

        let queue = h.makeQueue()
        let c = try await h.finalizeNewTake(into: queue)
        await queue.load()
        await queue.waitUntilSettled()

        // b's failure belonged to the newest take's row; c is newer now.
        #expect(queue.jobs.map(\.takePath) == [a.path, c.path])
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [a.path, c.path])
        #expect(queue.status(for: b) == .none)
    }

    @Test("A relaunch sweeps the save folder and beside every job, sparing folders in use")
    func relaunchSweepsWhereJobsAre() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let elsewhere = h.root.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let seed = await h.makeLoadedQueue()
        let a = try await h.finalizeNewTake(into: seed)
        let b = try await h.finalizeNewTake(into: seed, in: elsewhere)

        let queue = await h.makeLoadedQueue()

        #expect(queue.jobs.map(\.takePath) == [a.path, b.path])
        let sweep = try #require(h.probe.sweeps.last)
        #expect(Set(sweep.directories) == Set([h.saveDirectory, elsewhere.standardizedFileURL]))
        #expect(sweep.excluding == queue.temporaryDirectoriesInUse)
    }

    /// With the real sweeper: listed folders obey its rules too, idle time
    /// included, because another running copy may own a young one.
    @Test("Listed temp folders are deleted only when idle, and only with the exact name")
    func pendingCleanupObeysTheSweepRules() async throws {
        let h = try StemJobQueueHarness(probe: FileSystemProbe(usesLiveSweep: true))
        defer { h.cleanUp() }
        let elsewhere = h.root.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let old = try h.makeTempFolder(in: elsewhere, age: 11 * 60)
        let young = try h.makeTempFolder(in: elsewhere)
        let userFolder = h.saveDirectory.appendingPathComponent("My Stems", isDirectory: true)
        try FileManager.default.createDirectory(at: userFolder, withIntermediateDirectories: true)
        let fileWithTempName = h.saveDirectory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)")
        try Data("not a folder".utf8).write(to: fileWithTempName)
        try h.writeQueueFile(StemQueueFile(pendingCleanup: [old.path, young.path, userFolder.path, fileWithTempName.path]))

        let queue = await h.makeLoadedQueue()
        await queue.waitUntilSettled()

        #expect(!h.exists(old))
        #expect(h.exists(young))
        #expect(h.exists(userFolder))
        #expect(h.exists(fileWithTempName))
        #expect(queue.pendingCleanup == [young.path])
        #expect(try h.readQueueFile().pendingCleanup == [young.path])
    }

    enum TakeChange: String, CaseIterable, Sendable { case moved, deleted, replaced }

    @Test("A job whose take was moved, deleted or replaced is dropped at relaunch", arguments: TakeChange.allCases)
    func changedTakeIsDroppedAtLaunch(_ change: TakeChange) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: seed)
        let keep = try await h.finalizeNewTake(into: seed)

        switch change {
        case .moved:
            try FileManager.default.moveItem(at: url, to: h.saveDirectory.appendingPathComponent("renamed.wav"))
        case .deleted:
            try FileManager.default.removeItem(at: url)
        case .replaced:
            // Same path, new file: a path check alone would still split it.
            try FileManager.default.removeItem(at: url)
            try Data("another take".utf8).write(to: url)
            #expect(FileIdentity(atPath: url.path) != seed.jobs[0].identity)
        }

        let queue = await h.makeLoadedQueue()
        await queue.waitUntilSettled()

        #expect(queue.jobs.map(\.takePath) == [keep.path])
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [keep.path])
        #expect(queue.lastOutcome?.reason == "moved")
    }

    /// A job persisted before its identity read answered (a quit right after
    /// Stop) is adopted at the next launch only if its file is not newer
    /// than the job.
    ///
    /// The rule for a job that doesn't say which file is its take's.
    @Test("A provisional job of an older build adopts its take's identity at relaunch only if the file predates it")
    func provisionalJobAtRelaunch() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let url = try h.makeTakeFile()
        let created = try #require(FileIdentity(atPath: url.path)?.creationDate)
        func provisional(enqueuedAt: Date) -> StemJob {
            StemJob(id: UUID(), takePath: url.path, identity: nil, formatRawValue: "wav",
                    enqueuedAt: enqueuedAt, attempts: 0, phase: .queued, gain: nil)
        }

        try h.writeQueueFile(StemQueueFile(jobs: [provisional(enqueuedAt: created.addingTimeInterval(1))]))
        let adopted = await h.makeLoadedQueue()
        #expect(adopted.jobs.first?.identity == FileIdentity(atPath: url.path))

        try h.writeQueueFile(StemQueueFile(jobs: [provisional(enqueuedAt: created.addingTimeInterval(-1))]))
        let refused = await h.makeLoadedQueue()
        #expect(refused.jobs.isEmpty)
    }

    @Test("A second launch rejects a different older file after adopting a provisional job")
    func adoptedIdentitySurvivesRelaunch() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let other = try h.makeTakeFile()
        let url = try h.makeTakeFile()
        let identity = try #require(FileIdentity(atPath: url.path))
        let job = StemJob(id: UUID(), takePath: url.path, identity: nil, formatRawValue: "wav",
                          enqueuedAt: h.now, attempts: 0, phase: .queued, gain: nil)
        try h.writeQueueFile(StemQueueFile(jobs: [job]))

        let first = await h.makeLoadedQueue()
        await first.waitUntilSettled()
        #expect(try h.readQueueFile().jobs.first?.identity == identity)

        try FileManager.default.moveItem(at: url, to: h.root.appendingPathComponent("elsewhere.wav"))
        try FileManager.default.moveItem(at: other, to: url)
        let second = await h.makeLoadedQueue()
        await second.waitUntilSettled()
        #expect(second.jobs.isEmpty)
        #expect(second.lastOutcome?.reason == "moved")
    }

    /// The quit comes before the identity read has answered. What is at the
    /// path at the next launch is the take, or a file older than the job, which
    /// its date alone would let through.
    @Test("A job saved before its take was identified still knows its file at the next launch", arguments: [false, true])
    func provisionalJobKnowsItsFile(replaced: Bool) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let other = try h.makeTakeFile()
        let url = try h.makeTakeFile()
        let queue = await h.makeLoadedQueue()
        h.probe.hold()
        queue.takeDidFinalize(h.take(at: url))
        await queue.store.flush()
        let saved = try h.readQueueFile()
        #expect(saved.jobs.map(\.takePath) == [url.path])
        #expect(saved.jobs.first?.identity == nil)
        #expect(saved.jobs.first?.file == RecordingDrag(url: url))
        h.probe.release()
        await queue.waitUntilSettled()
        try h.writeQueueFile(saved)
        if replaced {
            try FileManager.default.moveItem(at: url, to: h.root.appendingPathComponent("elsewhere.wav"))
            try FileManager.default.moveItem(at: other, to: url)
        }

        let next = await h.makeLoadedQueue()
        await next.waitUntilSettled()

        #expect(next.jobs.map(\.takePath) == (replaced ? [] : [url.path]))
        #expect(next.jobs.first?.identity == (replaced ? nil : FileIdentity(atPath: url.path)))
        #expect(next.lastOutcome?.reason == (replaced ? "moved" : nil))
    }

    /// A queue written before jobs kept their file, and one whose file this
    /// build can't read: both load whole, and trust the path.
    @Test("A saved job without a readable file loads, and trusts its path", arguments: ["", "\"file\":{\"later\":1},"])
    func savedJobWithoutItsFile(field: String) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let url = try h.makeTakeFile()
        try h.writeRawQueueFile("""
        {"schema":1,"pendingCleanup":[],"jobs":[{"id":"\(UUID().uuidString)","takePath":"\(url.path)",\(field)
        "format":"wav","enqueuedAt":\(h.now.timeIntervalSinceReferenceDate),"attempts":0,"phase":{"queued":{}}}]}
        """)

        let queue = await h.makeLoadedQueue()

        #expect(queue.jobs.map(\.takePath) == [url.path])
        #expect(queue.jobs.first?.file == nil)
        #expect(queue.jobs.first?.identity == FileIdentity(atPath: url.path))
    }

    @Test("A relaunch with Stems off forgets every persisted job")
    func launchWithStemsOffClearsJobs() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: seed)

        let queue = await h.makeLoadedQueue(isEnabled: false)
        await queue.waitUntilSettled()
        #expect(queue.jobs.isEmpty)
        #expect(try h.readQueueFile().jobs.isEmpty)

        queue.setEnabled(true)
        #expect(queue.jobs.isEmpty)
    }

    /// Show in Finder selects the stems by it, and their folder is the user's.
    @Test("Finished stems are still known after Stems is turned off, a relaunch with it off, and the model going")
    func finishedStemsOutliveStemsOff() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let take = try await h.finalizeNewTake(into: queue)
        let folder = h.saveDirectory.appendingPathComponent("recording stems", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        queue.finishAttempt(try #require(queue.beginAttempt(jobID: queue.jobs[0].id)), with: .done(folder: folder))
        let done = StemJobStatus.done(folder: URL(fileURLWithPath: StemPath.canonical(folder), isDirectory: true))
        #expect(queue.status(for: take) == done)

        queue.setEnabled(false)
        #expect(queue.status(for: take) == done)
        #expect(queue.lastOutcome?.reason != "off", "nothing was given up")
        await queue.waitUntilSettled()

        let reads = h.probe.identityReadCount
        let off = await h.makeLoadedQueue(isEnabled: false)
        #expect(off.status(for: take) == done)
        #expect(h.probe.identityReadCount == reads, "looked at a take with Stems off")
        off.modelBecameUnavailable()
        #expect(off.status(for: take) == done)
        await off.waitUntilSettled()
        #expect(await h.makeLoadedQueue().status(for: take) == done)
    }

    // MARK: - Launching with Stems off

    /// Listing the save folder can put up macOS's question about access to the
    /// Desktop, at a launch, for a feature that is off.
    @Test("A launch with Stems off and nothing on disk looks into no folder", arguments: [false, true])
    func launchWithStemsOffSweepsNothing(isFileCorrupt: Bool) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        if isFileCorrupt { try h.writeRawQueueFile("{ not json") }
        let queue = await h.makeLoadedQueue(isEnabled: false)
        #expect(queue.isLoaded)
        #expect(h.probe.sweeps.isEmpty)
        #expect(h.probe.listedSweeps.isEmpty)

        let on = await h.makeLoadedQueue()
        #expect(on.isLoaded)
        #expect(h.probe.sweeps.map(\.directories) == [[h.saveDirectory]])
    }

    @Test("A launch with Stems off removes the folders its file lists and looks at nothing else")
    func launchWithStemsOffSweepsOnlyWhatIsListed() async throws {
        let h = try StemJobQueueHarness(probe: FileSystemProbe(usesLiveSweep: true))
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: seed)
        let old = try h.makeTempFolder(age: 11 * 60)
        let young = try h.makeTempFolder()
        let unlisted = try h.makeTempFolder(age: 11 * 60)
        try h.writeQueueFile(StemQueueFile(jobs: seed.jobs, pendingCleanup: [old.path, young.path]))
        let sweeps = h.probe.sweeps.count
        let reads = h.probe.identityReadCount

        let queue = await h.makeLoadedQueue(isEnabled: false)
        await queue.waitUntilSettled()

        #expect(h.probe.sweeps.count == sweeps)
        #expect(h.probe.listedSweeps.map { $0.map(\.path) } == [[old.path, young.path]])
        #expect(!h.exists(old))
        #expect(h.exists(young) && h.exists(unlisted))
        #expect(try h.readQueueFile().pendingCleanup == [young.path])
        #expect(queue.jobs.isEmpty)
        #expect(queue.lastOutcome?.reason == "off")
        #expect(h.probe.identityReadCount == reads, "looked at a take it was about to forget")
        #expect(h.probe.mainThreadCallCount == 0)
    }

    /// The jobs were not checked, and Stems was off at launch: they are gone.
    /// A take that finished after it was turned on is not.
    @Test("Stems turned on while the file is being read forgets its jobs and keeps the new take")
    func turnedOnDuringTheLaunchScan() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: seed)
        let folder = try h.makeTempFolder()
        try h.writeQueueFile(StemQueueFile(jobs: seed.jobs, pendingCleanup: [folder.path]))

        let queue = h.makeQueue(isEnabled: false)
        h.probe.hold()
        let load = Task { await queue.load() }
        await waitUntil("the scan") { h.probe.listedSweeps.count == 1 }
        queue.setEnabled(true)
        let new = try h.makeTakeFile()
        queue.takeDidFinalize(h.take(at: new))
        h.probe.release()
        await load.value
        await queue.waitUntilSettled()
        #expect(queue.jobs.map(\.takePath) == [new.path])
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [new.path])
    }

    /// Stems at launch, and then what the user chooses while the file is read.
    @Test("Off at any time while the file is being read forgets its jobs, and only a take that finishes with Stems on is kept",
          arguments: [[true, false], [false, true], [true, false, true]])
    func offWhileTheFileIsRead(_ choices: [Bool]) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        for _ in 0..<2 { try await h.finalizeNewTake(into: seed) }
        let new = try h.makeTakeFile()

        let queue = h.makeQueue(isEnabled: choices[0])
        // The file itself: its reads wait their turn behind its writes.
        queue.holdWrites()
        let load = Task { await queue.load() }
        await settle()
        for isOn in choices.dropFirst() { queue.setEnabled(isOn) }
        queue.takeDidFinalize(h.take(at: new))
        #expect(!queue.hasReadFile)
        queue.releaseWrites()
        await load.value
        await queue.waitUntilSettled()

        let kept = choices.last == true ? [new.path] : []
        #expect(queue.jobs.map(\.takePath) == kept)
        #expect(try h.readQueueFile().jobs.map(\.takePath) == kept)
        #expect(queue.lastOutcome?.reason == "off")
        #expect(await h.makeLoadedQueue().jobs.map(\.takePath) == kept)
    }

    @Test("Stems off at launch and turned on before the file is read forgets its jobs")
    func turnedOnBeforeTheFileIsRead() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: seed)

        let queue = h.makeQueue(isEnabled: false)
        queue.setEnabled(true)
        let new = try await h.finalizeNewTake(into: queue)
        await queue.load()
        await queue.waitUntilSettled()
        #expect(queue.jobs.map(\.takePath) == [new.path])
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [new.path])
    }

    @Test("A take that finishes during the launch scan is on disk after the jobs of the file, before the scan has answered")
    func takeDuringTheLaunchScan() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        var takes: [String] = []
        for _ in 0..<2 { takes.append(try await h.finalizeNewTake(into: seed).path) }
        let sweeps = h.probe.sweeps.count

        let queue = h.makeQueue()
        h.probe.holdSweeps()
        let load = Task { await queue.load() }
        await waitUntil("the look") { queue.hasReadFile && h.probe.sweeps.count > sweeps }
        takes.append(try await h.finalizeNewTake(into: queue).path)
        #expect(!queue.isLoaded)
        #expect(try h.readQueueFile().jobs.map(\.takePath) == takes)

        h.probe.release()
        await load.value
        await queue.waitUntilSettled()
        #expect(queue.jobs.map(\.takePath) == takes)
        #expect(try h.readQueueFile().jobs.map(\.takePath) == takes)
    }

    @Test("A take that finishes during the launch scan pushes out the oldest only if 50 others still have their takes",
          arguments: [true, false])
    func capacityDuringTheLaunchScan(isOneGone: Bool) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        var takes: [URL] = []
        for _ in 0..<StemsPolicy.maximumJobs { takes.append(try await h.finalizeNewTake(into: seed)) }
        // Not the oldest, which is the one that would be dropped for it.
        if isOneGone { try FileManager.default.removeItem(at: takes[10]) }
        let sweeps = h.probe.sweeps.count

        let queue = h.makeQueue()
        h.probe.holdSweeps()
        let load = Task { await queue.load() }
        await waitUntil("the look") { queue.hasReadFile && h.probe.sweeps.count > sweeps }
        takes.append(try await h.finalizeNewTake(into: queue))
        #expect(!queue.isLoaded)
        #expect(try h.readQueueFile().jobs.map(\.takePath) == takes.map(\.path))

        h.probe.release()
        await load.value
        await queue.waitUntilSettled()
        takes.remove(at: isOneGone ? 10 : 0)
        #expect(queue.jobs.map(\.takePath) == takes.map(\.path))
        #expect(try h.readQueueFile().jobs.map(\.takePath) == takes.map(\.path))
        #expect(queue.lastOutcome?.reason == (isOneGone ? "moved" : "limit"))
    }

    /// What a launch asks of the user's folders, and what may never answer: a
    /// hung share, or macOS asking for access to a folder and nobody replying.
    enum HungLook: CaseIterable, Sendable {
        case takes, folders

        func hold(_ probe: FileSystemProbe) {
            switch self {
            case .takes: probe.hold()
            case .folders: probe.holdSweeps()
            }
        }
        func hasBegun(_ probe: FileSystemProbe, after reads: Int, _ sweeps: Int) -> Bool {
            switch self {
            case .takes: probe.identityReadCount > reads
            case .folders: probe.sweeps.count > sweeps
            }
        }
    }

    @Test("While a look at the takes or folders hangs, the jobs in the file count and Off drops them for good; none runs",
          arguments: HungLook.allCases)
    func offWhileTheLaunchHangs(_ look: HungLook) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        for _ in 0..<2 { try await h.finalizeNewTake(into: seed) }
        let folder = try h.makeTempFolder()
        try h.writeQueueFile(StemQueueFile(jobs: seed.jobs, pendingCleanup: [folder.path]))
        let (reads, sweeps) = (h.probe.identityReadCount, h.probe.sweeps.count)

        let queue = h.makeQueue()
        let runner = SpyStemJobRunner()
        queue.runner = runner
        look.hold(h.probe)
        let load = Task { await queue.load() }
        await waitUntil("the look") { look.hasBegun(h.probe, after: reads, sweeps) }
        await settle()
        #expect(queue.unfinishedJobs.count == 2)
        #expect(await queue.nextJobForAttempt() == nil)
        if let job = queue.jobs.first { #expect(queue.beginAttempt(jobID: job.id) == nil) }
        #expect(runner.runnableCount == 0)

        queue.setEnabled(false)
        #expect(queue.jobs.isEmpty)
        // On disk too, before anything answers: the app may quit first. What it
        // has to clean up is still listed.
        await queue.store.flush()
        #expect(try h.readQueueFile().jobs.isEmpty)
        #expect(try h.readQueueFile().pendingCleanup == [folder.path])

        // On again, with a new recording: the late answer brings back no other.
        queue.setEnabled(true)
        let new = try h.makeTakeFile()
        queue.takeDidFinalize(h.take(at: new))
        h.probe.release()
        await load.value
        await queue.waitUntilSettled()
        #expect(queue.jobs.map(\.takePath) == [new.path])
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [new.path])
        #expect(try h.readQueueFile().lastOutcome?.reason == "off")
        #expect(runner.runnableCount > 0)
        #expect(h.probe.mainThreadCallCount == 0)
    }

    @Test("What the look at the takes drops lowers the number, and what the user dropped meanwhile stays dropped")
    func theLaunchScanLowersTheNumber() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        var takes: [URL] = []
        for _ in 0..<3 { takes.append(try await h.finalizeNewTake(into: seed)) }
        try FileManager.default.removeItem(at: takes[0])
        let reads = h.probe.identityReadCount

        let queue = h.makeQueue()
        h.probe.hold()
        let load = Task { await queue.load() }
        await waitUntil("the look") { h.probe.identityReadCount > reads }
        await settle()
        #expect(queue.unfinishedJobs.count == 3)
        queue.cancel(mix: takes[1])
        #expect(queue.unfinishedJobs.count == 2)

        h.probe.release()
        await load.value
        #expect(queue.jobs.map(\.takePath) == [takes[2].path])
        #expect(queue.unfinishedJobs.count == 1)
        await queue.waitUntilSettled()
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [takes[2].path])
        // The user's own ✕ is the newer news.
        #expect(queue.lastOutcome?.reason == "user")
    }

    /// Show in Finder would select a folder that may be gone.
    @Test("Finished stems from an earlier launch are shown once their folder has been looked at")
    func finishedStemsAreShownOnceSeen() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        let take = try await h.finalizeNewTake(into: seed)
        let attempt = try #require(seed.beginAttempt(jobID: seed.jobs[0].id))
        seed.finishAttempt(attempt, with: .done(folder: h.saveDirectory))
        await seed.waitUntilSettled()
        let reads = h.probe.identityReadCount

        let queue = h.makeQueue()
        h.probe.hold()
        let load = Task { await queue.load() }
        await waitUntil("the look") { h.probe.identityReadCount > reads }
        await settle()
        #expect(queue.status(for: take) == .none)
        #expect(queue.unfinishedJobs.isEmpty)
        h.probe.release()
        await load.value
        #expect(queue.status(for: take) == .done(folder: h.saveDirectory))
    }

    /// A drive that comes back asks again about recordings without an identity.
    /// One from the file is the launch's to judge, by when its file was made.
    @Test("A drive that comes during the launch scan has no job of the file judged by less")
    func aDriveDuringTheLaunchScan() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let take = try h.makeTakeFile()
        // From a build that didn't say which file the recorder made, and older
        // than the file that is there now.
        let job = StemJob(id: UUID(), takePath: take.path, identity: nil, file: nil,
                          formatRawValue: AudioFormat.wav.rawValue, enqueuedAt: Date(timeIntervalSinceNow: -3600),
                          attempts: 0, phase: .queued, gain: nil)
        try h.writeQueueFile(StemQueueFile(jobs: [job], pendingCleanup: []))
        let sweeps = h.probe.sweeps.count

        let queue = h.makeQueue()
        h.probe.holdSweeps()
        let load = Task { await queue.load() }
        await waitUntil("the look") { h.probe.sweeps.count > sweeps }
        await settle()
        await queue.drivesDidChange()
        await queue.waitUntilSettled()
        #expect(queue.jobs.allSatisfy { $0.identity == nil })
        h.probe.release()
        await load.value
        #expect(queue.jobs.isEmpty)
    }

    // MARK: - Stems off and the model

    @Test("Stems off stops the attempt, clears every job, and turning it on resurrects none")
    func stemsOffClearsAndDoesNotResurrect() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let runner = SpyStemJobRunner()
        queue.runner = runner
        let a = try await h.finalizeNewTake(into: queue)
        try await h.finalizeNewTake(into: queue)
        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))

        queue.setEnabled(false)
        await queue.waitUntilSettled()

        #expect(queue.jobs.isEmpty)
        #expect(queue.currentAttempt == nil)
        #expect(runner.cancelled == [attempt])
        #expect(try h.readQueueFile().jobs.isEmpty)
        #expect(queue.status(for: a) == .none)
        #expect(queue.lastOutcome?.reason == "off")

        // A late report from the cancelled attempt changes nothing.
        queue.reportProgress(0.9, for: attempt)
        queue.finishAttempt(attempt, with: .done(folder: h.saveDirectory))
        queue.setEnabled(true)
        #expect(queue.jobs.isEmpty)
        #expect(await h.makeLoadedQueue().jobs.isEmpty)
    }

    @Test("The model becoming unavailable turns the queue off and clears it")
    func modelUnavailableClearsQueue() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: queue)

        queue.modelBecameUnavailable()
        await queue.waitUntilSettled()

        #expect(queue.jobs.isEmpty)
        #expect(!queue.isEnabled)
        #expect(queue.lastOutcome?.reason == "model")
        #expect(try h.readQueueFile().jobs.isEmpty)
    }

    @Test("A job restarts with a new model and never reuses the old model's gain")
    func jobRestartsWithNewModelAndDropsStaleGain() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let first = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: first)
        let jobID = first.jobs[0].id
        first.storeOutputGain(0.5, model: modelA, forJob: jobID)
        await first.waitUntilSettled()

        // After an update that changed the model.
        let second = await h.makeLoadedQueue()
        #expect(await second.nextJobForAttempt()?.id == jobID)
        #expect(second.outputGain(forJob: jobID, model: modelB) == nil)
        await second.waitUntilSettled()
        #expect(try h.readQueueFile().jobs[0].gain == nil, "the stale gain is forgotten on disk too")
        #expect(second.outputGain(forJob: jobID, model: modelA) == nil)
    }

    /// The model being warmed after an OS update: there, but not to be loaded
    /// yet. Refusing the take would lose its stems for good.
    @Test("A take that finishes while the installed model is not ready is queued, and waits")
    func aTakeFinishedWhileTheModelIsNotReadyIsQueued() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        h.modelReady = false
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)

        #expect(queue.jobs.map(\.takePath) == [url.path])
        #expect(queue.status(for: url) == .queued)
        #expect(await queue.nextJobForAttempt() == nil)
        #expect(queue.beginAttempt(jobID: try #require(queue.jobs.first?.id)) == nil)

        h.modelReady = true
        #expect(await queue.nextJobForAttempt()?.takePath == url.path)
    }

    @Test("While the model is not ready, jobs wait and none is dropped")
    func modelNotReadyKeepsJobsWaiting() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: queue)
        h.modelReady = false

        #expect(await queue.nextJobForAttempt() == nil)
        #expect(queue.jobs.count == 1)
    }

    // MARK: - Attempt-start checks

    enum Refusal: String, CaseIterable, Sendable { case recovered, unfinalized, ownedBySession, replaced }

    @Test("A recovered, unfinalized, session-owned or replaced take never starts an attempt", arguments: Refusal.allCases)
    func refusedAtAttemptStart(_ refusal: Refusal) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        switch refusal {
        case .recovered: h.recoveredPaths = [url.path]
        case .unfinalized: h.probe.unfinalizedPaths = [url.path]
        case .ownedBySession: h.sessionURL = url
        case .replaced:
            try FileManager.default.removeItem(at: url)
            try Data("another take".utf8).write(to: url)
        }

        #expect(await queue.nextJobForAttempt() == nil)
        await queue.waitUntilSettled()
        #expect(queue.jobs.isEmpty)
        #expect(try h.readQueueFile().jobs.isEmpty)
        #expect(queue.currentAttempt == nil)
        #expect(h.probe.mainThreadCallCount == 0)
    }

    @Test("The first acceptable job is returned after refused ones ahead of it are dropped")
    func refusedJobsAheadAreSkipped() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let bad = try await h.finalizeNewTake(into: queue)
        let good = try await h.finalizeNewTake(into: queue)
        h.probe.unfinalizedPaths = [bad.path]

        #expect(await queue.nextJobForAttempt()?.takePath == good.path)
        #expect(queue.jobs.map(\.takePath) == [good.path])
        #expect(queue.lastOutcome?.outcome == .skipped)
    }

    /// The attempt-start `stat` runs off the main actor; a volume that
    /// doesn't answer in time leaves the job waiting rather than dropping it.
    @Test("A slow volume at attempt start keeps the job waiting, and nothing reads on main")
    func slowVolumeAtAttemptStartKeepsTheJob() async throws {
        let probe = FileSystemProbe(identityTimeout: 0.5)
        let h = try StemJobQueueHarness(probe: probe)
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)

        probe.hold()
        #expect(await queue.nextJobForAttempt() == nil)
        #expect(queue.jobs.map(\.takePath) == [url.path])
        #expect(probe.headerReadCount == 0, "the header is never read after an unanswered stat")

        probe.release()
        #expect(await queue.nextJobForAttempt()?.takePath == url.path)
        #expect(probe.mainThreadCallCount == 0)
    }

    /// A file iCloud has evicted: its `stat` answers at once, and opening it
    /// waits for a download.
    @Test("A header that doesn't arrive in time keeps the job waiting, and nothing reads on main")
    func slowHeaderAtAttemptStartKeepsTheJob() async throws {
        let probe = FileSystemProbe(identityTimeout: 2) // the stat before it runs under the same limit, unheld
        let h = try StemJobQueueHarness(probe: probe)
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        // Even if it would turn out never to have been finalized: not known yet.
        probe.unfinalizedPaths = [url.path]

        probe.holdHeaders()
        #expect(await queue.nextJobForAttempt() == nil)
        #expect(probe.headerReadCount == 1)
        #expect(queue.jobs.map(\.takePath) == [url.path])
        #expect(queue.lastOutcome == nil)

        probe.unfinalizedPaths = []
        probe.release()
        #expect(await queue.nextJobForAttempt()?.takePath == url.path)
        #expect(probe.mainThreadCallCount == 0)
    }

    enum DuringRead: String, CaseIterable, Sendable { case takeStarts, stemsOff, cancelled, claimed, recovered }

    @Test("What changes while a take's header is read decides, not the header", arguments: DuringRead.allCases)
    func changesDuringTheHeaderRead(_ change: DuringRead) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        let next = try await h.finalizeNewTake(into: queue)
        h.probe.holdHeaders()
        let asked = Task { await queue.nextJobForAttempt() }
        await waitUntil("the header read") { h.probe.headerReadCount == 1 }

        switch change {
        case .takeStarts: queue.setPauseReasons([.recording])
        case .stemsOff: queue.setEnabled(false)
        case .cancelled: queue.cancel(mix: url)
        case .claimed: h.sessionURL = url
        case .recovered: h.recoveredPaths = [url.path]
        }
        h.probe.release()
        let job = await asked.value

        switch change {
        case .takeStarts:
            #expect(job == nil)
            #expect(queue.jobs.map(\.takePath) == [url.path, next.path], "a pause drops nothing")
            #expect(h.probe.headerReadCount == 1)
        case .stemsOff:
            #expect(job == nil)
        case .cancelled:
            #expect(job?.takePath == next.path)
        case .claimed, .recovered:
            #expect(job?.takePath == next.path)
            #expect(queue.lastOutcome?.reason == (change == .claimed ? "ineligible" : "recovered"))
        }
    }

    /// The `stat` may take ten seconds, and a take can start in them.
    @Test("A take that starts during the identity read keeps the file from being opened")
    func noHeaderIsReadOnceATakeHasStarted() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        let reads = h.probe.identityReadCount
        h.probe.hold()
        let asked = Task { await queue.nextJobForAttempt() }
        await waitUntil("the identity read") { h.probe.identityReadCount == reads + 1 }
        queue.setPauseReasons([.recording])
        h.probe.release()

        #expect(await asked.value == nil)
        #expect(h.probe.headerReadCount == 0)
        #expect(await queue.nextJobForAttempt() == nil)
        #expect(h.probe.identityReadCount == reads + 1, "read a take's file during a take")

        queue.setPauseReasons([])
        #expect(await queue.nextJobForAttempt()?.takePath == url.path)
    }

    // MARK: - Attempts and status

    @Test("Progress is monotonic within an attempt and restarts at the next")
    func progressIsMonotonicWithinAnAttempt() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        let jobID = queue.jobs[0].id

        let first = try #require(queue.beginAttempt(jobID: jobID))
        #expect(queue.beginAttempt(jobID: jobID) == nil, "one attempt at a time")
        queue.reportProgress(0.5, for: first)
        queue.reportProgress(0.3, for: first)
        #expect(queue.status(for: url) == .running(fraction: 0.5))
        queue.reportProgress(7, for: first)
        #expect(queue.status(for: url) == .running(fraction: 1))

        queue.finishAttempt(first, with: .interrupted)
        #expect(queue.status(for: url) == .queued)

        let second = try #require(queue.beginAttempt(jobID: jobID))
        #expect(queue.status(for: url) == .running(fraction: 0))
        queue.reportProgress(0.8, for: first)
        #expect(queue.status(for: url) == .running(fraction: 0), "late progress from an old attempt is dropped")
        queue.finishAttempt(first, with: .failed(.engine))
        #expect(queue.currentAttempt == second, "a late outcome from an old attempt is dropped")
    }

    @Test("A retryable failure is retried twice, then the job fails")
    func retryableFailuresAreBounded() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        let jobID = queue.jobs[0].id

        for expectedAttempts in 1...2 {
            let attempt = try #require(queue.beginAttempt(jobID: jobID))
            queue.finishAttempt(attempt, with: .retryableFailure)
            #expect(queue.status(for: url) == .queued)
            #expect(queue.jobs[0].attempts == expectedAttempts)
        }
        let last = try #require(queue.beginAttempt(jobID: jobID))
        queue.finishAttempt(last, with: .retryableFailure)

        #expect(queue.status(for: url) == .failed(.engine))
        #expect(queue.lastOutcome?.reason == "engine")
    }

    @Test("An interrupted attempt never counts against the job")
    func interruptionsDoNotCount() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        let jobID = queue.jobs[0].id

        for _ in 0..<5 {
            let attempt = try #require(queue.beginAttempt(jobID: jobID))
            queue.finishAttempt(attempt, with: .interrupted)
        }
        #expect(queue.jobs[0].attempts == 0)
        let attempt = try #require(queue.beginAttempt(jobID: jobID))
        queue.finishAttempt(attempt, with: .retryableFailure)
        #expect(queue.status(for: url) == .queued)
    }

    /// An attempt that never reports (the app crashed inside it) keeps its
    /// count, so a take that crashes the engine stops being retried.
    @Test("Attempts lost to crashes count, and the job fails once they are used up")
    func crashedAttemptsCountAcrossLaunches() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: seed)
        var queue = seed

        for _ in 0..<StemsPolicy.maximumAttempts {
            let job = try #require(await queue.nextJobForAttempt())
            #expect(queue.beginAttempt(jobID: job.id) != nil)
            await queue.waitUntilSettled()
            queue = await h.makeLoadedQueue()
        }

        #expect(await queue.nextJobForAttempt() == nil)
        #expect(queue.status(for: url) == .failed(.engine))
    }

    @Test("Only the head job shows a pause; the others are waiting")
    func onlyHeadShowsPause() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let a = try await h.finalizeNewTake(into: queue)
        let b = try await h.finalizeNewTake(into: queue)

        queue.setPauseReasons([.battery, .sleep])

        #expect(queue.status(for: a) == .paused(.sleep))
        #expect(queue.status(for: b) == .queued)
    }

    @Test("Done carries the committed folder, and is kept only for the newest take")
    func doneCarriesCommittedFolder() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        let folder = h.saveDirectory.appendingPathComponent("recording_x stems (1)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attempt, with: .done(folder: folder))
        await queue.waitUntilSettled()

        #expect(queue.status(for: url) == .done(folder: folder))
        #expect(queue.lastOutcome?.outcome == .done)
        #expect(await h.makeLoadedQueue().status(for: url) == .done(folder: folder), "Reveal still works after a relaunch")
        queue.cancel(mix: url)
        #expect(queue.status(for: url) == .done(folder: folder), "the ✕ never touches finished stems")

        let next = try await h.finalizeNewTake(into: queue)
        #expect(queue.status(for: url) == .none)
        #expect(queue.status(for: next) == .queued)
    }

    @Test("A failed entry is kept only while it belongs to the newest take")
    func failedEntryKeptOnlyForNewestTake() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let a = try await h.finalizeNewTake(into: queue)
        let space = StemsFailure.insufficientSpace(requiredBytes: 123_456)

        let attemptA = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attemptA, with: .failed(space))
        await queue.waitUntilSettled()
        #expect(queue.status(for: a) == .failed(space))
        #expect(await h.makeLoadedQueue().status(for: a) == .failed(space), "Try again survives a relaunch")

        // A newer take replaces the row, so the old failure has nowhere to show.
        let b = try await h.finalizeNewTake(into: queue)
        #expect(queue.status(for: a) == .none)

        // A job that fails while a newer one waits is dropped at once.
        let c = try await h.finalizeNewTake(into: queue)
        let nextJob = try #require(await queue.nextJobForAttempt())
        let attemptB = try #require(queue.beginAttempt(jobID: nextJob.id))
        queue.finishAttempt(attemptB, with: .failed(.writeFailed))
        #expect(queue.status(for: b) == .none)
        #expect(queue.status(for: c) == .queued)
        #expect(queue.lastOutcome?.reason == "write")
    }

    @Test("Try again moves a failed job back to waiting with fresh attempts")
    func retryRequeues() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attempt, with: .failed(.engine))

        queue.retry(mix: url)
        await queue.waitUntilSettled()

        #expect(queue.status(for: url) == .queued)
        #expect(queue.jobs[0].attempts == 0)
        #expect(try h.readQueueFile().jobs.first?.phase == .queued)
        #expect(await queue.nextJobForAttempt()?.takePath == url.path)
    }

    @Test("The ✕ removes a waiting job, stops a running one, and dismisses a failure")
    func cancelByMix() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let runner = SpyStemJobRunner()
        queue.runner = runner
        let running = try await h.finalizeNewTake(into: queue)
        let waiting = try await h.finalizeNewTake(into: queue)
        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))

        queue.cancel(mix: waiting)
        #expect(queue.status(for: waiting) == .none)
        #expect(runner.cancelled.isEmpty, "cancelling a waiting job leaves the attempt alone")

        queue.cancel(mix: running)
        await queue.waitUntilSettled()
        #expect(queue.status(for: running) == .none)
        #expect(runner.cancelled == [attempt])
        #expect(queue.currentAttempt == nil)
        #expect(try h.readQueueFile().jobs.isEmpty)
        #expect(queue.lastOutcome?.reason == "user")

        let failed = try await h.finalizeNewTake(into: queue)
        let second = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(second, with: .failed(.engine))
        queue.cancel(mix: failed)
        #expect(queue.status(for: failed) == .none)
        #expect(queue.lastOutcome?.outcome == .failed, "dismissing a failure keeps it for the support report")
    }

    // MARK: - pendingCleanup and lastOutcome

    @Test("A temp folder is recorded on disk before it may be created, and is then in use")
    func pendingCleanupIsWriteAhead() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let early = h.makeQueue()
        let temp = h.saveDirectory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)", isDirectory: true)
        #expect(await early.recordPendingCleanup(temp) == false, "nothing is recorded before load")

        let queue = await h.makeLoadedQueue()
        #expect(await queue.recordPendingCleanup(temp))
        #expect(try h.readQueueFile().pendingCleanup == [temp.path])
        #expect(queue.temporaryDirectoriesInUse == [temp.standardizedFileURL])
        #expect(await queue.recordPendingCleanup(h.saveDirectory.appendingPathComponent("recording_x stems")) == false)
        #expect(await queue.recordPendingCleanup(h.saveDirectory.appendingPathComponent(".homerec-stems-\(UUID().uuidString.lowercased())")) == false)

        queue.clearPendingCleanup(temp)
        await queue.waitUntilSettled()
        #expect(try h.readQueueFile().pendingCleanup.isEmpty)
        #expect(queue.temporaryDirectoriesInUse.isEmpty)
    }

    @Test("lastOutcome holds an outcome, a token and a date, and never a path or a name")
    func lastOutcomeHasNoPath() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let url = try await h.finalizeNewTake(into: queue)
        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attempt, with: .failed(.insufficientSpace(requiredBytes: 9)))
        h.now = Date(timeIntervalSinceReferenceDate: 900_000_000)
        try await h.finalizeNewTake(into: queue)
        queue.cancel(mix: try #require(queue.jobs.last).takeURL)
        await queue.waitUntilSettled()

        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: h.queueFileURL)) as! [String: Any]
        let outcome = try #require(json["lastOutcome"] as? [String: Any])
        #expect(Set(outcome.keys) == ["outcome", "reason", "date"])
        #expect(outcome["outcome"] as? String == "cancelled")
        #expect(outcome["reason"] as? String == "user")
        let text = String(decoding: try JSONSerialization.data(withJSONObject: outcome), as: UTF8.self)
        #expect(!text.contains("/"))
        #expect(!text.contains(url.deletingPathExtension().lastPathComponent))
        #expect(queue.lastOutcome?.date == h.now)
    }
}

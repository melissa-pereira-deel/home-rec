//
//  StemJobQueueTests.swift
//  HomeRecTests
//
//  The persisted stems queue: what becomes a job, what survives a relaunch,
//  what a relaunch cleans up, what Stems off forgets, which jobs are refused
//  when an attempt would start, and the per-take status the UI binds to.
//
//  Every test runs against its own temporary save folder and Application
//  Support root, with real files for takes so `FileIdentity` behaves as on a
//  user's disk. No sleeps: the queue is synchronous on the main actor.
//

import Testing
import Foundation
@testable import HomeRec

@MainActor
struct StemJobQueueTests {

    private let modelA = SeparationModelID(id: "cac-stft-htdemucs-v1", version: "1")
    private let modelB = SeparationModelID(id: "cac-stft-htdemucs-v1", version: "2")

    // MARK: - Enqueue

    @Test("An eligible take becomes one queued job, on disk when the hook returns")
    func eligibleTakeIsPersistedSynchronously() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()

        let url = try h.finalizeNewTake(into: queue)

        #expect(queue.jobs.count == 1)
        let file = try h.readQueueFile()
        #expect(file.schema == 1)
        #expect(file.jobs.map(\.takePath) == [url.path])
        #expect(file.jobs.first?.identity == FileIdentity(atPath: url.path))
        #expect(file.jobs.first?.format == .wav)
        #expect(file.jobs.first?.phase == .queued)
        #expect(queue.status(for: url) == .queued)
    }

    struct RefusalRow: Sendable, CustomTestStringConvertible {
        let name: String
        let kind: AudioSourceKind
        let duration: TimeInterval
        let enabled: Bool
        let modelReady: Bool
        let deleteFile: Bool
        var testDescription: String { name }
    }

    nonisolated static let refusals: [RefusalRow] = [
        .init(name: "microphone", kind: .microphone, duration: 60, enabled: true, modelReady: true, deleteFile: false),
        .init(name: "9.9 s", kind: .systemAll, duration: 9.9, enabled: true, modelReady: true, deleteFile: false),
        .init(name: "Stems off", kind: .systemAll, duration: 60, enabled: false, modelReady: true, deleteFile: false),
        .init(name: "model not ready", kind: .app, duration: 60, enabled: true, modelReady: false, deleteFile: false),
        .init(name: "file gone at close", kind: .systemAll, duration: 60, enabled: true, modelReady: true, deleteFile: true),
    ]

    @Test("Ineligible takes enqueue nothing and write nothing", arguments: refusals)
    func ineligibleTakeEnqueuesNothing(_ row: RefusalRow) throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        h.modelReady = row.modelReady
        let queue = h.makeQueue(isEnabled: row.enabled)
        let url = try h.makeTakeFile()
        if row.deleteFile { try FileManager.default.removeItem(at: url) }

        queue.takeDidFinalize(h.take(at: url, sourceKind: row.kind, duration: row.duration))

        #expect(queue.jobs.isEmpty)
        #expect(!h.exists(h.queueFileURL))
        #expect(queue.status(for: url) == .none)
    }

    /// The owner's rule: only takes that finish after Stems is turned on.
    @Test("A take finished while Stems was off is never picked up by turning it on")
    func takeFinishedBeforeSwitchOnIsNeverEnqueued() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue(isEnabled: false)
        let early = try h.finalizeNewTake(into: queue)

        queue.setEnabled(true)
        #expect(queue.jobs.isEmpty)

        let late = try h.finalizeNewTake(into: queue)
        #expect(queue.jobs.map(\.takePath) == [late.path])
        #expect(queue.status(for: early) == .none)
    }

    @Test("Enqueueing never calls out to the runner; a retry does")
    func hookDoesNotCallRunner() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let runner = SpyStemJobRunner()
        queue.runner = runner

        let url = try h.finalizeNewTake(into: queue)
        #expect(runner.runnableCount == 0)

        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attempt, with: .failed(.engine))
        queue.retry(mix: url)
        #expect(runner.runnableCount == 1)
    }

    @Test("Past 50 jobs the oldest waiting job is dropped")
    func capacityDropsOldestQueued() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        var urls: [URL] = []
        for _ in 0..<51 { urls.append(try h.finalizeNewTake(into: queue)) }

        #expect(queue.jobs.count == StemsPolicy.maximumJobs)
        #expect(queue.jobs.first?.takePath == urls[1].path)
        #expect(queue.jobs.last?.takePath == urls[50].path)
        #expect(try h.readQueueFile().jobs.count == 50)
        #expect(queue.lastOutcome?.outcome == .cancelled)
        #expect(queue.lastOutcome?.reason == "limit")
    }

    // MARK: - Persistence

    @Test("A relaunch restores jobs in FIFO order with their identity, attempts and gain")
    func persistenceRoundTrip() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let first = h.makeQueue()
        let a = try h.finalizeNewTake(into: first)
        let b = try h.finalizeNewTake(into: first)
        let attempt = try #require(first.beginAttempt(jobID: first.jobs[0].id))
        first.storeOutputGain(0.8125, model: modelA, forJob: first.jobs[0].id)
        first.finishAttempt(attempt, with: .interrupted)

        let second = h.makeQueue()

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
    func corruptFileIsReplaced() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        try h.writeRawQueueFile("{ this is not json")

        let queue = h.makeQueue()

        #expect(queue.jobs.isEmpty)
        let file = try h.readQueueFile()
        #expect(file == StemQueueFile())
    }

    @Test("A file from a newer version gives an empty queue and is never overwritten")
    func newerSchemaIsLeftAlone() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let newer = #"{"schema":2,"jobs":[{"shape":"unknown to this build"}],"pendingCleanup":[]}"#
        try h.writeRawQueueFile(newer)

        let queue = h.makeQueue()
        #expect(queue.jobs.isEmpty)

        // Even a structural change in this process leaves the newer file be.
        try h.finalizeNewTake(into: queue)
        queue.setEnabled(false)
        #expect(queue.recordPendingCleanup(h.saveDirectory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)")) == false)
        #expect(String(decoding: try Data(contentsOf: h.queueFileURL), as: UTF8.self) == newer)
    }

    @Test("Unknown keys are ignored")
    func unknownKeysAreIgnored() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = h.makeQueue()
        try h.finalizeNewTake(into: seed)
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: h.queueFileURL)) as! [String: Any]
        json["addedLater"] = ["anything": 1]
        try JSONSerialization.data(withJSONObject: json).write(to: h.queueFileURL)

        let queue = h.makeQueue()
        #expect(queue.jobs == seed.jobs)
    }

    // MARK: - Launch cleanup

    @Test("A relaunch deletes listed temp folders, sweeps beside every job and the save folder, and keeps FIFO")
    func relaunchRestoresQueueAndSweepsTemp() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let elsewhere = h.root.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)

        let seed = h.makeQueue()
        let a = try h.finalizeNewTake(into: seed)
        let bURL = try h.makeTakeFile(in: elsewhere)
        seed.takeDidFinalize(h.take(at: bURL))
        let listed = try h.makeTempFolder(in: elsewhere)
        #expect(seed.recordPendingCleanup(listed))

        // Entries that must never be deleted, however they got into the list.
        let userFolder = h.saveDirectory.appendingPathComponent("My Stems", isDirectory: true)
        try FileManager.default.createDirectory(at: userFolder, withIntermediateDirectories: true)
        let fileWithTempName = h.saveDirectory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)")
        try Data("not a folder".utf8).write(to: fileWithTempName)
        var file = try h.readQueueFile()
        file.pendingCleanup += [userFolder.path, fileWithTempName.path]
        try h.writeQueueFile(file)

        let queue = h.makeQueue()

        #expect(queue.jobs.map(\.takePath) == [a.path, bURL.path])
        #expect(!h.exists(listed))
        #expect(h.exists(userFolder))
        #expect(h.exists(fileWithTempName))
        #expect(queue.pendingCleanup.isEmpty)
        #expect(try h.readQueueFile().pendingCleanup.isEmpty)
        let swept = try #require(h.sweeps.last)
        #expect(Set(swept) == Set([h.saveDirectory, elsewhere.standardizedFileURL]))
    }

    enum TakeChange: String, CaseIterable, Sendable { case moved, deleted, replaced }

    @Test("A job whose take was moved, deleted or replaced is dropped at relaunch", arguments: TakeChange.allCases)
    func changedTakeIsDroppedAtLaunch(_ change: TakeChange) throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = h.makeQueue()
        let url = try h.finalizeNewTake(into: seed)
        let keep = try h.finalizeNewTake(into: seed)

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

        let queue = h.makeQueue()

        #expect(queue.jobs.map(\.takePath) == [keep.path])
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [keep.path])
        #expect(queue.lastOutcome?.outcome == .cancelled)
        #expect(queue.lastOutcome?.reason == "moved")
    }

    @Test("A relaunch with Stems off forgets every persisted job")
    func launchWithStemsOffClearsJobs() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let seed = h.makeQueue()
        try h.finalizeNewTake(into: seed)

        let queue = h.makeQueue(isEnabled: false)
        #expect(queue.jobs.isEmpty)
        #expect(try h.readQueueFile().jobs.isEmpty)

        queue.setEnabled(true)
        #expect(queue.jobs.isEmpty)
    }

    // MARK: - Stems off and the model

    @Test("Stems off stops the attempt, clears every job, and turning it on resurrects none")
    func stemsOffClearsAndDoesNotResurrect() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let runner = SpyStemJobRunner()
        queue.runner = runner
        let a = try h.finalizeNewTake(into: queue)
        try h.finalizeNewTake(into: queue)
        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))

        queue.setEnabled(false)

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
        #expect(h.makeQueue().jobs.isEmpty)
    }

    @Test("The model becoming unavailable turns the queue off and clears it")
    func modelUnavailableClearsQueue() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        try h.finalizeNewTake(into: queue)

        queue.modelBecameUnavailable()

        #expect(queue.jobs.isEmpty)
        #expect(!queue.isEnabled)
        #expect(queue.lastOutcome?.outcome == .cancelled)
        #expect(queue.lastOutcome?.reason == "model")
        #expect(try h.readQueueFile().jobs.isEmpty)
    }

    @Test("A job restarts with a new model and never reuses the old model's gain")
    func jobRestartsWithNewModelAndDropsStaleGain() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let first = h.makeQueue()
        try h.finalizeNewTake(into: first)
        let jobID = first.jobs[0].id
        first.storeOutputGain(0.5, model: modelA, forJob: jobID)

        // After an update that changed the model.
        let second = h.makeQueue()
        #expect(second.nextJobForAttempt()?.id == jobID)
        #expect(second.outputGain(forJob: jobID, model: modelB) == nil)
        #expect(try h.readQueueFile().jobs[0].gain == nil, "the stale gain is forgotten on disk too")
        #expect(second.outputGain(forJob: jobID, model: modelA) == nil)
    }

    @Test("While the model is not ready, jobs wait and none is dropped")
    func modelNotReadyKeepsJobsWaiting() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        try h.finalizeNewTake(into: queue)
        h.modelReady = false

        #expect(queue.nextJobForAttempt() == nil)
        #expect(queue.jobs.count == 1)
    }

    // MARK: - Attempt-start checks

    enum Refusal: String, CaseIterable, Sendable { case recovered, unfinalized, ownedBySession, replaced }

    @Test("A recovered, unfinalized, session-owned or replaced take never starts an attempt", arguments: Refusal.allCases)
    func refusedAtAttemptStart(_ refusal: Refusal) throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let url = try h.finalizeNewTake(into: queue)
        switch refusal {
        case .recovered: h.recoveredPaths = [url.path]
        case .unfinalized: h.unfinalizedPaths = [url.path]
        case .ownedBySession: h.sessionURL = url
        case .replaced:
            try FileManager.default.removeItem(at: url)
            try Data("another take".utf8).write(to: url)
        }

        #expect(queue.nextJobForAttempt() == nil)
        #expect(queue.jobs.isEmpty)
        #expect(try h.readQueueFile().jobs.isEmpty)
        #expect(queue.currentAttempt == nil)
    }

    @Test("The first acceptable job is returned after refused ones ahead of it are dropped")
    func refusedJobsAheadAreSkipped() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let bad = try h.finalizeNewTake(into: queue)
        let good = try h.finalizeNewTake(into: queue)
        h.unfinalizedPaths = [bad.path]

        #expect(queue.nextJobForAttempt()?.takePath == good.path)
        #expect(queue.jobs.map(\.takePath) == [good.path])
        #expect(queue.lastOutcome?.outcome == .skipped)
    }

    // MARK: - Attempts and status

    @Test("Progress is monotonic within an attempt and restarts at the next")
    func progressIsMonotonicWithinAnAttempt() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let url = try h.finalizeNewTake(into: queue)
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
        #expect(queue.jobs[0].attempts == 2)
    }

    @Test("Only the head job shows a pause; the others are waiting")
    func onlyHeadShowsPause() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let a = try h.finalizeNewTake(into: queue)
        let b = try h.finalizeNewTake(into: queue)

        queue.setPauseReasons([.battery, .sleep])

        #expect(queue.status(for: a) == .paused(.sleep))
        #expect(queue.status(for: b) == .queued)
    }

    @Test("Done carries the committed folder, and is kept only for the newest take")
    func doneCarriesCommittedFolder() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let url = try h.finalizeNewTake(into: queue)
        let folder = h.saveDirectory.appendingPathComponent("recording_x stems (1)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attempt, with: .done(folder: folder))

        #expect(queue.status(for: url) == .done(folder: folder))
        #expect(queue.lastOutcome?.outcome == .done)
        #expect(h.makeQueue().status(for: url) == .done(folder: folder), "Reveal still works after a relaunch")
        queue.cancel(mix: url)
        #expect(queue.status(for: url) == .done(folder: folder), "the ✕ never touches finished stems")

        let next = try h.finalizeNewTake(into: queue)
        #expect(queue.status(for: url) == .none)
        #expect(queue.status(for: next) == .queued)
    }

    @Test("A failed entry is kept only while it belongs to the newest take")
    func failedEntryKeptOnlyForNewestTake() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let a = try h.finalizeNewTake(into: queue)
        let space = StemsFailure.insufficientSpace(requiredBytes: 123_456)

        let attemptA = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attemptA, with: .failed(space))
        #expect(queue.status(for: a) == .failed(space))
        #expect(h.makeQueue().status(for: a) == .failed(space), "Try again survives a relaunch")

        // A newer take replaces the row, so the old failure has nowhere to show.
        let b = try h.finalizeNewTake(into: queue)
        #expect(queue.status(for: a) == .none)

        // A job that fails while a newer one waits is dropped at once.
        let c = try h.finalizeNewTake(into: queue)
        let nextJob = try #require(queue.nextJobForAttempt())
        let attemptB = try #require(queue.beginAttempt(jobID: nextJob.id))
        queue.finishAttempt(attemptB, with: .failed(.writeFailed))
        #expect(queue.status(for: b) == .none)
        #expect(queue.status(for: c) == .queued)
        #expect(queue.lastOutcome?.outcome == .failed)
        #expect(queue.lastOutcome?.reason == "write")
    }

    @Test("Try again moves a failed job back to waiting")
    func retryRequeues() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let url = try h.finalizeNewTake(into: queue)
        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attempt, with: .failed(.engine))

        queue.retry(mix: url)

        #expect(queue.status(for: url) == .queued)
        #expect(try h.readQueueFile().jobs.first?.phase == .queued)
        #expect(queue.nextJobForAttempt()?.takePath == url.path)
    }

    @Test("The ✕ removes a waiting job, stops a running one, and dismisses a failure")
    func cancelByMix() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let runner = SpyStemJobRunner()
        queue.runner = runner
        let running = try h.finalizeNewTake(into: queue)
        let waiting = try h.finalizeNewTake(into: queue)
        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))

        queue.cancel(mix: waiting)
        #expect(queue.status(for: waiting) == .none)
        #expect(runner.cancelled.isEmpty, "cancelling a waiting job leaves the attempt alone")

        queue.cancel(mix: running)
        #expect(queue.status(for: running) == .none)
        #expect(runner.cancelled == [attempt])
        #expect(queue.currentAttempt == nil)
        #expect(try h.readQueueFile().jobs.isEmpty)
        #expect(queue.lastOutcome?.reason == "user")

        let failed = try h.finalizeNewTake(into: queue)
        let second = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(second, with: .failed(.engine))
        queue.cancel(mix: failed)
        #expect(queue.status(for: failed) == .none)
        #expect(queue.lastOutcome?.outcome == .failed, "dismissing a failure keeps it for the support report")
    }

    // MARK: - pendingCleanup and lastOutcome

    @Test("A temp folder is recorded on disk before it may be created, and only with the exact name")
    func pendingCleanupIsWriteAhead() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let temp = h.saveDirectory.appendingPathComponent(".homerec-stems-\(UUID().uuidString)", isDirectory: true)

        #expect(queue.recordPendingCleanup(temp))
        #expect(try h.readQueueFile().pendingCleanup == [temp.path])
        #expect(!queue.recordPendingCleanup(h.saveDirectory.appendingPathComponent("recording_x stems")))
        #expect(!queue.recordPendingCleanup(h.saveDirectory.appendingPathComponent(".homerec-stems-\(UUID().uuidString.lowercased())")))

        queue.clearPendingCleanup(temp)
        #expect(try h.readQueueFile().pendingCleanup.isEmpty)
    }

    @Test("lastOutcome holds an outcome, a token and a date, and never a path or a name")
    func lastOutcomeHasNoPath() throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = h.makeQueue()
        let url = try h.finalizeNewTake(into: queue)
        let attempt = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(attempt, with: .failed(.insufficientSpace(requiredBytes: 9)))
        h.now = Date(timeIntervalSinceReferenceDate: 900_000_000)
        try h.finalizeNewTake(into: queue)
        queue.cancel(mix: try #require(queue.jobs.last).takeURL)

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

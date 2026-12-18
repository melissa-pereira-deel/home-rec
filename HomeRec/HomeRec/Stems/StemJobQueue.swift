//
//  StemJobQueue.swift
//  HomeRec
//
//  The persisted FIFO of takes waiting to be split into stems, and the single
//  owner of every fact about them: the jobs, the attempt in progress and its
//  progress, the pause reasons, and what `queue.json` says.
//
//  One owner on one actor is the point. A queue whose state is written from a
//  take callback, a runner task and the UI, each on its own path, is how
//  "four properties, three writers" bugs happen. Everything here is mutated on
//  the main actor, synchronously, and written to disk on every structural
//  change (never per progress tick), so what the UI shows, what the runner
//  starts and what survives a quit are the same list.
//
//  What this type does not do: run anything. It never starts a task, never
//  touches the engine, and never opens a take. The runner (`StemJobRunning`)
//  asks it for the next job, reports the attempt's progress and outcome back,
//  and is told synchronously when the job it is running goes away.
//

import Foundation
import Combine
import os

// MARK: - Runner seam

/// One attempt at separating one job. Reports from an attempt that is no
/// longer current (a late progress tick after a cancel, say) are ignored, so a
/// cancelled attempt can never move the status or finish the job.
nonisolated struct StemAttempt: Hashable, Sendable {
    let id: UUID
    let jobID: UUID
}

/// How an attempt ended.
nonisolated enum StemAttemptResult: Equatable, Sendable {
    /// Paused, quit or otherwise stopped before the end. The job waits at the
    /// head of the queue and its next attempt restarts from zero.
    case interrupted
    case done(folder: URL)
    case failed(StemsFailure)
    /// The take turned out to have nothing worth splitting.
    case skipped(StemSkipReason)
}

/// Why a job was dropped without stems, as found by an attempt.
nonisolated enum StemSkipReason: String, Sendable {
    case silent, short
}

/// What runs the queue's jobs. Implemented by the runner; the queue holds it
/// weakly and calls it synchronously on the main actor.
@MainActor
protocol StemJobRunning: AnyObject {
    /// A job became runnable outside a take: a retry. Not called when a take
    /// finalizes, because the recording gate is still closed then and opens
    /// in the same main-actor turn; the runner's gate handler picks the job
    /// up. Must return at once.
    func jobsDidBecomeRunnable()

    /// The job behind `attempt` is gone (cancelled, Stems turned off, or the
    /// model went away). Stop the attempt now. By the time this is called the
    /// queue has already forgotten the attempt, so anything it reports later
    /// is ignored.
    func cancelAttempt(_ attempt: StemAttempt)
}

// MARK: - Queue

@MainActor
final class StemJobQueue: ObservableObject {

    /// Facts the queue reads but does not own. Injected so every rule can be
    /// driven from a test.
    struct Dependencies {
        /// The model is installed and verified. While false nothing is
        /// enqueued and no attempt starts, but waiting jobs stay.
        var isModelReady: @MainActor () -> Bool
        /// The file the recorder's open session owns, if any.
        var sessionURL: @MainActor () -> URL?
        /// Paths the user has recovered after a crash.
        var recoveredPaths: @MainActor () -> Set<String>
        /// The current save folder, swept for orphaned temp folders at launch.
        var saveDirectory: @MainActor () -> URL
        /// Removes orphaned stems temp folders from these directories. The
        /// sweeper owns the name pattern; the queue only says where to look.
        var sweepTempFolders: @MainActor ([URL]) -> Void
        /// Whether a take's container was never finalized. Reads the header.
        var isUnfinalized: @MainActor (URL, AudioFormat) -> Bool = { StemsEligibility.isUnfinalized($0, format: $1) }
        var now: @MainActor () -> Date = { Date() }
    }

    /// In enqueue order. At most one failed or done entry, and only for the
    /// newest take.
    @Published private(set) var jobs: [StemJob] = []
    @Published private(set) var pauseReasons: Set<StemsPauseReason> = []
    @Published private(set) var currentAttempt: StemAttempt?
    /// The current attempt's progress. Never decreases within an attempt.
    @Published private(set) var currentFraction: Double = 0

    /// Whether Stems is on. Takes that finish while it is off never become
    /// jobs, and turning it on never looks back for them.
    private(set) var isEnabled: Bool
    /// For the support report: outcome, reason token and date, no path.
    private(set) var lastOutcome: StemLastOutcome?
    /// Temp folders an attempt may have created and not yet deleted.
    private(set) var pendingCleanup: [String] = []

    weak var runner: (any StemJobRunning)?

    let store: StemJobStore
    private let dependencies: Dependencies
    private let fileManager: FileManager

    /// Restores `queue.json` from `directory`, deletes the temp folders it
    /// lists, has the sweeper clear orphans beside every job and in the save
    /// folder, and drops jobs whose take has moved. Starts nothing.
    init(directory: URL, isEnabled: Bool, dependencies: Dependencies, fileManager: FileManager = .default) {
        self.store = StemJobStore(directory: directory, fileManager: fileManager)
        self.isEnabled = isEnabled
        self.dependencies = dependencies
        self.fileManager = fileManager
        restore()
    }

    // MARK: - The take-finalized hook

    /// Called by the recorder once per take whose file closed cleanly, before
    /// it reports the stop.
    ///
    /// Synchronous and bounded: one comparison per waiting job and one atomic
    /// write of a few KB. It never awaits, never opens the take, and never
    /// calls out to the runner, because it runs on the take's stop path.
    func takeDidFinalize(_ take: FinalizedTake) {
        let verdict = StemsEligibility.atEnqueue(
            take,
            isEnabled: isEnabled,
            isModelReady: isEnabled && dependencies.isModelReady()
        )
        guard verdict == .eligible, let identity = take.identity else {
            logRefusal(verdict)
            return
        }

        let path = take.url.standardizedFileURL.path
        let runningJobID = currentAttempt?.jobID
        // A new take supersedes every finished entry (they exist only for the
        // newest take's row), and any older job at the same path, which can
        // only be a file since replaced under a reused name.
        for job in jobs where job.id != runningJobID && (job.phase != .queued || job.takePath == path) {
            if job.phase == .queued { logCancel(job, reason: "moved") }
        }
        jobs.removeAll { $0.id != runningJobID && ($0.phase != .queued || $0.takePath == path) }

        let job = StemJob(
            id: UUID(),
            takePath: path,
            identity: identity,
            formatRawValue: take.format.rawValue,
            enqueuedAt: dependencies.now(),
            attempts: 0,
            phase: .queued,
            gain: nil
        )
        jobs.append(job)
        enforceCapacity()
        persist()
        StemsLogEvent.enqueue.log(["job": StemsLogEvent.id(job.id), "dur_s": Self.wholeSeconds(take.duration)])
    }

    // MARK: - UI API

    /// What the UI shows for `mix`.
    func status(for mix: URL) -> StemJobStatus {
        let path = mix.standardizedFileURL.path
        guard let job = jobs.last(where: { $0.takePath == path }) else { return .none }
        return StemJobStatus.project(
            job,
            runningFraction: currentAttempt?.jobID == job.id ? currentFraction : nil,
            isHead: job.id == headJobID,
            pauseReasons: pauseReasons
        )
    }

    /// The ✕. Removes a waiting or running job and stops its attempt. On a
    /// failed entry it dismisses the failure. Finished stems are never touched.
    func cancel(mix: URL) {
        let path = mix.standardizedFileURL.path
        guard let index = jobs.lastIndex(where: { $0.takePath == path }) else { return }
        let job = jobs[index]
        switch job.phase {
        case .done:
            return
        case .failed:
            jobs.remove(at: index)
            persist()
        case .queued:
            jobs.remove(at: index)
            let attempt = currentAttempt?.jobID == job.id ? takeCurrentAttempt() : nil
            lastOutcome = StemLastOutcome(.cancelled, reason: "user", date: dependencies.now())
            persist()
            logCancel(job, reason: "user")
            if let attempt { runner?.cancelAttempt(attempt) }
        }
    }

    /// "Try again" on a failed take: the job waits again, in its place.
    func retry(mix: URL) {
        guard isEnabled else { return }
        let path = mix.standardizedFileURL.path
        guard let index = jobs.lastIndex(where: { $0.takePath == path }),
              case .failed = jobs[index].phase else { return }
        jobs[index].phase = .queued
        persist()
        StemsLogEvent.enqueue.log(["job": StemsLogEvent.id(jobs[index].id)])
        runner?.jobsDidBecomeRunnable()
    }

    /// Turning Stems off stops the attempt and forgets every job, so turning
    /// it back on can never split a take recorded while it was off. The model
    /// stays installed.
    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled { removeAllJobs(reason: "off") }
    }

    /// The model became unavailable or was removed. Jobs are model-agnostic,
    /// but with no model to run them they would wait forever, so the queue
    /// turns off and clears, as the preference does.
    func modelBecameUnavailable() {
        isEnabled = false
        removeAllJobs(reason: "model")
    }

    // MARK: - Runner API

    /// Every reason that currently holds the head job back. Display only;
    /// the runner owns acting on them.
    func setPauseReasons(_ reasons: Set<StemsPauseReason>) {
        if reasons != pauseReasons { pauseReasons = reasons }
    }

    /// The job to attempt next, after re-checking it against the disk.
    ///
    /// Walks the waiting jobs in order and drops, with a log line, each whose
    /// take has moved, belongs to the open session, was recovered after a
    /// crash, or was never finalized. Returns nil while an attempt is in
    /// progress, while Stems is off, or while the model isn't ready (jobs
    /// keep waiting then; a model being prepared is not a reason to drop).
    func nextJobForAttempt() -> StemJob? {
        guard isEnabled, currentAttempt == nil, dependencies.isModelReady() else { return nil }
        var dropped = false
        defer { if dropped { persist() } }
        while let index = jobs.firstIndex(where: { $0.phase == .queued }) {
            let job = jobs[index]
            let verdict = attemptVerdict(for: job)
            if verdict == .eligible { return job }
            jobs.remove(at: index)
            dropped = true
            recordDrop(job, verdict: verdict)
        }
        return nil
    }

    /// Marks `jobID` as running. Returns nil if it can't start: Stems is off,
    /// another attempt is in progress, or the job isn't waiting.
    func beginAttempt(jobID: UUID) -> StemAttempt? {
        guard isEnabled, currentAttempt == nil,
              let index = jobs.firstIndex(where: { $0.id == jobID }),
              jobs[index].phase == .queued else { return nil }
        jobs[index].attempts += 1
        let attempt = StemAttempt(id: UUID(), jobID: jobID)
        currentAttempt = attempt
        currentFraction = 0
        persist()
        return attempt
    }

    /// Applies progress from the current attempt only, clamped to [0, 1] and
    /// never lower than what was already shown for it. Never persisted.
    func reportProgress(_ fraction: Double, for attempt: StemAttempt) {
        guard attempt == currentAttempt, fraction.isFinite else { return }
        let clamped = min(max(fraction, 0), 1)
        if clamped > currentFraction { currentFraction = clamped }
    }

    /// Ends the current attempt. A result from any other attempt is ignored.
    ///
    /// A failed or finished job is kept, for its row's "Try again" or Reveal,
    /// only if it is still the newest take; otherwise nothing would ever
    /// show it, and it is dropped. `lastOutcome` records it either way.
    func finishAttempt(_ attempt: StemAttempt, with result: StemAttemptResult) {
        guard attempt == currentAttempt else { return }
        currentAttempt = nil
        currentFraction = 0
        guard let index = jobs.firstIndex(where: { $0.id == attempt.jobID }) else { return }
        let isNewest = index == jobs.indices.last
        let now = dependencies.now()
        switch result {
        case .interrupted:
            return
        case .done(let folder):
            lastOutcome = StemLastOutcome(.done, date: now)
            if isNewest {
                jobs[index].phase = .done(folderPath: folder.standardizedFileURL.path)
            } else {
                jobs.remove(at: index)
            }
        case .failed(let failure):
            lastOutcome = StemLastOutcome(.failed, reason: failure.logToken, date: now)
            if isNewest {
                jobs[index].phase = .failed(failure)
            } else {
                jobs.remove(at: index)
            }
        case .skipped(let reason):
            lastOutcome = StemLastOutcome(.skipped, reason: reason.rawValue, date: now)
            jobs.remove(at: index)
        }
        persist()
    }

    /// Remembers the writer's gain for a job, with the model it came from.
    func storeOutputGain(_ outputGain: Float, model: SeparationModelID, forJob jobID: UUID) {
        guard outputGain.isFinite, let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[index].gain = StemJobGain(model: model, outputGain: outputGain)
        persist()
    }

    /// The remembered gain, only if it came from `model`. A gain from another
    /// model is forgotten here, so it is never applied to that model's output.
    func outputGain(forJob jobID: UUID, model: SeparationModelID) -> Float? {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
              let gain = jobs[index].gain else { return nil }
        guard gain.model == model else {
            jobs[index].gain = nil
            persist()
            return nil
        }
        return gain.outputGain
    }

    /// Records a temp folder **before** it is created. Returns whether the
    /// record is on disk; when it isn't, the caller must not create the
    /// folder, because a crash could then leave it behind unlisted.
    @discardableResult
    func recordPendingCleanup(_ folder: URL) -> Bool {
        guard Self.isTempFolderName(folder.lastPathComponent) else { return false }
        let path = folder.standardizedFileURL.path
        let isNew = !pendingCleanup.contains(path)
        if isNew { pendingCleanup.append(path) }
        let saved = persist()
        if !saved, isNew { pendingCleanup.removeAll { $0 == path } }
        return saved
    }

    /// Forgets a temp folder once it has been deleted or committed.
    func clearPendingCleanup(_ folder: URL) {
        let path = folder.standardizedFileURL.path
        guard pendingCleanup.contains(path) else { return }
        pendingCleanup.removeAll { $0 == path }
        persist()
    }

    // MARK: - Launch

    private func restore() {
        var needsSave = false
        switch store.load() {
        case .missing, .newerSchema:
            break
        case .corrupt:
            needsSave = true
        case .loaded(let file):
            jobs = file.jobs
            pendingCleanup = file.pendingCleanup
            lastOutcome = file.lastOutcome
        }

        let listed = pendingCleanup.count
        pendingCleanup.removeAll(where: removeTempFolder(atPath:))
        if pendingCleanup.count != listed {
            needsSave = true
            StemsLogEvent.sweep.log(["removed": String(listed - pendingCleanup.count)])
        }

        // Every persisted job's folder, moved ones included: a take moved
        // mid-attempt can still have its temp folder beside its old path.
        var directories = [dependencies.saveDirectory().standardizedFileURL]
        for job in jobs {
            let parent = job.takeURL.deletingLastPathComponent().standardizedFileURL
            if !directories.contains(parent) { directories.append(parent) }
        }
        dependencies.sweepTempFolders(directories)

        let restored = jobs
        jobs = restored.filter(isStillValidAtLaunch)
        if jobs.count != restored.count { needsSave = true }

        if !isEnabled, !jobs.isEmpty {
            for job in jobs where job.phase == .queued { logCancel(job, reason: "off") }
            lastOutcome = StemLastOutcome(.cancelled, reason: "off", date: dependencies.now())
            jobs.removeAll()
            needsSave = true
        }

        if needsSave { persist() }
    }

    private func isStillValidAtLaunch(_ job: StemJob) -> Bool {
        let isSameFile = job.format != nil && FileIdentity(atPath: job.takePath) == job.identity
        switch job.phase {
        case .queued:
            if !isSameFile {
                logCancel(job, reason: "moved")
                lastOutcome = StemLastOutcome(.cancelled, reason: "moved", date: dependencies.now())
            }
            return isSameFile
        case .failed:
            return isSameFile
        case .done(let folderPath):
            var isDirectory: ObjCBool = false
            return isSameFile && fileManager.fileExists(atPath: folderPath, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    /// Deletes a listed temp folder. Returns whether the entry can be
    /// forgotten: deleted, already gone, or not something the queue may
    /// delete. Only a directory with the exact temp-folder name is ever
    /// removed, so a damaged list can't point the launch sweep at anything
    /// of the user's.
    private func removeTempFolder(atPath path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"), Self.isTempFolderName(url.lastPathComponent) else {
            Log.stems.error("Ignored a pending cleanup entry that is not a stems temp folder")
            return true
        }
        // `attributesOfItem` does not follow a symbolic link, so a link with
        // the right name is never deleted through.
        guard let attributes = try? fileManager.attributesOfItem(atPath: path) else { return true }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { return true }
        do {
            try fileManager.removeItem(atPath: path)
            return true
        } catch {
            Log.stems.error("Could not delete a stems temp folder (error \((error as NSError).code, privacy: .public)); will retry next launch")
            return false
        }
    }

    /// `.homerec-stems-<UUID>`, with the UUID upper-case as `UUID().uuidString`
    /// writes it, and nothing else.
    nonisolated static func isTempFolderName(_ name: String) -> Bool {
        let prefix = ".homerec-stems-"
        guard name.hasPrefix(prefix) else { return false }
        let suffix = String(name.dropFirst(prefix.count))
        return suffix.count == 36 && suffix == suffix.uppercased() && UUID(uuidString: suffix) != nil
    }

    // MARK: - Helpers

    /// The job that runs next, or is running.
    private var headJobID: UUID? {
        currentAttempt?.jobID ?? jobs.first(where: { $0.phase == .queued })?.id
    }

    private func takeCurrentAttempt() -> StemAttempt? {
        defer {
            currentAttempt = nil
            currentFraction = 0
        }
        return currentAttempt
    }

    private func removeAllJobs(reason: String) {
        guard !jobs.isEmpty || currentAttempt != nil else { return }
        let attempt = takeCurrentAttempt()
        let cancelled = jobs.filter { $0.phase == .queued }
        jobs.removeAll()
        if !cancelled.isEmpty {
            lastOutcome = StemLastOutcome(.cancelled, reason: reason, date: dependencies.now())
        }
        persist()
        for job in cancelled { logCancel(job, reason: reason) }
        if let attempt { runner?.cancelAttempt(attempt) }
    }

    private func enforceCapacity() {
        while jobs.count > StemsPolicy.maximumJobs,
              let index = jobs.firstIndex(where: { $0.phase == .queued && $0.id != currentAttempt?.jobID }) {
            let job = jobs.remove(at: index)
            lastOutcome = StemLastOutcome(.cancelled, reason: "limit", date: dependencies.now())
            logCancel(job, reason: "limit")
        }
    }

    private func attemptVerdict(for job: StemJob) -> StemsEligibility.AttemptVerdict {
        guard let format = job.format else { return .unfinalized }
        return StemsEligibility.atAttemptStart(
            job,
            currentIdentity: FileIdentity(atPath: job.takePath),
            sessionURL: dependencies.sessionURL(),
            recoveredPaths: dependencies.recoveredPaths(),
            isUnfinalized: { dependencies.isUnfinalized(job.takeURL, format) }
        )
    }

    private func recordDrop(_ job: StemJob, verdict: StemsEligibility.AttemptVerdict) {
        let now = dependencies.now()
        switch verdict {
        case .eligible:
            return
        case .moved:
            lastOutcome = StemLastOutcome(.cancelled, reason: "moved", date: now)
            logCancel(job, reason: "moved")
        case .recovered:
            lastOutcome = StemLastOutcome(.skipped, reason: "recovered", date: now)
            StemsLogEvent.skip.log(["job": StemsLogEvent.id(job.id), "reason": "recovered"])
        case .ownedBySession, .unfinalized:
            lastOutcome = StemLastOutcome(.skipped, reason: "ineligible", date: now)
            StemsLogEvent.skip.log(["job": StemsLogEvent.id(job.id), "reason": "ineligible"])
        }
    }

    private func logRefusal(_ verdict: StemsEligibility.EnqueueVerdict) {
        switch verdict {
        case .eligible, .stemsOff:
            // Off is the user's choice, not news; nothing is logged per take.
            return
        case .tooShort:
            StemsLogEvent.skip.log(["reason": "short"])
        case .modelNotReady, .microphone, .noFile:
            StemsLogEvent.skip.log(["reason": "ineligible"])
        }
    }

    private func logCancel(_ job: StemJob, reason: String) {
        StemsLogEvent.cancel.log(["job": StemsLogEvent.id(job.id), "reason": reason])
    }

    /// Whole seconds for the log, without trapping on a value `Int` can't hold.
    private static func wholeSeconds(_ duration: TimeInterval) -> String {
        guard duration.isFinite, duration >= 0 else { return "0" }
        return String(Int(min(duration, 1e9)))
    }

    @discardableResult
    private func persist() -> Bool {
        store.save(StemQueueFile(jobs: jobs, pendingCleanup: pendingCleanup, lastOutcome: lastOutcome))
    }
}

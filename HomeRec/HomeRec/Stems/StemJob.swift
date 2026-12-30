//
//  StemJob.swift
//  HomeRec
//
//  The stems job queue's value types: what a finished take hands the queue,
//  what one persisted job is, what `queue.json` holds, the per-take status the
//  UI binds to, and the pure rules that decide which takes may become jobs.
//
//  Everything here is a `nonisolated` value with no shared state, so the
//  runner's tasks and the engine boundary can carry these freely. The one
//  owner of the queue's mutable state is `StemJobQueue`, on the main actor.
//
//  The rules are pure functions over facts the caller gathers, so every row
//  of the eligibility and status tables is testable without a file, a clock
//  or a recording.
//

import Foundation

// MARK: - Policy constants

nonisolated enum StemsPolicy {
    /// Takes shorter than this are never split. Stems of a few seconds are
    /// not worth a model load, and short takes are usually false starts.
    static let minimumDuration: TimeInterval = 10

    /// The most jobs the queue holds. Past it the oldest waiting job is
    /// dropped, so a backlog can't grow without bound while the Mac is busy.
    static let maximumJobs = 50

    /// Attempts a job gets before a retryable engine failure becomes final:
    /// the first, plus two retries. An attempt counts from the moment it
    /// starts, so one that crashes the app still counts and a take that
    /// crashes the engine can't loop forever across launches. An attempt
    /// that is interrupted (a new take, a quit, an update, heat, battery) is
    /// given back: stepping aside is never the job's fault.
    ///
    /// Memory pressure is the exception. The split may be what causes it, on a
    /// Mac with little memory, and would then be stopped and started again
    /// without end. An attempt that nothing else stopped counts.
    static let maximumAttempts = 3

    /// How long a take's identity read (`stat`) may take before the queue
    /// gives up on it. A volume that slow is treated as gone: a finished take
    /// is dropped, and an attempt waits for a later chance.
    static let identityTimeout: TimeInterval = 10

    /// Whether a take of this length is long enough to split. Shared by the
    /// enqueue check (clock duration) and the attempt-start check (the file's
    /// own length), so the boundary is the same in both.
    static func isLongEnough(_ duration: TimeInterval) -> Bool {
        duration >= minimumDuration
    }
}

// MARK: - Status vocabulary

/// Why a waiting job is not running. The order of the cases is the display
/// precedence: when several hold, the first one is the one shown.
nonisolated enum StemsPauseReason: String, CaseIterable, Hashable, Sendable {
    case recording, sleep, thermal, memoryPressure, lowPowerMode, battery

    /// The token the `stems.pause` log line carries, one to one.
    var logToken: StemsLogEvent.PauseToken {
        switch self {
        case .recording: .take
        case .sleep: .sleep
        case .thermal: .thermal
        case .memoryPressure: .memory
        case .lowPowerMode: .lowpower
        case .battery: .battery
        }
    }

    /// The reason to show when several hold, or nil when none does.
    static func primary(of reasons: Set<StemsPauseReason>) -> StemsPauseReason? {
        allCases.first(where: reasons.contains)
    }
}

/// Why a job ended without stems. Persisted with the job, so "Try again"
/// survives a relaunch.
nonisolated enum StemsFailure: Equatable, Hashable, Sendable, Codable {
    case engine
    case writeFailed
    /// Carries the space the job needed, for the "not enough space" tooltip.
    case insufficientSpace(requiredBytes: Int64)

    /// The `reason=` token for `stems.fail` and for `lastOutcome`.
    var logToken: String {
        switch self {
        case .engine: "engine"
        case .writeFailed: "write"
        case .insufficientSpace: "space"
        }
    }
}

nonisolated extension StemJob {
    /// Its stems are on disk. What is left of it is where they are.
    var isDone: Bool {
        if case .done = phase { return true }
        return false
    }
}

/// What the UI shows for one take. `skipped` and `cancelled` both read as
/// `none`: there is nothing to show for a take that won't get stems.
nonisolated enum StemJobStatus: Equatable, Sendable {
    case none
    case queued
    /// `fraction` never goes down within one attempt. A new attempt (after a
    /// pause, which restarts the job from zero) starts again at 0.
    case running(fraction: Double)
    case paused(StemsPauseReason)
    case failed(StemsFailure)
    /// The committed stems folder. Reveal uses this URL and never derives one
    /// from the take's name, which a collision suffix would make wrong.
    case done(folder: URL)

    /// Projects one job onto the status vocabulary.
    ///
    /// - Parameters:
    ///   - job: the take's job, or nil when it has none.
    ///   - runningFraction: the current attempt's progress when this job is
    ///     the one running, otherwise nil.
    ///   - isHead: whether this job runs next (or is running). Only the head
    ///     shows a pause; the jobs behind it are simply waiting.
    ///   - pauseReasons: every reason that currently holds.
    ///
    /// A pause outranks a running attempt: every pause cancels the attempt in
    /// the same main-actor turn, so "running" would only be true for the few
    /// microseconds before that cancel lands.
    static func project(
        _ job: StemJob?,
        runningFraction: Double?,
        isHead: Bool,
        pauseReasons: Set<StemsPauseReason>
    ) -> StemJobStatus {
        guard let job else { return .none }
        switch job.phase {
        case .done(let folderPath):
            return .done(folder: URL(fileURLWithPath: folderPath, isDirectory: true))
        case .failed(let failure):
            return .failed(failure)
        case .queued:
            if isHead, let reason = StemsPauseReason.primary(of: pauseReasons) {
                return .paused(reason)
            }
            if let runningFraction {
                return .running(fraction: runningFraction)
            }
            return .queued
        }
    }
}

// MARK: - The finalized take

/// A take whose file closed cleanly, as the recorder hands it to the queue.
///
/// Values only, and no file-system call to make one: the URL comes from the
/// session owner, the format and source kind were captured at start, and the
/// duration from the injected clock. It is built on the stop path, on the
/// main actor, where a `stat` on a hung network volume would hold up the
/// transition and the quit deadline; the queue reads the file's identity
/// later, off the main actor.
nonisolated struct FinalizedTake: Sendable, Equatable {
    let url: URL
    /// The file the encoder created for this take, so the queue can tell it
    /// from another one that has taken its name since. Nil if it was never
    /// identified; the queue then refuses the take, because nothing could
    /// tell it from another file at its path.
    let file: RecordingDrag?
    let format: AudioFormat
    let sourceKind: AudioSourceKind
    let duration: TimeInterval

    /// Keeps only the file's numbers. A job can wait for days, and the file
    /// itself would keep an external drive in use for as long.
    init(url: URL, file: RecordingDrag?, format: AudioFormat, sourceKind: AudioSourceKind, duration: TimeInterval) {
        self.url = url
        self.file = file?.current
        self.format = format
        self.sourceKind = sourceKind
        self.duration = duration
    }
}

// MARK: - Persisted job

/// The writer's clip-avoiding gain for a job, remembered with the model that
/// produced it, so a restarted attempt can skip its first pass, and a gain
/// from a different model is never reused.
nonisolated struct StemJobGain: Codable, Equatable, Sendable {
    let model: SeparationModelID
    let outputGain: Float
}

/// One take waiting for, or finished with, separation.
///
/// Jobs are model-agnostic: nothing here ties a job to the model that will
/// run it, so a job outlives a model update and simply restarts from zero
/// with whatever model is installed.
nonisolated struct StemJob: Codable, Equatable, Sendable, Identifiable {
    /// Where a job is. `running` is deliberately not a phase: an attempt never
    /// survives a relaunch, so a persisted job is either waiting or finished.
    enum Phase: Codable, Equatable, Sendable {
        case queued
        case failed(StemsFailure)
        /// Kept only for the newest take, so its Reveal can select the folder.
        case done(folderPath: String)
    }

    let id: UUID
    /// Absolute path, as `StemPath.canonical` spells it. The app isn't
    /// sandboxed, so a plain path is enough, as for the last recording.
    let takePath: String
    /// The take as it closed. A file at `takePath` with any other identity is
    /// a different file, and the job no longer applies to it.
    ///
    /// Nil while the job is provisional: enqueued on the stop path, before
    /// the identity read off the main actor has answered. A provisional job
    /// never starts an attempt.
    var identity: FileIdentity?
    /// The file the encoder created for the take. Whatever is at `takePath`
    /// when the job first gets an identity must be this file.
    ///
    /// Persisted, because the app may quit before that first read answers, and
    /// the next launch is then the one to make it. Nil only for a job written
    /// before this was kept, whose path is trusted as it was then.
    var file: RecordingDrag? = nil
    /// `AudioFormat`'s raw value; `AudioFormat` itself is not `Codable`.
    let formatRawValue: String
    let enqueuedAt: Date
    /// Attempts counted against `StemsPolicy.maximumAttempts`: started and
    /// not given back.
    var attempts: Int
    var phase: Phase
    var gain: StemJobGain?

    /// Says that it is a file: left out, `URL` would ask the disk, and this is
    /// read on the main actor.
    var takeURL: URL { URL(fileURLWithPath: takePath, isDirectory: false) }
    var format: AudioFormat? { AudioFormat(rawValue: formatRawValue) }

    private enum CodingKeys: String, CodingKey {
        case id, takePath, identity, file, formatRawValue = "format", enqueuedAt, attempts, phase, gain
    }
}

nonisolated extension StemJob {
    /// Written out for `file` alone: a file this build can't read counts as
    /// unknown. Its type belongs to the recorder, and a change to it must cost
    /// one check and not the whole queue, which one job that fails to decode
    /// would take with it.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            takePath: try container.decode(String.self, forKey: .takePath),
            identity: try container.decodeIfPresent(FileIdentity.self, forKey: .identity),
            file: try? container.decode(RecordingDrag.self, forKey: .file),
            formatRawValue: try container.decode(String.self, forKey: .formatRawValue),
            enqueuedAt: try container.decode(Date.self, forKey: .enqueuedAt),
            attempts: try container.decode(Int.self, forKey: .attempts),
            phase: try container.decode(Phase.self, forKey: .phase),
            gain: try container.decodeIfPresent(StemJobGain.self, forKey: .gain)
        )
    }
}

/// The last thing that happened to any job, kept for the support report.
///
/// Holds an outcome, a log token and a date, and nothing else: a support
/// report is sent by e-mail, and a take's name or path must never be in it.
/// The reason is checked against the log alphabet on the way in and on the
/// way back from disk, so a hand-edited file can't smuggle a path through.
nonisolated struct StemLastOutcome: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case done, failed, skipped, cancelled
    }

    let outcome: Kind
    let reason: String?
    let date: Date

    init(_ outcome: Kind, reason: String? = nil, date: Date) {
        self.outcome = outcome
        self.reason = reason.flatMap(Self.sanitized)
        self.date = date
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        outcome = try container.decode(Kind.self, forKey: .outcome)
        reason = try container.decodeIfPresent(String.self, forKey: .reason).flatMap(Self.sanitized)
        date = try container.decode(Date.self, forKey: .date)
    }

    private static func sanitized(_ reason: String) -> String? {
        StemsLogEvent.isValidValue(reason) ? reason : nil
    }
}

/// The whole of `queue.json`.
nonisolated struct StemQueueFile: Codable, Equatable, Sendable {
    /// Bumped on any change an older build could misread. An older build
    /// that finds a newer schema starts empty and leaves the file alone.
    static let currentSchema = 1

    var schema: Int = currentSchema
    /// FIFO: the first queued job runs first.
    var jobs: [StemJob] = []
    /// Temp folders recorded before they are created and cleared after they
    /// are deleted, so a crash can never orphan one: the next launch deletes
    /// whatever is still listed.
    var pendingCleanup: [String] = []
    var lastOutcome: StemLastOutcome?
}

// MARK: - Eligibility

/// Which takes may become jobs, and which jobs may still start an attempt.
nonisolated enum StemsEligibility {

    enum EnqueueVerdict: Equatable, Sendable {
        case eligible
        /// Stems was off when the take finished. Turning it on later never
        /// picks such a take up.
        case stemsOff
        case modelNotInstalled
        /// Only system audio and app takes are split; a voice or instrument
        /// recorded through an input has nothing to separate.
        case microphone
        case tooShort
        /// The recorder could not say which file it made, so nothing could
        /// tell the take from another file at its path.
        case unidentified
    }

    /// Decides at the moment a take closes cleanly, from values alone: no
    /// file-system call, so a refusal costs the stop path nothing. Failed,
    /// recovered and interrupted takes never get here: only a clean Stop
    /// calls the hook. Whether the file is really there is settled after,
    /// off the main actor.
    static func atEnqueue(_ take: FinalizedTake, isEnabled: Bool, isModelInstalled: Bool) -> EnqueueVerdict {
        guard isEnabled else { return .stemsOff }
        guard isModelInstalled else { return .modelNotInstalled }
        // Exhaustive with no `default`, so a new source kind can't become
        // eligible until someone decides it should.
        switch take.sourceKind {
        case .systemAll, .app: break
        case .microphone: return .microphone
        }
        guard StemsPolicy.isLongEnough(take.duration) else { return .tooShort }
        guard take.file != nil else { return .unidentified }
        return .eligible
    }

    enum AttemptVerdict: Equatable, Sendable {
        case eligible
        /// Moved, deleted, or replaced by another file at the same path.
        case moved
        /// The path belongs to the take being recorded right now.
        case ownedBySession
        /// The user recovered this file after a crash.
        case recovered
        /// The file's container was never finalized, or can't be read.
        case unfinalized
    }

    /// Re-checks a persisted job before an attempt opens its take, because
    /// the queue outlives launches and the file may have changed since.
    ///
    /// Pure, and run on the main actor: the facts about the file are read
    /// before, off it.
    ///
    /// - Parameter isUnfinalized: what the file's header says; nil when it has
    ///   not been read yet. The caller asks without it first, so that a file
    ///   refused for a cheaper reason is never opened.
    static func atAttemptStart(
        _ job: StemJob,
        currentIdentity: FileIdentity?,
        sessionURL: URL?,
        recoveredPaths: Set<String>,
        isUnfinalized: Bool?
    ) -> AttemptVerdict {
        guard let currentIdentity, let saved = job.identity, currentIdentity.isSavedFile(saved) else { return .moved }
        if let sessionURL, StemPath.canonical(sessionURL) == job.takePath { return .ownedBySession }
        if recoveredPaths.contains(where: { StemPath.canonical($0) == job.takePath }) { return .recovered }
        if isUnfinalized == true { return .unfinalized }
        return .eligible
    }
}

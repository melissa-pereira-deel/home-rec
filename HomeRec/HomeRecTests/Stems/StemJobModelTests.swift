//
//  StemJobModelTests.swift
//  HomeRecTests
//
//  The stems queue's pure rules: which takes may become jobs, which jobs may
//  still start an attempt, how a job projects onto the status the UI shows,
//  and the constants the rest of the feature reads. Tables, no timing.
//

import Testing
import Foundation
@testable import HomeRec

@MainActor
struct StemJobModelTests {

    // MARK: - Fixtures

    /// Any existing regular file gives a real identity; the test host's own
    /// executable needs no setup and leaves nothing behind.
    private static let identityPath: String = Bundle.main.executablePath!

    private var identity: FileIdentity { FileIdentity(atPath: Self.identityPath)! }

    private func take(kind: AudioSourceKind = .systemAll, duration: TimeInterval = 12) -> FinalizedTake {
        // A path that does not exist: the enqueue rules must not need a file.
        FinalizedTake(url: URL(fileURLWithPath: "/nonexistent/recording_a.wav"), format: .wav, sourceKind: kind, duration: duration)
    }

    private func job(path: String = "/tmp/recording_a.wav", phase: StemJob.Phase = .queued) -> StemJob {
        StemJob(
            id: UUID(), takePath: path, identity: identity, formatRawValue: "wav",
            enqueuedAt: Date(timeIntervalSinceReferenceDate: 0), attempts: 0, phase: phase, gain: nil
        )
    }

    // MARK: - Enqueue eligibility

    struct EnqueueRow: Sendable, CustomTestStringConvertible {
        let name: String
        let kind: AudioSourceKind
        let duration: TimeInterval
        let enabled: Bool
        let modelInstalled: Bool
        let expected: StemsEligibility.EnqueueVerdict
        var testDescription: String { name }
    }

    nonisolated static let enqueueRows: [EnqueueRow] = [
        .init(name: "system audio, 12 s", kind: .systemAll, duration: 12, enabled: true, modelInstalled: true, expected: .eligible),
        .init(name: "one app, 12 s", kind: .app, duration: 12, enabled: true, modelInstalled: true, expected: .eligible),
        .init(name: "exactly 10 s", kind: .systemAll, duration: 10, enabled: true, modelInstalled: true, expected: .eligible),
        .init(name: "9.99 s", kind: .systemAll, duration: 9.99, enabled: true, modelInstalled: true, expected: .tooShort),
        .init(name: "not a number", kind: .systemAll, duration: .nan, enabled: true, modelInstalled: true, expected: .tooShort),
        .init(name: "microphone", kind: .microphone, duration: 60, enabled: true, modelInstalled: true, expected: .microphone),
        .init(name: "Stems off", kind: .systemAll, duration: 60, enabled: false, modelInstalled: true, expected: .stemsOff),
        .init(name: "no model installed", kind: .systemAll, duration: 60, enabled: true, modelInstalled: false, expected: .modelNotInstalled),
    ]

    @Test("Enqueue eligibility table", arguments: enqueueRows)
    func enqueueEligibility(_ row: EnqueueRow) {
        let verdict = StemsEligibility.atEnqueue(
            take(kind: row.kind, duration: row.duration),
            isEnabled: row.enabled,
            isModelInstalled: row.modelInstalled
        )
        #expect(verdict == row.expected)
    }

    // MARK: - Attempt-start eligibility

    @Test("A job whose take is unchanged and unclaimed may start")
    func attemptEligible() {
        var reads = 0
        let verdict = StemsEligibility.atAttemptStart(
            job(), currentIdentity: identity, sessionURL: nil, recoveredPaths: [],
            isUnfinalized: { reads += 1; return false }
        )
        #expect(verdict == .eligible)
        #expect(reads == 1)
    }

    @Test("A different or missing file is moved, and its header is never read")
    func attemptMoved() {
        var reads = 0
        let missing = StemsEligibility.atAttemptStart(
            job(), currentIdentity: nil, sessionURL: nil, recoveredPaths: [],
            isUnfinalized: { reads += 1; return false }
        )
        #expect(missing == .moved)
        #expect(reads == 0)
    }

    @Test("The session's own file is refused")
    func attemptOwnedBySession() {
        let verdict = StemsEligibility.atAttemptStart(
            job(path: "/tmp/recording_a.wav"), currentIdentity: identity,
            sessionURL: URL(fileURLWithPath: "/tmp/./recording_a.wav"), recoveredPaths: [],
            isUnfinalized: { false }
        )
        #expect(verdict == .ownedBySession)
    }

    @Test("A recovered file is refused")
    func attemptRecovered() {
        let verdict = StemsEligibility.atAttemptStart(
            job(path: "/tmp/recording_a.wav"), currentIdentity: identity, sessionURL: nil,
            recoveredPaths: ["/tmp/recording_a.wav"], isUnfinalized: { false }
        )
        #expect(verdict == .recovered)
    }

    @Test("An unfinalized file is refused")
    func attemptUnfinalized() {
        let verdict = StemsEligibility.atAttemptStart(
            job(), currentIdentity: identity, sessionURL: nil, recoveredPaths: [],
            isUnfinalized: { true }
        )
        #expect(verdict == .unfinalized)
    }

    /// The default detector against real encoder output: a clean close
    /// passes, a crash snapshot is refused.
    @Test("The default unfinalized check uses the format's own detector")
    func defaultUnfinalizedDetector() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stems-unfinalized-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pair = try StemsWAVFixtures.makeFinalizedAndCrashed(in: dir)

        #expect(StemsEligibility.isUnfinalized(pair.finalized, format: .wav) == false)
        #expect(StemsEligibility.isUnfinalized(pair.crashed, format: .wav) == true)
        // Unreadable counts as unfinalized: a doubt never opens the file.
        #expect(StemsEligibility.isUnfinalized(dir.appendingPathComponent("missing.wav"), format: .wav) == true)
    }

    // MARK: - Status projection

    struct ProjectionRow: Sendable, CustomTestStringConvertible {
        let name: String
        let phase: StemJob.Phase?
        let runningFraction: Double?
        let isHead: Bool
        let reasons: Set<StemsPauseReason>
        let expected: StemJobStatus
        var testDescription: String { name }
    }

    nonisolated static let projectionRows: [ProjectionRow] = [
        .init(name: "no job", phase: nil, runningFraction: nil, isHead: false, reasons: [.battery], expected: .none),
        .init(name: "waiting", phase: .queued, runningFraction: nil, isHead: true, reasons: [], expected: .queued),
        .init(name: "waiting behind the head", phase: .queued, runningFraction: nil, isHead: false, reasons: [.thermal], expected: .queued),
        .init(name: "running", phase: .queued, runningFraction: 0.34, isHead: true, reasons: [], expected: .running(fraction: 0.34)),
        .init(name: "head paused", phase: .queued, runningFraction: nil, isHead: true, reasons: [.battery], expected: .paused(.battery)),
        .init(name: "pause outranks running", phase: .queued, runningFraction: 0.5, isHead: true, reasons: [.recording], expected: .paused(.recording)),
        .init(name: "first reason in enum order wins", phase: .queued, runningFraction: nil, isHead: true,
              reasons: [.battery, .thermal, .lowPowerMode], expected: .paused(.thermal)),
        .init(name: "failed ignores pauses", phase: .failed(.insufficientSpace(requiredBytes: 42)), runningFraction: nil, isHead: false,
              reasons: [.sleep], expected: .failed(.insufficientSpace(requiredBytes: 42))),
        .init(name: "done carries the committed folder", phase: .done(folderPath: "/tmp/recording_a stems (1)"), runningFraction: nil, isHead: false,
              reasons: [.sleep], expected: .done(folder: URL(fileURLWithPath: "/tmp/recording_a stems (1)", isDirectory: true))),
    ]

    @Test("Status projection table", arguments: projectionRows)
    func statusProjection(_ row: ProjectionRow) {
        let status = StemJobStatus.project(
            row.phase.map { job(phase: $0) },
            runningFraction: row.runningFraction,
            isHead: row.isHead,
            pauseReasons: row.reasons
        )
        #expect(status == row.expected)
    }

    @Test("Pause reasons map one to one onto the log tokens")
    func pauseReasonTokens() {
        let tokens = StemsPauseReason.allCases.map(\.logToken)
        #expect(tokens == [.take, .sleep, .thermal, .memory, .lowpower, .battery])
        #expect(Set(tokens).count == StemsLogEvent.PauseToken.allCases.count)
    }

    @Test("Failure tokens pass the log alphabet")
    func failureTokens() {
        let failures: [StemsFailure] = [.engine, .writeFailed, .insufficientSpace(requiredBytes: 1)]
        #expect(failures.map(\.logToken) == ["engine", "write", "space"])
        for failure in failures { #expect(StemsLogEvent.isValidValue(failure.logToken)) }
    }

    // MARK: - Engine outcomes

    struct EngineErrorRow: Sendable, CustomTestStringConvertible {
        let error: SeparationError
        let expected: StemAttemptResult
        var testDescription: String { "\(error)" }
    }

    nonisolated static let engineErrorRows: [EngineErrorRow] = [
        .init(error: .silentInput, expected: .skipped(.silent)),
        .init(error: .inputUnreadable, expected: .skipped(.ineligible)),
        .init(error: .unsupportedInput("5.1"), expected: .skipped(.ineligible)),
        .init(error: .resamplingFailed, expected: .skipped(.ineligible)),
        .init(error: .inputChanged, expected: .retryableFailure),
        .init(error: .inferenceFailed(segment: 3), expected: .retryableFailure),
        .init(error: .nonFiniteOutput(segment: 3), expected: .retryableFailure),
        .init(error: .modelUnavailable, expected: .failed(.engine)),
        .init(error: .modelContractMismatch, expected: .failed(.engine)),
        .init(error: .busy, expected: .failed(.engine)),
    ]

    @Test("Every engine error maps to one attempt result", arguments: engineErrorRows)
    func engineErrorMapping(_ row: EngineErrorRow) {
        #expect(StemAttemptResult.forEngineError(row.error) == row.expected)
    }

    @Test("Skip reasons are documented stems.skip tokens")
    func skipReasonsAreLogTokens() {
        let reasons: [StemSkipReason] = [.silent, .short, .ineligible]
        for reason in reasons {
            #expect(StemsLogEvent.skip.documentedReasons?.contains(reason.rawValue) == true, "\(reason)")
        }
    }

    // MARK: - Per-build storage

    @Test("Debug and Release builds keep their stems state in different folders")
    func appDataFolderPerBuild() {
        let base = URL(fileURLWithPath: "/Users/someone/Library/Application Support", isDirectory: true)
        let release = StemsComposition.appDataFolder(inApplicationSupport: base, isDebugBuild: false)
        let debug = StemsComposition.appDataFolder(inApplicationSupport: base, isDebugBuild: true)
        #expect(release.path == "/Users/someone/Library/Application Support/Home Rec")
        #expect(debug.path == "/Users/someone/Library/Application Support/Home Rec Debug")
        #expect(StemJobStore.directory(inAppDataFolder: release).path == "/Users/someone/Library/Application Support/Home Rec/Stems")
        #expect(StemJobStore.directory(inAppDataFolder: debug).path == "/Users/someone/Library/Application Support/Home Rec Debug/Stems")
    }

    /// The test host is a Debug build, so the process default must be the
    /// Debug folder: a test run never touches the installed app's queue.
    @Test("This Debug process uses the Debug folder")
    func defaultFolderIsDebugHere() {
        #expect(StemsComposition.defaultApplicationSupportDirectory().lastPathComponent == "Home Rec Debug")
    }

    // MARK: - Constants

    @Test("The stems reserve is the recording minimum plus exactly 1 GiB")
    func reserveConstant() {
        #expect(DiskSpace.stemsReserveBytes == DiskSpace.minimumBytesToRecord + 1_073_741_824)
        #expect(DiskSpace.stemsReserveBytes == 1_178_599_424)
    }

    @Test("Policy constants")
    func policyConstants() {
        #expect(StemsPolicy.minimumDuration == 10)
        #expect(StemsPolicy.maximumJobs == 50)
        #expect(StemsPolicy.maximumAttempts == 3)
        #expect(StemsPolicy.isLongEnough(10))
        #expect(!StemsPolicy.isLongEnough(9.999))
    }

    // MARK: - lastOutcome sanitising

    @Test("A last outcome never keeps a reason that could be a path or a sentence")
    func lastOutcomeSanitises() throws {
        #expect(StemLastOutcome(.failed, reason: "/Users/me/Desktop/recording_a.wav", date: .now).reason == nil)
        #expect(StemLastOutcome(.failed, reason: "space", date: .now).reason == "space")

        let tampered = #"{"outcome":"failed","reason":"\/Users\/me\/My Take.wav","date":0}"#
        let decoded = try JSONDecoder().decode(StemLastOutcome.self, from: Data(tampered.utf8))
        #expect(decoded.reason == nil)
        #expect(decoded.outcome == .failed)
    }
}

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

    private func take(
        kind: AudioSourceKind = .systemAll,
        duration: TimeInterval = 12,
        hasFile: Bool = true
    ) -> FinalizedTake {
        FinalizedTake(
            url: URL(fileURLWithPath: Self.identityPath),
            format: .wav,
            sourceKind: kind,
            duration: duration,
            identity: hasFile ? identity : nil
        )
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
        let modelReady: Bool
        let hasFile: Bool
        let expected: StemsEligibility.EnqueueVerdict
        var testDescription: String { name }
    }

    nonisolated static let enqueueRows: [EnqueueRow] = [
        .init(name: "system audio, 12 s", kind: .systemAll, duration: 12, enabled: true, modelReady: true, hasFile: true, expected: .eligible),
        .init(name: "one app, 12 s", kind: .app, duration: 12, enabled: true, modelReady: true, hasFile: true, expected: .eligible),
        .init(name: "exactly 10 s", kind: .systemAll, duration: 10, enabled: true, modelReady: true, hasFile: true, expected: .eligible),
        .init(name: "9.99 s", kind: .systemAll, duration: 9.99, enabled: true, modelReady: true, hasFile: true, expected: .tooShort),
        .init(name: "not a number", kind: .systemAll, duration: .nan, enabled: true, modelReady: true, hasFile: true, expected: .tooShort),
        .init(name: "microphone", kind: .microphone, duration: 60, enabled: true, modelReady: true, hasFile: true, expected: .microphone),
        .init(name: "Stems off", kind: .systemAll, duration: 60, enabled: false, modelReady: true, hasFile: true, expected: .stemsOff),
        .init(name: "model not ready", kind: .systemAll, duration: 60, enabled: true, modelReady: false, hasFile: true, expected: .modelNotReady),
        .init(name: "no file", kind: .systemAll, duration: 60, enabled: true, modelReady: true, hasFile: false, expected: .noFile),
    ]

    @Test("Enqueue eligibility table", arguments: enqueueRows)
    func enqueueEligibility(_ row: EnqueueRow) {
        let verdict = StemsEligibility.atEnqueue(
            take(kind: row.kind, duration: row.duration, hasFile: row.hasFile),
            isEnabled: row.enabled,
            isModelReady: row.modelReady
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

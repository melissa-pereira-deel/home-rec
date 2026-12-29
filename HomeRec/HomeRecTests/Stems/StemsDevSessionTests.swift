//
//  StemsDevSessionTests.swift
//  HomeRecTests
//
//  The developer's launch arguments: which are followed, what a wrong one does
//  (a sentence in the log, and nothing else), and that nothing written carries
//  a path or outlives the session.
//

#if DEBUG
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsDevSessionTests {

    private nonisolated static let sha = String(repeating: "ab", count: 32)

    struct Row: Sendable, CustomTestStringConvertible {
        var path: String?
        var sha256: String?
        let expected: StemsDevSession.Request
        var testDescription: String { "\(path ?? "-") \(sha256?.prefix(6) ?? "-")" }
    }

    nonisolated static let rows: [Row] = [
        Row(expected: .none),
        Row(path: "/models/a b.aar", sha256: sha,
            expected: .install(LocalModelArchive(url: URL(fileURLWithPath: "/models/a b.aar"), expectedSHA256: sha))),
        Row(path: "/models/a.aar", sha256: " " + sha.uppercased() + "\n",
            expected: .install(LocalModelArchive(url: URL(fileURLWithPath: "/models/a.aar"), expectedSHA256: sha))),
        Row(path: "~/a.aar", sha256: sha,
            expected: .install(LocalModelArchive(url: URL(fileURLWithPath: NSHomeDirectory() + "/a.aar"), expectedSHA256: sha))),
        Row(path: "/models/a.aar", expected: .refused("the archive's SHA-256 is missing")),
        Row(sha256: sha, expected: .refused("a SHA-256 was given without an archive")),
        Row(path: "models/a.aar", sha256: sha, expected: .refused("the archive's path must be absolute")),
        Row(path: "", sha256: sha, expected: .refused("the archive's path must be absolute")),
        Row(path: "/models/a.aar", sha256: "abc", expected: .refused("the SHA-256 is not 64 hexadecimal digits")),
        Row(path: "/models/a.aar", sha256: String(repeating: "z", count: 64),
            expected: .refused("the SHA-256 is not 64 hexadecimal digits")),
    ]

    @Test("Each pair of launch arguments asks for one thing", arguments: rows)
    func request(_ row: Row) {
        #expect(StemsDevSession.Request(path: row.path, sha256: row.sha256) == row.expected)
    }

    @Test("With no arguments there is no session, and Stems follows the preference")
    func noArgumentsNoSession() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        #expect(rig.devLines.isEmpty)
        #expect(!rig.queue.isEnabled)
    }

    @Test("Arguments that can't be followed are refused in one line and turn nothing on")
    func refusedArguments() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        rig.defaults.set("/secret folder/model.aar", forKey: StemsFeature.devArchivePathDefaultsKey)
        await rig.launch()
        await settle()
        #expect(rig.devLines.count == 1)
        #expect(rig.devLines.first?.contains("the archive's SHA-256 is missing") == true)
        #expect(!rig.queue.isEnabled)
        #expect(rig.models.state == .unavailable)
        #expect(rig.names(in: rig.appDataFolder) == nil)
    }

    @Test("A wrong path or a wrong hash is reported and leaves Stems without a model",
          arguments: [false, true])
    func wrongArchive(exists: Bool) async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try rig.nameArchive("gains", sha256: Self.sha)
        if !exists { rig.defaults.set("/nowhere/secret.aar", forKey: StemsFeature.devArchivePathDefaultsKey) }
        await rig.launch()
        let failure: ModelInstallFailure = exists ? .integrity : .other
        await waitUntil("the refusal", timeout: ModelInstallRig.coreMLTimeout) { rig.models.state == .failed(failure) }
        await waitUntil("the report") { rig.devLines.last?.contains("can't be used") == true }
        if exists { #expect(rig.devLines.last?.contains("SHA-256") == true) }
        #expect(rig.devLines.allSatisfy { !$0.contains("/") && !$0.contains("secret") && !$0.contains(".aar") })
        #expect(rig.spy.compileCount == 0)

        // A take then isn't split. Whether it waits, as after any failed setup,
        // depends on which was read first at launch: with the queue's file
        // before the store, Stems was off by the time the archive was tried.
        let take = try await rig.recordTake()
        await rig.queue.waitUntilSettled()
        #expect(!rig.models.isModelInstalled)
        #expect(rig.queue.jobs.allSatisfy { $0.phase == .queued } && rig.queue.currentAttempt == nil)
        #expect(rig.names(in: rig.saveDirectory) == [take.lastPathComponent])
    }

    /// A first run, from launch arguments to stems, as a developer reads it.
    @Test("The log follows the model and the job to the end, with no path in it, and the preference is untouched",
          .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
    func progress() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try await rig.launch(installing: "gains")
        #expect(rig.queue.isEnabled)
        let take = try await rig.recordTake()
        let job = try #require(rig.queue.jobs.first)
        await rig.passDelaysAfterTake()
        await rig.waitForOutcome(.done)
        await waitUntil("the last line") { rig.devLines.last?.contains("done") == true }

        let reference = try #require(rig.models.modelReference)
        let prefix = "job \(StemsLogEvent.id(job.id)): "
        #expect(rig.devLines.first == "Stems is on for this session; takes are split once the model is ready")
        #expect(rig.devLines.contains("the model is ready: \(reference)"))
        let ofJob = rig.devLines.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        #expect(ofJob.contains("waiting its turn"))
        #expect(ofJob.contains { $0.hasPrefix("splitting, ") })
        #expect(ofJob.last == "done; the stems folder is beside the take")
        #expect(ofJob.count < 20, "more than a line per tenth")
        let name = take.deletingPathExtension().lastPathComponent
        #expect(rig.devLines.allSatisfy { !$0.contains("/") && !$0.contains(name) })
        #expect(rig.defaults.object(forKey: StemsFeature.enabledPreferenceKey) == nil)

        // The next launch without the arguments goes by the preference again.
        await rig.startNextLaunch()
        rig.defaults.removeObject(forKey: StemsFeature.devArchivePathDefaultsKey)
        rig.defaults.removeObject(forKey: StemsFeature.devArchiveSHA256DefaultsKey)
        await rig.launch()
        #expect(!rig.queue.isEnabled)
    }

    @Test("Every state and status has a line of its own, with no path")
    func lines() {
        let folder = URL(fileURLWithPath: "/secret/take stems")
        let states: [ModelInstallState] = [
            .unavailable, .waitingForRecording, .downloading(received: 1, total: 2), .preparing, .installed(version: "1"),
            .failed(.integrity), .failed(.noSpace(requiredBytes: 5)), .failed(.offline), .failed(.other),
            .failed(.downloadNotAvailable),
        ]
        let statuses: [StemJobStatus] = [
            .queued, .running(fraction: 0.5), .paused(.recording), .paused(.battery), .failed(.engine),
            .done(folder: folder),
        ]
        let lines = states.map { StemsDevSession.line(for: $0, reference: "local@1", lastFailure: nil) }
            + statuses.map { StemsDevSession.line(for: $0) }
        #expect(Set(lines).count == lines.count)
        #expect(lines.allSatisfy { !$0.contains("/") && !$0.contains("secret") })
        #expect(StemsDevSession.line(for: .running(fraction: 0.99)) == "splitting, 90%")
        #expect(StemsDevSession.line(for: .installed(version: "1"), reference: "local@1", lastFailure: .integrity)
            .contains("the last install had a problem"))
    }
}
#endif

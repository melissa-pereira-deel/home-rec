//
//  StemsDiagnosticsTests.swift
//  HomeRecTests
//
//  The Stems section of a support report: built from state, present only
//  when the feature is on, never naming a take, small enough that the e-mail
//  still fits its link, and fed by a last outcome that survives a relaunch.
//
//  Every test passes its snapshot explicitly or injects the gate's inputs, so
//  nothing here reads `UserDefaults.standard` or registers a provider.
//

import Testing
import Foundation
@testable import HomeRec

@MainActor
struct StemsDiagnosticsTests {

    private static let home = "/Users/jdoe"
    /// 2026-12-11T14:40:00Z.
    private static let outcomeDate = Date(timeIntervalSince1970: 1_797_000_000)

    private static let full = StemsDiagnosticsSnapshot(
        isShipping: true,
        isTurnedOn: true,
        capability: .supported(.standard),
        modelReference: "htdemucs-4s@1.0.0",
        installState: .installed(version: "1.0.0"),
        lastInstallFailure: .noSpace(requiredBytes: 356_515_840),
        queue: .init(length: 3, isAttemptRunning: false, isLockedByNewerVersion: false, pauseReasons: [.battery, .thermal]),
        isFolderInUseElsewhere: true,
        lastOutcome: StemLastOutcome(.failed, reason: "space", date: outcomeDate)
    )

    private static let fullLines = [
        "Stems:",
        "Shipping: yes",
        "Turned on: yes",
        "Capability: supported (standard)",
        "Model: htdemucs-4s@1.0.0, installed 1.0.0",
        "Last install failure: no space, needs 356515840 bytes",
        "Queue: 3 jobs",
        "On hold: heat, battery, another copy of the app has the folder",
        "Last job: failed (space) at 2026-12-11T14:40:00Z"
    ]

    private func emailBody(
        logLines: [String] = ["[recorder] Recording started"],
        stems: StemsDiagnosticsSnapshot?
    ) throws -> (link: URL, body: String) {
        let link = try #require(Diagnostics.reportEmailURL(
            appVersion: "1.2.0 (10200)",
            systemVersion: "Version 26.1 (Build 25B78)",
            logLines: logLines,
            homeDirectory: Self.home,
            stems: stems
        ))
        let components = try #require(URLComponents(url: link, resolvingAgainstBaseURL: false))
        let body = try #require(components.queryItems?.first { $0.name == "body" }?.value)
        return (link, body)
    }

    // MARK: - Present when on, absent when dark

    @Test("With the feature on, the report and the e-mail carry the Stems section before the log")
    func sectionPresentWhenEnabled() throws {
        let gated = StemsDiagnostics.snapshot(provider: { Self.full }, isEnabled: { true })
        let stems = try #require(gated)

        let report = Diagnostics.report(logLines: ["[recorder] newest"], homeDirectory: Self.home, stems: stems)
        let section = "\n\n" + Self.fullLines.joined(separator: "\n") + "\n\nRecent log entries:"
        #expect(report.contains(section), "the section must sit, whole, between the header and the log")
        let generated = try #require(report.range(of: "Generated:"))
        let heading = try #require(report.range(of: "\nStems:\n"))
        #expect(generated.upperBound < heading.lowerBound)

        let body = try emailBody(stems: stems).body
        let crlf = (Self.fullLines + ["", "Recent log entries:"]).joined(separator: "\r\n")
        #expect(body.contains(crlf))
    }

    @Test("Dark, the section is absent entirely: not even a heading saying it is off")
    func sectionAbsentWhenDark() throws {
        var providerCalls = 0
        let dark = StemsDiagnostics.snapshot(provider: { providerCalls += 1; return Self.full }, isEnabled: { false })
        #expect(dark == nil)
        #expect(providerCalls == 0, "a dark build must not build the snapshot")

        for text in [Diagnostics.report(logLines: ["x"], homeDirectory: Self.home, stems: nil),
                     try emailBody(stems: nil).body] {
            #expect(!text.contains("Stems"))
            #expect(!text.contains("Last job:"))
        }
    }

    @Test("With no provider registered the gate reads nothing, and today's report has no section")
    func noProviderReadsNothing() throws {
        let none = StemsDiagnostics.snapshot(provider: nil, isEnabled: {
            Issue.record("the enable switch (a defaults read in Debug) was consulted with nothing registered")
            return true
        })
        #expect(none == nil)

        // The default argument path, as the menu actions call it.
        #expect(StemsDiagnostics.snapshotProvider == nil, "nothing registers a provider until the feature is wired")
        #expect(!Diagnostics.report(logLines: ["x"], homeDirectory: Self.home).contains("Stems"))
        let link = try #require(Diagnostics.reportEmailURL(
            appVersion: "1", systemVersion: "26", logLines: ["x"], homeDirectory: Self.home
        ))
        #expect(!(link.absoluteString.removingPercentEncoding ?? "").contains("Stems"))
    }

    // MARK: - Every field

    @Test("Every field is rendered: shipping, on or off, capability, model and install state, install failure, queue, what holds it, last job")
    func everyFieldRendered() {
        #expect(StemsDiagnostics.lines(for: Self.full) == Self.fullLines)
    }

    struct Row: Sendable, CustomTestStringConvertible {
        let snapshot: StemsDiagnosticsSnapshot
        let line: String
        var testDescription: String { line }
    }

    nonisolated static let rows: [Row] = {
        func with(_ change: (inout StemsDiagnosticsSnapshot) -> Void) -> StemsDiagnosticsSnapshot {
            var snapshot = StemsDiagnosticsSnapshot()
            change(&snapshot)
            return snapshot
        }
        func held(by reasons: Set<StemsPauseReason>) -> StemsDiagnosticsSnapshot {
            with { $0.queue = .init(length: 1, isAttemptRunning: false, isLockedByNewerVersion: false, pauseReasons: reasons) }
        }
        let date = Date(timeIntervalSince1970: 1_797_000_000)
        return [
            Row(snapshot: with { $0.isShipping = false }, line: "Shipping: no (developer switch on)"),
            Row(snapshot: with { _ in }, line: "Turned on: unknown"),
            Row(snapshot: with { $0.isTurnedOn = true }, line: "Turned on: yes"),
            Row(snapshot: with { $0.isTurnedOn = false }, line: "Turned on: no"),
            Row(snapshot: with { _ in }, line: "Capability: unknown"),
            Row(snapshot: with { $0.capability = .supported(.constrained) }, line: "Capability: supported (constrained)"),
            Row(snapshot: with { $0.capability = .unsupported(.rosetta) }, line: "Capability: unsupported (rosetta)"),
            Row(snapshot: with { $0.capability = .unsupported(.intel) }, line: "Capability: unsupported (intel)"),
            Row(snapshot: with { $0.capability = .unsupported(.belowMinimumMemory) }, line: "Capability: unsupported (below minimum memory)"),
            Row(snapshot: with { $0.capability = .unsupported(.noGPU) }, line: "Capability: unsupported (no gpu)"),
            Row(snapshot: with { _ in }, line: "Model: none, state unknown"),
            Row(snapshot: with { $0.installState = .unavailable }, line: "Model: none, unavailable"),
            Row(snapshot: with { $0.modelReference = "htdemucs@2"; $0.installState = .notInstalled }, line: "Model: htdemucs@2, not installed"),
            Row(snapshot: with { $0.installState = .waitingForRecording }, line: "Model: none, download waiting for a recording to end"),
            Row(snapshot: with { $0.installState = .downloading(received: 425, total: 1_000) }, line: "Model: none, downloading 42%"),
            Row(snapshot: with { $0.installState = .downloading(received: 5, total: 0) }, line: "Model: none, downloading"),
            Row(snapshot: with { $0.installState = .preparing }, line: "Model: none, preparing"),
            Row(snapshot: with { $0.installState = .failed(.offline) }, line: "Model: none, failed (offline)"),
            Row(snapshot: with { $0.installState = .failed(.integrity) }, line: "Model: none, failed (integrity check failed)"),
            Row(snapshot: with { $0.installState = .failed(.downloadNotAvailable) }, line: "Model: none, failed (download not available)"),
            Row(snapshot: with { _ in }, line: "Last install failure: none"),
            Row(snapshot: with { $0.lastInstallFailure = .other }, line: "Last install failure: other"),
            // Why is in the log.
            Row(snapshot: with { $0.installState = .failed(.notWorking) }, line: "Model: none, failed (not working)"),
            Row(snapshot: with { $0.lastInstallFailure = .notWorking }, line: "Last install failure: not working"),
            Row(snapshot: with { _ in }, line: "Queue: unknown"),
            Row(snapshot: with { $0.queue = .init(length: 0, isAttemptRunning: false, isLockedByNewerVersion: false) }, line: "Queue: 0 jobs"),
            Row(snapshot: with { $0.queue = .init(length: 1, isAttemptRunning: false, isLockedByNewerVersion: true) }, line: "Queue: 1 job, locked by a newer version"),
            Row(snapshot: with { $0.queue = .init(length: 3, isAttemptRunning: true, isLockedByNewerVersion: false) }, line: "Queue: 3 jobs, 1 running"),
            Row(snapshot: with { _ in }, line: "On hold: unknown"),
            Row(snapshot: with { $0.isFolderInUseElsewhere = true }, line: "On hold: another copy of the app has the folder"),
            Row(snapshot: held(by: []), line: "On hold: no"),
            Row(snapshot: held(by: [.recording]), line: "On hold: a recording"),
            Row(snapshot: held(by: [.sleep]), line: "On hold: sleep"),
            Row(snapshot: held(by: [.thermal]), line: "On hold: heat"),
            Row(snapshot: held(by: [.memoryPressure]), line: "On hold: memory pressure"),
            Row(snapshot: held(by: [.lowPowerMode]), line: "On hold: low power mode"),
            Row(snapshot: held(by: [.battery]), line: "On hold: battery"),
            Row(snapshot: held(by: Set(StemsPauseReason.allCases)),
                line: "On hold: a recording, sleep, heat, memory pressure, low power mode, battery"),
            Row(snapshot: with { $0.queue = .init(length: 1, isAttemptRunning: false, isLockedByNewerVersion: false, isCheckingJobs: true) },
                line: "On hold: checking the waiting recordings"),
            Row(snapshot: with {
                $0.queue = .init(length: 1, isAttemptRunning: false, isLockedByNewerVersion: false,
                                 pauseReasons: [.battery], isCheckingJobs: true)
                $0.isFolderInUseElsewhere = true
            }, line: "On hold: battery, checking the waiting recordings, another copy of the app has the folder"),
            Row(snapshot: with { _ in }, line: "Last job: none"),
            Row(snapshot: with { $0.lastOutcome = StemLastOutcome(.done, date: date) }, line: "Last job: done at 2026-12-11T14:40:00Z"),
            Row(snapshot: with { $0.lastOutcome = StemLastOutcome(.cancelled, reason: "moved", date: date) }, line: "Last job: cancelled (moved) at 2026-12-11T14:40:00Z"),
            Row(snapshot: with { $0.lastOutcome = StemLastOutcome(.skipped, reason: "silent", date: date) }, line: "Last job: skipped (silent) at 2026-12-11T14:40:00Z")
        ]
    }()

    @Test("Each state has its own phrase", arguments: rows)
    func eachStateHasAPhrase(_ row: Row) {
        #expect(StemsDiagnostics.lines(for: row.snapshot).contains(row.line))
    }

    // MARK: - Sanitizer

    @Test("A home path, a take's name, a job file name and a temp folder name never survive any input")
    func sanitizerStripsNamesAndPaths() throws {
        let basename = "recording_2026-12-18_10-15-04.wav"
        let seeds = [
            "\(Self.home)/Music/Home Rec/\(basename)",
            basename,
            "recording_2026-12-18_10-15-04 (1).m4a",
            "recording_2026-12-18_10-15-04 - vocals.wav",
            "queue.json",
            ".homerec-stems-\(UUID().uuidString.lowercased())",
            "take.flac"
        ]
        let forbidden = [Self.home, "recording_2026", "queue.json", ".homerec-stems-", "take.flac"]

        for seed in seeds {
            #expect(StemsDiagnostics.safeModelToken(seed) == StemsDiagnostics.withheld, "\(seed)")
            #expect(StemsDiagnostics.safeReason(seed) == StemsDiagnostics.withheld, "\(seed)")

            var snapshots: [StemsDiagnosticsSnapshot] = []
            for reference in [seed, "\(seed)@1.0", "htdemucs@\(seed)"] {
                snapshots.append(StemsDiagnosticsSnapshot(modelReference: reference))
            }
            snapshots.append(StemsDiagnosticsSnapshot(installState: .installed(version: seed)))
            snapshots.append(StemsDiagnosticsSnapshot(lastOutcome: StemLastOutcome(.failed, reason: seed, date: Self.outcomeDate)))
            // A hand-edited queue.json, read back through the persisted type.
            let tampered = #"{"outcome":"failed","reason":"\#(seed)","date":0}"#
            let decoded = try JSONDecoder().decode(StemLastOutcome.self, from: Data(tampered.utf8))
            snapshots.append(StemsDiagnosticsSnapshot(lastOutcome: decoded))

            for snapshot in snapshots {
                let texts = [
                    StemsDiagnostics.lines(for: snapshot).joined(separator: "\n"),
                    Diagnostics.report(logLines: [], homeDirectory: Self.home, stems: snapshot),
                    try emailBody(logLines: [], stems: snapshot).body
                ]
                for text in texts {
                    for needle in forbidden {
                        #expect(!text.contains(needle), "\(needle) survived from \(seed)")
                    }
                }
            }
        }

        // The check withholds what it must, not everything.
        let valid = StemsDiagnostics.lines(for: StemsDiagnosticsSnapshot(
            modelReference: "htdemucs_ft-v4@4.0.1",
            lastOutcome: StemLastOutcome(.cancelled, reason: "user", date: Self.outcomeDate)
        ))
        #expect(valid.contains("Model: htdemucs_ft-v4@4.0.1, state unknown"))
        #expect(valid.contains("Last job: cancelled (user) at 2026-12-11T14:40:00Z"))
    }

    // MARK: - E-mail budget

    @Test("With the longest section and an updater failure, the e-mail still fits and keeps the newest log line")
    func emailStillFitsWithSection() throws {
        Diagnostics.clearUpdaterStartupFailure()
        defer { Diagnostics.clearUpdaterStartupFailure() }
        Diagnostics.recordUpdaterStartupFailure(NSError(
            domain: String(repeating: "D", count: 500),
            code: 101,
            userInfo: [NSLocalizedDescriptionKey: String(repeating: "🙂", count: 500)]
        ))
        let longest = StemsDiagnosticsSnapshot(
            isShipping: false,
            capability: .unsupported(.belowMinimumMemory),
            modelReference: String(repeating: "a", count: 64) + "@" + String(repeating: "9", count: 64),
            installState: .failed(.noSpace(requiredBytes: .max)),
            lastInstallFailure: .noSpace(requiredBytes: .max),
            queue: .init(length: .max, isAttemptRunning: true, isLockedByNewerVersion: true,
                         pauseReasons: Set(StemsPauseReason.allCases), isCheckingJobs: true),
            isFolderInUseElsewhere: true,
            lastOutcome: StemLastOutcome(.cancelled, reason: "ineligible", date: Self.outcomeDate)
        )
        let logs = (1...400).map { "[recorder] entry \($0) with some detail to take up room" }

        let (link, body) = try emailBody(logLines: logs, stems: longest)

        #expect(link.absoluteString.utf8.count <= Diagnostics.maxEmailURLLength)
        for line in StemsDiagnostics.lines(for: longest) {
            #expect(body.contains(line), "the section was cut: \(line)")
        }
        #expect(body.contains("entry 400 "), "the newest log line was dropped")
        #expect(body.contains("Export Diagnostics"))
    }

    // MARK: - Queue facts

    @Test("The queue's length counts waiting jobs only, and the running one is flagged")
    func queueFacts() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: queue)
        try await h.finalizeNewTake(into: queue)
        let first = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))

        #expect(StemsDiagnosticsSnapshot.Queue(queue) == .init(length: 2, isAttemptRunning: true, isLockedByNewerVersion: false))

        queue.setPauseReasons([.battery, .thermal])
        #expect(StemsDiagnosticsSnapshot.Queue(queue).pauseReasons == [.battery, .thermal])
        queue.setPauseReasons([])

        queue.finishAttempt(first, with: .done(folder: h.saveDirectory))
        let second = try #require(queue.beginAttempt(jobID: queue.jobs[0].id))
        queue.finishAttempt(second, with: .failed(.writeFailed))
        #expect(queue.jobs.count == 1, "the newest take's failure is kept for its row")
        #expect(StemsDiagnosticsSnapshot.Queue(queue) == .init(length: 0, isAttemptRunning: false, isLockedByNewerVersion: false))
    }
}

/// `lastOutcome` in `queue.json`: written, read back, and optional, so a file
/// from before it existed still loads.
@MainActor
struct StemsLastOutcomePersistenceTests {

    private func makeStore() -> (StemJobStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stems-outcome-\(UUID().uuidString)", isDirectory: true)
        return (StemJobStore(directory: directory), directory)
    }

    private func load(_ store: StemJobStore) async -> StemJobStore.LoadResult {
        await StemsBackgroundIO.run { store.load() }
    }

    private static let job = StemJob(
        id: UUID(),
        takePath: "/tmp/recording_x.wav",
        identity: nil,
        formatRawValue: "wav",
        enqueuedAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
        attempts: 1,
        phase: .queued,
        gain: nil
    )

    @Test("queue.json round-trips lastOutcome")
    func roundTrip() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = StemQueueFile(
            jobs: [Self.job],
            pendingCleanup: [],
            lastOutcome: StemLastOutcome(.failed, reason: "engine", date: Date(timeIntervalSinceReferenceDate: 812_345_678.25))
        )
        #expect(await store.save(file))
        #expect(await load(store) == .loaded(file))
    }

    @Test("A queue.json from before lastOutcome existed still loads, jobs intact")
    func oldFileWithoutOutcomeLoads() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Written by the current encoder, then stripped of the key.
        let current = StemQueueFile(jobs: [Self.job], pendingCleanup: ["/tmp/.homerec-stems-x"],
                                    lastOutcome: StemLastOutcome(.done, date: Date(timeIntervalSinceReferenceDate: 1)))
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        #expect(object.removeValue(forKey: "lastOutcome") != nil)
        try JSONSerialization.data(withJSONObject: object).write(to: store.fileURL)

        var expected = current
        expected.lastOutcome = nil
        #expect(await load(store) == .loaded(expected))

        // And the smallest file an older build wrote.
        try Data(#"{"schema":1,"jobs":[],"pendingCleanup":[]}"#.utf8).write(to: store.fileURL)
        #expect(await load(store) == .loaded(StemQueueFile()))
    }

    @Test("A failure from an earlier launch reaches the next launch's report")
    func outcomeSurvivesRelaunch() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        h.now = Date(timeIntervalSince1970: 1_797_000_000)
        let earlier = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: earlier)
        let attempt = try #require(earlier.beginAttempt(jobID: earlier.jobs[0].id))
        earlier.finishAttempt(attempt, with: .failed(.insufficientSpace(requiredBytes: 1)))
        await earlier.waitUntilSettled()

        let next = await h.makeLoadedQueue()
        #expect(next.lastOutcome == earlier.lastOutcome)

        let snapshot = StemsDiagnosticsSnapshot.current(
            isTurnedOn: true, capability: .supported(.standard), modelReference: nil, installState: nil,
            lastInstallFailure: nil, queue: next, isFolderInUseElsewhere: false
        )
        let lines = StemsDiagnostics.lines(for: snapshot)
        #expect(lines.contains("Last job: failed (space) at 2026-12-11T14:40:00Z"))
        #expect(lines.contains("Queue: 0 jobs"))
    }
}

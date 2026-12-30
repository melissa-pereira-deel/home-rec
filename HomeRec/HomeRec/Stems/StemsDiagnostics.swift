//
//  StemsDiagnostics.swift
//  HomeRec
//
//  The Stems section of a support report, built from the feature's state
//  rather than from its log.
//
//  The log can't carry it: `Diagnostics.recentLogLines` reads only this
//  process's last hour, and the e-mail keeps 40 lines of it, so a split that
//  failed in an earlier launch would never reach support. The queue keeps its
//  last outcome in `queue.json` for exactly this reason, and the rest
//  (on or off, capability, model, install state, queue length, what holds the
//  queue) is in memory whenever the feature is built.
//
//  Privacy: the report is e-mailed, so the section must never name a take.
//  It takes no free text at all, no error description, path or file name.
//  Every value is a fixed phrase chosen by an enum case, a number, a date, or
//  a token that passes a strict check (a model id or version, a reason from
//  the log vocabulary); anything else is written as `withheld`.
//
//  Dark: the section exists only when a provider has been registered *and*
//  the feature is on in this process. The provider is checked first, so a
//  build with nothing registered (every build today) reads no defaults and
//  no file to decide, and its report is unchanged.
//

import Foundation

/// Everything the Stems section shows, as plain values.
///
/// A value rather than live objects, so `Diagnostics` never reaches into the
/// queue or the installer, and tests build any state by hand. `nil` fields
/// mean "not known in this process" (not built yet, or not probed) and are
/// rendered as `unknown`, which is itself useful to support.
nonisolated struct StemsDiagnosticsSnapshot: Equatable, Sendable {
    /// The queue's length and whether it can run, as counts and flags only.
    struct Queue: Equatable, Sendable {
        /// Jobs waiting, including the one running. Failed and finished
        /// entries are kept only for a row's button, so they don't count.
        var length: Int
        var isAttemptRunning: Bool
        /// `queue.json` came from a newer version, so Stems is off here.
        var isLockedByNewerVersion: Bool
        /// Why nothing runs, or why the next job won't: all of it, where the
        /// line under a recording shows one reason at most.
        var pauseReasons: Set<StemsPauseReason> = []
        /// The jobs that `queue.json` had at launch, and the user's folders, are
        /// still being looked at. That can take for ever: a share that hangs, or
        /// a request for access to a folder that nobody answers.
        var isCheckingJobs = false
    }

    /// `StemsFeature.isShipping`. False in a report that has the section
    /// means the Debug developer switch is on.
    var isShipping: Bool = StemsFeature.isShipping
    /// The user's choice, or a developer session's. Not whether anything can
    /// come of it: the other lines say that.
    var isTurnedOn: Bool?
    var capability: StemsCapability?
    /// `<id>@<version>`, as `ModelEntry.reference` and
    /// `InstalledModel.reference` spell it: the installed model, or the one
    /// offered when none is.
    var modelReference: String?
    var installState: ModelInstallState?
    /// The most recent install failure, kept after the state has moved on
    /// (a failed download the user dismissed is still worth knowing about).
    var lastInstallFailure: ModelInstallFailure?
    var queue: Queue?
    /// Another running copy of the app has the stems folder, so no job runs
    /// here until that one quits.
    var isFolderInUseElsewhere = false
    var lastOutcome: StemLastOutcome?
}

extension StemsDiagnosticsSnapshot.Queue {
    /// Reads the queue's own counts. Main actor, because the queue is; no
    /// file-system call.
    @MainActor
    init(_ queue: StemJobQueue) {
        length = queue.jobs.count(where: { $0.phase == .queued })
        isAttemptRunning = queue.currentAttempt != nil
        isLockedByNewerVersion = queue.isLockedByNewerVersion
        pauseReasons = queue.pauseReasons
        isCheckingJobs = queue.isCheckingJobs
    }
}

extension StemsDiagnosticsSnapshot {
    /// A snapshot of the live objects, for the provider the composition
    /// registers. The queue's last outcome is the one it restored from
    /// `queue.json` at launch, or a newer one from this launch.
    @MainActor
    static func current(
        isTurnedOn: Bool,
        capability: StemsCapability?,
        modelReference: String?,
        installState: ModelInstallState?,
        lastInstallFailure: ModelInstallFailure?,
        queue: StemJobQueue?,
        isFolderInUseElsewhere: Bool
    ) -> StemsDiagnosticsSnapshot {
        StemsDiagnosticsSnapshot(
            isTurnedOn: isTurnedOn,
            capability: capability,
            modelReference: modelReference,
            installState: installState,
            lastInstallFailure: lastInstallFailure,
            queue: queue.map(Queue.init),
            isFolderInUseElsewhere: isFolderInUseElsewhere,
            lastOutcome: queue?.lastOutcome
        )
    }
}

nonisolated enum StemsDiagnostics {

    /// Written in place of a value that fails its check.
    static let withheld = "withheld"

    /// The section's lines, header first, without the blank line before it.
    /// Callers still pass each line through the report's own sanitizer and
    /// length bound; nothing here relies on that.
    static func lines(for snapshot: StemsDiagnosticsSnapshot) -> [String] {
        [
            "Stems:",
            "Shipping: " + (snapshot.isShipping ? "yes" : "no (developer switch on)"),
            "Turned on: " + (snapshot.isTurnedOn.map { $0 ? "yes" : "no" } ?? "unknown"),
            "Capability: " + (snapshot.capability.map(describe) ?? "unknown"),
            "Model: " + modelText(snapshot),
            "Last install failure: " + (snapshot.lastInstallFailure.map(describe) ?? "none"),
            "Queue: " + (snapshot.queue.map(describe) ?? "unknown"),
            "On hold: " + holdText(snapshot),
            "Last job: " + (snapshot.lastOutcome.map(describe) ?? "none")
        ]
    }

    // MARK: - Checks

    /// Every reason a job can end with: the `stems.cancel` and `stems.skip`
    /// vocabularies plus the failure tokens. A closed set, so a reason that
    /// happens to pass the log alphabet (`queue.json`, say) is still withheld.
    static let reasonVocabulary: Set<String> = {
        let failures: [StemsFailure] = [.engine, .writeFailed, .insufficientSpace(requiredBytes: 0)]
        return Set(StemsLogEvent.cancel.documentedReasons ?? [])
            .union(StemsLogEvent.skip.documentedReasons ?? [])
            .union(failures.map(\.logToken))
            // Instead of "engine", for a job that memory pressure ended.
            .union([StemsLogEvent.PauseToken.memory.rawValue])
    }()

    /// Extensions of files the app writes or reads. A model id or version
    /// never ends in one, and a take's name always does, so a value that
    /// does is treated as a file name.
    private static let fileExtensions: Set<String> = Set(AudioFormat.allCases.map(\.fileExtension))
        .union(["json", "aar", "mlpackage", "mlmodelc", "partial"])

    /// A model id or version as the store names its folders, and not a file
    /// name. The store's rule already refuses `/`, spaces, capitals and a
    /// leading dot (so no path and no temp folder); the extension check
    /// refuses what that rule alone would let through, such as
    /// `recording_2026-12-18_10-15-04.wav` or `queue.json`.
    static func isSafeModelToken(_ token: String) -> Bool {
        guard ModelStore.isSafePathComponent(token) else { return false }
        let ext = (token as NSString).pathExtension.lowercased()
        return !fileExtensions.contains(ext)
    }

    static func safeModelToken(_ token: String) -> String {
        isSafeModelToken(token) ? token : withheld
    }

    static func safeReason(_ reason: String) -> String {
        reasonVocabulary.contains(reason) ? reason : withheld
    }

    // MARK: - Phrases

    private static func describe(_ capability: StemsCapability) -> String {
        switch capability {
        case .supported(.standard): "supported (standard)"
        case .supported(.constrained): "supported (constrained)"
        case .unsupported(.rosetta): "unsupported (rosetta)"
        case .unsupported(.intel): "unsupported (intel)"
        case .unsupported(.belowMinimumMemory): "unsupported (below minimum memory)"
        case .unsupported(.noGPU): "unsupported (no gpu)"
        }
    }

    private static func modelText(_ snapshot: StemsDiagnosticsSnapshot) -> String {
        let reference = snapshot.modelReference.map(safeModelReference) ?? "none"
        let state = snapshot.installState.map(describe) ?? "state unknown"
        return "\(reference), \(state)"
    }

    /// Splits at the last `@`, so each half is checked on its own.
    private static func safeModelReference(_ reference: String) -> String {
        guard let at = reference.lastIndex(of: "@") else { return withheld }
        let id = String(reference[..<at])
        let version = String(reference[reference.index(after: at)...])
        guard isSafeModelToken(id), isSafeModelToken(version) else { return withheld }
        return "\(id)@\(version)"
    }

    private static func describe(_ state: ModelInstallState) -> String {
        switch state {
        case .unavailable:
            return "unavailable"
        case .notInstalled:
            return "not installed"
        case .waitingForRecording:
            return "download waiting for a recording to end"
        case .downloading(let received, let total):
            guard total > 0, received >= 0 else { return "downloading" }
            let percent = Int((Double(min(received, total)) / Double(total) * 100).rounded(.down))
            return "downloading \(percent)%"
        case .preparing:
            return "preparing"
        case .installed(let version):
            return "installed \(safeModelToken(version))"
        case .failed(let failure):
            return "failed (\(describe(failure)))"
        }
    }

    private static func describe(_ failure: ModelInstallFailure) -> String {
        switch failure {
        case .offline: "offline"
        case .noSpace(let requiredBytes): "no space, needs \(max(0, requiredBytes)) bytes"
        case .integrity: "integrity check failed"
        case .downloadNotAvailable: "download not available"
        case .notWorking: "not working"
        case .other: "other"
        }
    }

    private static func describe(_ queue: StemsDiagnosticsSnapshot.Queue) -> String {
        var parts = [queue.length == 1 ? "1 job" : "\(max(0, queue.length)) jobs"]
        if queue.isAttemptRunning { parts.append("1 running") }
        if queue.isLockedByNewerVersion { parts.append("locked by a newer version") }
        return parts.joined(separator: ", ")
    }

    /// What keeps the whole queue waiting. Not here: Stems off, a newer
    /// version's queue and a model that isn't ready, which have lines of their
    /// own; the delays of a minute at most between jobs; and a volume that
    /// doesn't answer when the next job is looked at, which only the queue's
    /// next look can tell from one that does.
    private static func holdText(_ snapshot: StemsDiagnosticsSnapshot) -> String {
        var holds: [String] = []
        if let queue = snapshot.queue {
            holds = StemsPauseReason.allCases.filter(queue.pauseReasons.contains).map(describe)
            if queue.isCheckingJobs { holds.append("checking the waiting recordings") }
        }
        if snapshot.isFolderInUseElsewhere { holds.append("another copy of the app has the folder") }
        if holds.isEmpty { return snapshot.queue == nil ? "unknown" : "no" }
        return holds.joined(separator: ", ")
    }

    private static func describe(_ reason: StemsPauseReason) -> String {
        switch reason {
        case .recording: "a recording"
        case .sleep: "sleep"
        case .thermal: "heat"
        case .memoryPressure: "memory pressure"
        case .lowPowerMode: "low power mode"
        case .battery: "battery"
        }
    }

    private static func describe(_ outcome: StemLastOutcome) -> String {
        var text = outcome.outcome.rawValue
        if let reason = outcome.reason { text += " (\(safeReason(reason)))" }
        let date = ISO8601DateFormatter().string(from: outcome.date)
        return "\(text) at \(date)"
    }
}

// MARK: - Provider

extension StemsDiagnostics {
    /// Builds the snapshot when a report is made. Registered by the stems
    /// composition once the feature's objects exist; nil until then, which
    /// keeps the section out of every report.
    @MainActor static var snapshotProvider: (@MainActor () -> StemsDiagnosticsSnapshot)?

    /// The snapshot for a report made now, or nil when the section must be
    /// absent.
    @MainActor
    static func current() -> StemsDiagnosticsSnapshot? {
        snapshot(provider: snapshotProvider, isEnabled: { StemsFeature.isEnabledForThisProcess })
    }

    /// The gate as a function of its inputs. The provider is checked before
    /// `isEnabled`, so with nothing registered no defaults are read at all.
    @MainActor
    static func snapshot(
        provider: (@MainActor () -> StemsDiagnosticsSnapshot)?,
        isEnabled: () -> Bool
    ) -> StemsDiagnosticsSnapshot? {
        guard let provider, isEnabled() else { return nil }
        return provider()
    }
}

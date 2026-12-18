//
//  UpdaterController.swift
//  HomeRec
//
//  Sparkle integration (BL-034).
//
//  Home Rec's problem is not "how do I add an auto-updater" — Sparkle's stock
//  setup is three lines. It is that installing an update **quits and relaunches
//  the app**, and this app spends its time holding an open audio file that is
//  only valid once `finalize()` has run. An update that lands mid-take destroys
//  that take.
//
//  So the integration is two gates over the stock behaviour:
//
//  1. `mayPerformUpdateCheck` refuses to *start* anything while a take is open.
//  2. `shouldPostponeRelaunchForUpdate` catches the case gate 1 cannot: a check
//     that began before recording started and finished during it. Sparkle hands
//     us a handler and waits until we invoke it.
//
//  Gate 2 is why this type holds state at all. Without it the window is real
//  and silent: start a check, hit record, and Sparkle relaunches underneath you.
//

import AppKit
import Sparkle
import os

/// Owns the Sparkle updater and the policy around it.
///
/// The *rule* lives on `RecordingState.allowsUpdateInstall`, not here, so it is
/// reachable by a test without constructing an `SPUUpdater` — which would reach
/// the network on init.
@MainActor
final class UpdaterController {

    /// Retained because `SPUStandardUpdaterController` holds its delegate weakly.
    private let gate: UpdaterGate
    /// `nil` in a test host or blocked install, before any Sparkle side effects.
    private let controller: (any UpdateChecking)?
    private let installLocation: InstallLocation

    /// Why the updater cannot be used, or `nil` when it started cleanly.
    private(set) var unavailable: UpdaterUnavailable?

    /// - Parameters:
    ///   - installLocation: The launch snapshot, consulted before constructing Sparkle.
    ///   - isSafeToInstall: Answers "is it safe to terminate this process right
    ///     now?" — read at the moment Sparkle asks, never cached, because
    ///     recording starts and stops long after this object is built.
    ///   - environment: Injected so the test-host rule stays assertable.
    ///   - makeUpdater: Constructs the updater only after preflight permits it.
    init(
        installLocation: InstallLocation,
        isSafeToInstall: @escaping @MainActor () -> Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleID: String? = Bundle.main.bundleIdentifier,
        makeUpdater: @MainActor (any SPUUpdaterDelegate) -> any UpdateChecking = {
            SparkleUpdateChecker(delegate: $0)
        }
    ) {
        self.installLocation = installLocation
        let gate = UpdaterGate(isSafeToInstall: isSafeToInstall)
        self.gate = gate

        guard !installLocation.blocksUpdates else {
            self.controller = nil
            self.unavailable = .blockedInstallLocation
            return
        }
        guard Self.shouldRunUpdater(in: environment) else {
            self.controller = nil
            self.unavailable = .notRunInTestHost
            return
        }

        // A production update would replace the signed Preview with another identity.
        guard bundleID != "com.mdebritto.HomeRec.preview" else {
            self.controller = nil
            self.unavailable = .preview
            return
        }

        let controller = makeUpdater(gate)
        self.controller = controller

        do {
            try controller.start()
        } catch {
            // Deliberately quiet: a start failure means a misconfigured build,
            // which the user can do nothing about. Surfacing it well is BL-148.
            Diagnostics.recordUpdaterStartupFailure(error)
            self.unavailable = .startFailed
            Log.recorder.error(
                "Sparkle updater failed to start: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Whether this process should run an updater at all.
    ///
    /// A unit-test host must not: it has no user to update, and Sparkle's
    /// machinery — network, XPC helpers, modal alerts — is pure side effect in a
    /// test run. The test-host rule itself lives in `LaunchContext`, so the
    /// updater and the rest of the launch can never disagree about it.
    ///
    /// Pure and `nonisolated` so it is assertable without building an
    /// `SPUUpdater`, which reaches the network.
    nonisolated static func shouldRunUpdater(in environment: [String: String]) -> Bool {
        LaunchContext.from(environment: environment) == .app
    }

    /// False when the updater never started, so the menu row can be disabled
    /// rather than silently doing nothing when clicked.
    var isUsable: Bool { unavailable == nil }

    /// False while a check is in flight, while a take is open, and whenever the
    /// updater is unusable.
    ///
    /// ⚠️ That last clause is not redundant. After a failed start Sparkle's own
    /// `canCheckForUpdates` still reports `true` — it tracks whether a session is
    /// in progress, not whether the updater ever started — while
    /// `checkForUpdates()` degrades to a silent no-op. Without this the row would
    /// look enabled and do nothing at all, which is worse than an honest error.
    var canCheckForUpdates: Bool {
        guard !installLocation.blocksUpdates, isUsable, let controller else { return false }
        return gate.isSafeToInstall() && controller.canCheckForUpdates
    }

    /// Gated on everything `canCheckForUpdates` is *except* Sparkle's own flag.
    ///
    /// Sparkle's `canCheckForUpdates` is session state — false while a check is
    /// already running or an update is on screen. The row does not read it (it
    /// is built from launch-time facts plus the recording gate), so refusing on
    /// it turns a live-looking row into a click that does nothing: the outcome
    /// `canCheckForUpdates`' own comment calls worse than an honest error.
    /// Sparkle answers a repeat call by fronting the window it already has,
    /// which is what someone pressing an enabled row is asking for.
    ///
    /// The other three guards stay. A blocked location and a failed start are
    /// permanent, and an open take is the reason BL-034 exists.
    func checkForUpdates() {
        guard !installLocation.blocksUpdates, isUsable, let controller else { return }
        guard gate.isSafeToInstall() else { return }
        controller.checkForUpdates()
    }

    /// Releases an update that finished downloading during a take.
    ///
    /// Must be called when recording ends, or a postponed relaunch waits
    /// forever — Sparkle has no timeout on the handler it gave us.
    func recordingDidEnd() {
        gate.releasePostponedRelaunch()
    }
}

/// The Sparkle operations exercised after install-location preflight.
/// Tests inject a checker without constructing Sparkle or reaching the network.
@MainActor
protocol UpdateChecking: AnyObject {
    /// Whether another check can start.
    var canCheckForUpdates: Bool { get }
    /// Starts automatic update scheduling, throwing silently on misconfiguration.
    func start() throws
    /// Starts a user-initiated check.
    func checkForUpdates()
}

/// Keeps Sparkle construction and startup behind the preflight factory.
@MainActor
private final class SparkleUpdateChecker: UpdateChecking {
    private let controller: SPUStandardUpdaterController

    init(delegate: any SPUUpdaterDelegate) {
        controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: delegate,
            userDriverDelegate: nil
        )
    }

    var canCheckForUpdates: Bool { controller.updater.canCheckForUpdates }

    func start() throws {
        // Use SPUUpdater.start(), which throws silently. The similarly named
        // controller.startUpdater() displays a modal on failure; in TEST_HOST
        // that modal can prevent the test runner from starting (2026-08-02).
        try controller.updater.start()
    }

    func checkForUpdates() {
        controller.updater.checkForUpdates()
    }
}

/// The `SPUUpdaterDelegate`, split out only so `UpdaterController` can pass a
/// fully-formed delegate to Sparkle's initializer without a two-phase `init`.
@MainActor
private final class UpdaterGate: NSObject, SPUUpdaterDelegate {

    private let postponement: RelaunchPostponement

    var isSafeToInstall: @MainActor () -> Bool { postponement.isSafeToInstall }

    init(isSafeToInstall: @escaping @MainActor () -> Bool) {
        self.postponement = RelaunchPostponement(isSafeToInstall: isSafeToInstall)
    }

    func releasePostponedRelaunch() {
        postponement.release()
    }

    // MARK: - SPUUpdaterDelegate

    /// Imported into Swift as `throws` returning `Void`: throwing vetoes the
    /// check, and `NSLocalizedDescriptionKey` is what Sparkle shows if the user
    /// asked for it explicitly.
    ///
    /// The Swift name is `updater(_:mayPerform:)`, **not** the header's
    /// `mayPerformUpdateCheck:` — the import both drops the `error:` parameter
    /// and renames the selector. Writing the obvious spelling compiles as a new
    /// method that merely looks like a delegate callback and is never called;
    /// here it was a hard error only because the old name is explicitly
    /// deprecated.
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard !isSafeToInstall() else { return }
        throw UpdateDeferred.recordingInProgress
    }

    /// The backstop for a download that completed mid-take. Returning `true`
    /// parks the relaunch until `installHandler` runs; `releasePostponedRelaunch`
    /// is the only thing that runs it. The policy is `RelaunchPostponement`'s.
    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        postponement.postpone(installHandler)
    }
}

/// Gate 2's policy: park a relaunch offered while a take is open, and run it
/// once the take has ended.
///
/// Kept apart from `UpdaterGate` because the delegate callback that feeds it
/// takes an `SPUUpdater` and an `SUAppcastItem`, and building an `SPUUpdater`
/// reaches the network. This type names no Sparkle symbol, so the half of the
/// gate that loses a take if it is wrong can be tested (BL-154).
@MainActor
final class RelaunchPostponement {

    let isSafeToInstall: @MainActor () -> Bool

    /// Sparkle's continuation, held while a take finishes. Non-nil means an
    /// update is downloaded and waiting to relaunch us.
    private var parked: (() -> Void)?

    init(isSafeToInstall: @escaping @MainActor () -> Bool) {
        self.isSafeToInstall = isSafeToInstall
    }

    /// Returns `true` when the relaunch is parked and Sparkle must wait for it.
    /// `false` means nothing is open: Sparkle relaunches on its own, and the
    /// handler is not ours to run.
    func postpone(_ relaunch: @escaping () -> Void) -> Bool {
        guard !isSafeToInstall() else { return false }
        Log.recorder.info("Update ready but a recording is open; postponing relaunch")
        parked = relaunch
        return true
    }

    /// Runs a parked relaunch, at most once. Cleared before it runs, so a
    /// release triggered from inside the relaunch finds nothing to run.
    func release() {
        guard isSafeToInstall(), let relaunch = parked else { return }
        parked = nil
        Log.recorder.info("Recording ended; releasing the postponed update relaunch")
        relaunch()
    }
}

/// Why the updater is unusable for this whole process run.
///
/// Distinct from `UpdateDeferred`, which is temporary and clears when recording
/// stops. These last until the app is relaunched.
enum UpdaterUnavailable: Equatable, Sendable {
    /// The bundle must be moved before Sparkle may be constructed or started.
    case blockedInstallLocation
    /// Running as a unit-test host. Not an error — the correct outcome.
    case notRunInTestHost
    case preview
    /// `startUpdater()` threw. Always a misconfigured build (bad feed URL, bad
    /// or missing `SUPublicEDKey`); never something the user caused or can fix.
    case startFailed
}

/// Why an update check was refused.
///
/// A `LocalizedError` with a `recoverySuggestion`, per the project's error rule —
/// this string is what the user reads if they clicked "Check for Updates…" and
/// the answer was no.
enum UpdateDeferred: LocalizedError {
    case recordingInProgress

    var errorDescription: String? {
        switch self {
        case .recordingInProgress:
            return "Home Rec is recording."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .recordingInProgress:
            return "Installing an update restarts Home Rec, which would end the recording. Stop recording, then check again."
        }
    }
}

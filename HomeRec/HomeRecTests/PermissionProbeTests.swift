//
//  PermissionProbeTests.swift
//  HomeRecTests
//
//  BL-085: which permission API each call site uses, and why it matters.
//
//  The distinction under test is invisible in the UI — both APIs return the same
//  status — so nothing but these tests will notice if a future change points a
//  launch path at the authoritative probe again. That probe can raise a system
//  prompt, so the regression it guards is "a permission dialog appears at launch
//  before the user has asked for anything".
//

import Testing
import Foundation
import AppKit
@testable import HomeRec

@MainActor
struct PermissionProbeTests {

    /// Each test gets its own notification center. `.default` is process-global
    /// and the suites run unserialized, so a synthetic `didBecomeActive` posted by
    /// one suite reaches every other suite's live view model — which silently
    /// consumes activations these tests are counting.
    private let center = NotificationCenter()

    private func makeViewModel(_ permissions: MockPermissionProviding) -> RecorderViewModel {
        RecorderViewModel(
            controller: MockRecordingControlling(),
            permissions: permissions,
            clock: ManualClock(),
            notificationCenter: center
        )
    }

    // MARK: - Launch

    /// The core of the item. A launch probe through `checkPermission` is what put
    /// an unrequested dialog on screen; preflight is silent.
    @Test("Launch reads permission silently and never uses the prompting probe")
    func launchUsesPreflightOnly() async {
        let permissions = MockPermissionProviding(.denied)
        let viewModel = makeViewModel(permissions)

        // Waiting on the preflight is what makes the `checkCount == 0` below
        // mean anything: it proves the launch path ran before we assert which
        // API it used.
        await waitUntil("the launch probe to complete") { permissions.preflightCount == 1 }

        #expect(permissions.preflightCount == 1)
        #expect(permissions.checkCount == 0, "Launch must not call the probe that can prompt")
        #expect(viewModel.permissionStatus == .denied)
    }

    @Test("A granted launch is reflected without the prompting probe")
    func grantedLaunchUsesPreflight() async {
        let permissions = MockPermissionProviding(.granted)
        let viewModel = makeViewModel(permissions)
        await waitUntil("launch to reflect the granted status") {
            viewModel.permissionStatus == .granted
        }

        #expect(viewModel.permissionStatus == .granted)
        #expect(permissions.checkCount == 0)
    }

    // MARK: - Activation re-probe

    /// Fires `didBecomeActiveNotification` and lets the observer's task settle.
    ///
    /// Unconditional by necessity: every caller asserts that the activation did
    /// *not* probe, and there is no positive edge to wait on. Each such test
    /// pairs this with a non-vacuity check that the launch path ran.
    private func activate() async {
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await settle()
    }

    /// `didBecomeActive` fires on launch too, and before this guard a fresh
    /// ungranted install got the system prompt at launch with zero clicks — found
    /// live during the v1.0.1 manual pass. The gate is *intent*: no probe until the
    /// user has gone looking for the permission, however many times the app is
    /// activated first.
    @Test("Activations never probe until the user has sought the permission")
    func activationDoesNotProbeBeforeIntent() async {
        let permissions = MockPermissionProviding(.denied)
        let viewModel = makeViewModel(permissions)
        await waitUntil("the launch probe to complete") { permissions.preflightCount == 1 }

        // Launch, then a switch away and back, then another. None is a request.
        await activate()
        await activate()
        await activate()

        #expect(permissions.checkCount == 0,
                "No probe may run before the user asks — this is the zero-click prompt")
        // Non-vacuity: the launch path did run and did read state — silently.
        #expect(permissions.preflightCount == 1)
        #expect(viewModel.permissionStatus == .denied)
    }

    @Test("Activation does not re-probe when permission is already granted")
    func activationSkipsProbeWhenGranted() async {
        let permissions = MockPermissionProviding(.granted)
        let viewModel = makeViewModel(permissions)
        await waitUntil("launch to reflect the granted status") {
            viewModel.permissionStatus == .granted
        }
        let baseline = permissions.checkCount

        // Intent is set, so the *only* thing still holding the observer back is
        // the already-granted guard: drop that guard and these activations probe.
        await viewModel.requestPermission()

        await activate()
        await activate()

        #expect(viewModel.permissionStatus == .granted)
        #expect(permissions.checkCount == baseline, "Already granted — nothing to ask")
    }

    @Test("Allow access requests once and leaves the native prompt in charge")
    func allowAccessOnce() async {
        let permissions = MockPermissionProviding(.denied)
        let model = makeViewModel(permissions)
        #expect(model.permissionActionTitle == "Allow access")
        await model.requestPermission()
        #expect(model.permissionActionTitle == "Open System Settings")
        #expect(!model.showError)
        await activate()
        await activate()
        #expect(permissions.checkCount == 1)
        #expect(permissions.openSettingsCount == 0)
    }

    @Test("A trip to Settings checks the live grant once on return, even with a stale preflight")
    func activationReprobesAfterSettings() async {
        let permissions = MockPermissionProviding(.denied)
        permissions.preflightStatus = .denied
        let model = makeViewModel(permissions)
        await model.requestPermission()
        model.openSystemSettings()
        #expect(permissions.openSettingsCount == 1)
        permissions.status = .granted
        await settle()
        #expect(permissions.checkCount == 1)
        await activate()
        await waitUntil("return from Settings") { model.canRecord }
        await activate()
        #expect(permissions.checkCount == 2)
        #expect(permissions.preflightCount == 1)
        #expect(!model.showError)
    }

    @Test("A stalled registration never triggers Settings or competing automatic checks")
    func timeout() async {
        let permissions = MockPermissionProviding(.denied)
        permissions.holdsChecks = true
        let model = RecorderViewModel(controller: MockRecordingControlling(), permissions: permissions,
                                      notificationCenter: center, pollClock: ImmediatePollClock())
        await model.requestPermission()
        #expect(model.permissionCheckTimedOut)
        #expect(permissions.openSettingsCount == 0)
        model.openSystemSettings()
        #expect(permissions.openSettingsCount == 1)
        await activate()
        #expect(permissions.checkCount == 1)
        permissions.status = .granted
        permissions.resumePendingChecks()
        await waitUntil("late grant") { model.canRecord }
        #expect(!model.permissionCheckTimedOut)
    }

    @Test("A pending call can finish after returning without losing a newer grant")
    func deferredReturn() async {
        let permissions = MockPermissionProviding(.denied)
        permissions.answersWithStatusAtIssue = true
        permissions.holdsChecks = true
        let model = RecorderViewModel(controller: MockRecordingControlling(), permissions: permissions,
                                      notificationCenter: center, pollClock: ImmediatePollClock())
        await model.requestPermission()
        model.openSystemSettings()
        await activate()
        #expect(permissions.checkCount == 1)
        permissions.holdsChecks = false
        permissions.status = .granted
        permissions.resumePendingChecks()
        await waitUntil("grant after the pending denial") { model.canRecord }
        #expect(permissions.checkCount == 2)
    }

    @Test("A grant on the first request skips Settings and disables recovery")
    func grantDuringRegistration() async {
        let permissions = MockPermissionProviding(.granted)
        permissions.preflightStatus = .denied
        let model = makeViewModel(permissions)
        await model.requestPermission()
        #expect(model.canRecord)
        model.openSystemSettings()
        await model.requestPermission()
        await activate()
        #expect(permissions.openSettingsCount == 0)
        #expect(permissions.checkCount == 1)
    }

    @Test("Repeated activations share one return with at most two delayed retries")
    func boundedReturn() async {
        let permissions = MockPermissionProviding(.denied)
        let model = RecorderViewModel(controller: MockRecordingControlling(), permissions: permissions,
                                      notificationCenter: center, pollClock: ImmediatePollClock())
        await model.requestPermission()
        model.openSystemSettings()
        await activate()
        model.returnedFromSettings()
        await waitUntil("two retries") { permissions.checkCount == 4 }
        await activate()
        await activate()
        #expect(permissions.checkCount == 4)
        #expect(permissions.openSettingsCount == 1)
    }

    @Test("Leaving Home Rec cancels scheduled retries")
    func resignationDuringReturn() async {
        let permissions = MockPermissionProviding(.denied)
        let model = makeViewModel(permissions)
        await model.requestPermission()
        model.openSystemSettings()
        permissions.holdsChecks = true
        model.returnedFromSettings()
        await waitUntil("return probe") { permissions.checkCount == 2 }
        center.post(name: NSApplication.willResignActiveNotification, object: nil)
        permissions.holdsChecks = false
        permissions.resumePendingChecks()
        await waitUntil("probe finished") { !model.isCheckingPermission }
        await activate()
        #expect(permissions.checkCount == 2)
    }

    @Test("A transient verification error stops automatic checks")
    func failureOnReturn() async {
        let permissions = MockPermissionProviding(.denied)
        let model = RecorderViewModel(controller: MockRecordingControlling(), permissions: permissions,
                                      notificationCenter: center, pollClock: ImmediatePollClock())
        await model.requestPermission()
        model.openSystemSettings()
        permissions.status = .checkFailed
        await activate()
        await waitUntil("failed check") { model.permissionStatus == .checkFailed }
        await activate()
        #expect(permissions.checkCount == 2)
        #expect(model.permissionActionTitle == "Check again")
    }
}

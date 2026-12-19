import AppKit
import ScreenCaptureKit
import Testing
@testable import HomeRec

@MainActor
struct PermissionRecoveryTests {
    @Test("Settings instructions identify the running copy", arguments: [
        "Home Rec", "Home Rec Debug", "Home Rec Preview"
    ])
    func copyName(name: String) {
        let hint = PermissionKind.screenCapture.navigationHint(for: name)
        #expect(hint.contains("Turn on \(name) under"))
        #expect(hint.contains("Screen & System Audio Recording"))
        #expect(PermissionKind.screenCapture.navigationHint.contains(PermissionKind.appName))
    }

    @Test("Only ScreenCaptureKit's explicit denial is a permission error")
    func errorClassification() {
        let denial = SCStreamError.Code.userDeclined.rawValue
        #expect(PermissionManager.screenStatus(for: NSError(domain: SCStreamErrorDomain, code: denial)) == .denied)
        let unrelated = NSError(domain: "Other", code: denial)
        #expect(PermissionManager.screenStatus(for: unrelated) == .checkFailed)
        let wrapped = ScreenCaptureAudioError.startCaptureFailed(unrelated)
        #expect(PermissionManager.screenStatus(for: wrapped) == .checkFailed)
        #expect(PermissionManager.screenStatus(for: NSError(domain: SCStreamErrorDomain, code: -3811)) == .checkFailed)
    }

    @Test("A transient check failure leaves Settings closed and Check again can recover")
    func retryCheck() async {
        let permissions = MockPermissionProviding(.checkFailed)
        permissions.preflightStatus = .denied
        let model = RecorderViewModel(controller: MockRecordingControlling(), permissions: permissions,
                                      notificationCenter: NotificationCenter(), pollClock: NeverPollClock())
        await model.requestPermission()
        #expect(model.permissionStatus == .checkFailed)
        #expect(model.canReopenForPermission)
        #expect(permissions.openSettingsCount == 0)
        permissions.status = .granted
        model.allowAccess()
        await waitUntil("manual grant") { model.canRecord }
        #expect(!model.canReopenForPermission)
        #expect(permissions.checkCount == 2)
        #expect(permissions.openSettingsCount == 0)
    }

    @Test("Only a deliberate second action opens Settings, including after a failed check")
    func manualSettings() async {
        let permissions = MockPermissionProviding(.checkFailed)
        let model = RecorderViewModel(controller: MockRecordingControlling(), permissions: permissions,
                                      notificationCenter: NotificationCenter())
        model.openSystemSettings()
        #expect(permissions.openSettingsCount == 0)
        await model.requestPermission()
        #expect(permissions.openSettingsCount == 0)
        model.openSystemSettings()
        #expect(permissions.openSettingsCount == 1)
        #expect(permissions.checkCount == 1)
    }

    @Test("Rapid clicks and activation during registration cannot open Settings or issue a second request")
    func repeatedClick() async {
        let permissions = MockPermissionProviding(.denied)
        permissions.holdsChecks = true
        let center = NotificationCenter()
        let model = RecorderViewModel(controller: MockRecordingControlling(), permissions: permissions,
                                      notificationCenter: center, pollClock: NeverPollClock())
        model.allowAccess()
        model.allowAccess()
        await waitUntil("registration") { permissions.checkCount > 0 }
        model.openSystemSettings()
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await settle()
        #expect(permissions.checkCount == 1)
        #expect(permissions.openSettingsCount == 0)
        permissions.holdsChecks = false
        permissions.resumePendingChecks()
        await waitUntil("registration finished") { !model.isCheckingPermission }
        #expect(permissions.openSettingsCount == 0)
        #expect(!model.permissionCheckTimedOut)
    }

    @Test("A manual retry escapes a stalled probe and ignores its late denial")
    func retryAfterTimeout() async {
        let permissions = MockPermissionProviding(.denied)
        permissions.answersWithStatusAtIssue = true
        permissions.holdsChecks = true
        let model = RecorderViewModel(controller: MockRecordingControlling(), permissions: permissions,
                                      notificationCenter: NotificationCenter(), pollClock: ImmediatePollClock())
        await model.requestPermission()
        #expect(model.permissionCheckTimedOut)
        #expect(permissions.checkCount == 1)
        permissions.holdsChecks = false
        permissions.status = .granted
        model.allowAccess()
        await waitUntil("fresh probe") { model.canRecord }
        permissions.resumePendingChecks()
        await settle()
        #expect(model.canRecord)
        #expect(!model.permissionCheckTimedOut)
        #expect(permissions.openSettingsCount == 0)
    }

    @Test("A revoked grant during setup or stream start returns to permission recovery", arguments: [false, true])
    func revokedAfterLaunch(wrapped: Bool) async {
        let controller = MockRecordingControlling()
        let denial = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        controller.startError = wrapped ? ScreenCaptureAudioError.startCaptureFailed(denial) : denial
        let model = RecorderViewModel(controller: controller, permissions: MockPermissionProviding(.granted),
                                      notificationCenter: NotificationCenter())
        await model.startRecording()
        #expect(model.state == .idle)
        #expect(model.permissionStatus == .denied)
        #expect(model.canReopenForPermission)
        #expect(!model.showError)
    }

    @Test("A recording cannot be interrupted by permission recovery")
    func protectTake() async {
        let permissions = MockPermissionProviding(.granted)
        let model = RecorderViewModel(controller: MockRecordingControlling(), permissions: permissions,
                                      clock: ManualClock(), notificationCenter: NotificationCenter())
        await model.startRecording()
        #expect(model.isRecording)
        model.permissionStatus = .denied
        #expect(!model.canReopenForPermission)
        model.allowAccess()
        #expect(!model.isCheckingPermission)
        await model.stopRecording()
    }
}

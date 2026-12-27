//
//  PermissionGrantWatcherTests.swift
//  HomeRecTests
//
//  A return from Settings authorizes one bounded set of live probes.
//

import Testing
import Foundation
@testable import HomeRec

@MainActor
struct PermissionGrantWatcherTests {

    // MARK: - Copy (BL-081's surviving fix)

    /// The navigation copy is the whole feature — if it stops naming the section
    /// that actually holds Home Rec, the app sends people somewhere useless.
    @Test("Navigation hint names the real section and disambiguates the confusable one")
    func navigationHintNamesBothSections() {
        let hint = PermissionKind.screenCapture.navigationHint
        #expect(hint.contains("Screen & System Audio Recording"))
        #expect(hint.contains("System Audio Recording Only"))
    }

    @Test("Section names come from PermissionKind, not from view code")
    func sectionNamesLiveInOnePlace() {
        #expect(PermissionKind.screenCapture.settingsSectionName == "Screen & System Audio Recording")
        #expect(PermissionKind.screenCapture.confusableSectionName == "System Audio Recording Only")
    }

    @Test("Deep-link anchor is the screen-capture pane")
    func anchorIsScreenCapture() {
        #expect(PermissionKind.screenCapture.settingsAnchor == "Privacy_ScreenCapture")
    }

    @Test("Only Settings activated after an explicit request arms the native prompt return")
    func nativePrompt() async {
        let watcher = PermissionGrantWatcher(clock: ImmediatePollClock())
        var count = 0
        watcher.applicationActivated("com.apple.systempreferences")
        watcher.returned { Issue.record("no user intent"); return false }
        watcher.expectSettings()
        watcher.applicationActivated("com.apple.finder")
        watcher.returned { Issue.record("unrelated activation"); return false }
        watcher.applicationActivated("com.apple.systempreferences")
        watcher.returned { count += 1; return false }
        await waitUntil("native Settings return") { count == 1 }
        watcher.applicationActivated("com.apple.systempreferences")
        watcher.returned { Issue.record("reused intent"); return false }
        await settle()
        #expect(count == 1)
    }

    @Test("No retry sequence without a Settings visit")
    func noActivationLoop() async {
        let watcher = PermissionGrantWatcher(clock: ImmediatePollClock())
        var count = 0
        watcher.expectSettings()
        watcher.returned { count += 1; return true }
        await settle()
        #expect(count == 0)
    }

    @Test("A grant on any check ends the visit", arguments: [1, 2, 3])
    func grantEndsRetries(after: Int) async {
        let watcher = PermissionGrantWatcher(clock: ImmediatePollClock())
        var count = 0
        watcher.settingsOpened()
        watcher.returned {
            count += 1
            return count < after
        }
        watcher.returned { Issue.record("duplicate return"); return false }
        await waitUntil("grant") { count >= after }
        await settle()
        #expect(count == after)
    }

    @Test("A visit is consumed even when all three checks fail")
    func budget() async {
        let clock = ImmediatePollClock()
        let watcher = PermissionGrantWatcher(clock: clock)
        var count = 0
        watcher.settingsOpened()
        watcher.returned { count += 1; return true }
        await waitUntil("retry budget") { count == 3 }
        await settle()
        watcher.returned { Issue.record("restarted on activation"); return false }
        await settle()
        #expect(count == 3)
        #expect(clock.sleepCount == 2)
    }

    @Test("A new click cancels delayed retry work")
    func newRequest() async {
        let watcher = PermissionGrantWatcher(clock: ImmediatePollClock())
        var count = 0
        watcher.settingsOpened()
        watcher.returned {
            count += 1
            watcher.expectSettings()
            return true
        }
        await waitUntil("first check") { count >= 1 }
        await settle()
        #expect(count == 1)
    }

    @Test("Cancellation retires a pending Settings return")
    func cancelledVisit() async {
        let watcher = PermissionGrantWatcher(clock: ImmediatePollClock())
        watcher.settingsOpened()
        watcher.cancel()
        watcher.returned { Issue.record("checked a cancelled visit"); return false }
        await settle()
    }

    @Test("Deallocation cancels a pending check")
    func releasedWatcher() async {
        var watcher: PermissionGrantWatcher? = PermissionGrantWatcher(clock: ImmediatePollClock())
        watcher?.settingsOpened()
        watcher?.returned { Issue.record("outlived the app"); return false }
        watcher = nil
        await settle()
    }

    // MARK: - The overlapping-probe race (view model, unchanged from BL-081)

    /// The failure the single-flight prevents: the user grants, and a slower
    /// in-flight probe writes a stale `.denied` afterwards.
    @Test("A slow stale probe cannot overwrite a fresh granted result")
    func staleProbeCannotOverwriteGrant() async {
        let permissions = MockPermissionProviding(.denied)
        permissions.holdsChecks = true
        let viewModel = RecorderViewModel(
            controller: MockRecordingControlling(),
            permissions: permissions,
            clock: ManualClock(),
            notificationCenter: NotificationCenter()
        )

        let first = Task { await viewModel.checkPermission() }
        await waitUntil("the first probe to be in flight") { permissions.checkCount >= 1 }

        permissions.status = .granted
        let second = Task { await viewModel.checkPermission() }
        // No positive edge to wait on: the point is that the second caller does
        // *not* issue its own probe, so give it every chance to and check it did not.
        await settle()

        permissions.holdsChecks = false
        permissions.resumePendingChecks()
        _ = await first.value
        _ = await second.value

        #expect(viewModel.permissionStatus == .granted)
    }

    @Test("Overlapping callers share one probe rather than each issuing their own")
    func overlappingCallersSingleFlight() async {
        let permissions = MockPermissionProviding(.denied)
        permissions.holdsChecks = true
        let viewModel = RecorderViewModel(
            controller: MockRecordingControlling(),
            permissions: permissions,
            clock: ManualClock(),
            notificationCenter: NotificationCenter()
        )
        #expect(permissions.checkCount == 0)

        let a = Task { await viewModel.checkPermission() }
        let b = Task { await viewModel.checkPermission() }
        // Wait for the shared probe to start, then settle: a second probe, if
        // the single-flight regressed, would be issued in that window.
        await waitUntil("the shared probe to be in flight") { permissions.checkCount >= 1 }
        await settle()

        permissions.holdsChecks = false
        permissions.resumePendingChecks()
        _ = await a.value
        _ = await b.value

        #expect(permissions.checkCount == 1)
    }
}

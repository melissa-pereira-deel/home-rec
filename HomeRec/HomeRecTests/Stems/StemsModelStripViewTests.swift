//
//  StemsModelStripViewTests.swift
//  HomeRecTests
//
//  The strip about a model that didn't download, on the two real surfaces:
//  where it is and isn't, its button, the keyboard and VoiceOver. What it must
//  leave alone is in `StemsModelStripLayoutTests`.
//

import AppKit
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsModelStripViewTests {

    private func shown(_ surface: StemsSurface, _ rig: StemsStatusLineRig, hasKeyboardNavigation: Bool = false) async -> UnseenSurface {
        await UnseenSurface(surface, rig, stems: rig.status, hasKeyboardNavigation: hasKeyboardNavigation)
    }

    // MARK: - What it says

    @Test("Each state is on both surfaces, as text and a button apart",
          arguments: StemsSurface.allCases, StemsStripCase.allCases)
    func states(_ surface: StemsSurface, _ target: StemsStripCase) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(target)
        let shown = await shown(surface, rig)
        defer { shown.close() }

        let strip = try #require(shown.strip)
        #expect(strip.label == target.strip.spokenLabel(beside: target.button))
        #expect((strip.value ?? "") == (target.strip.spokenValue ?? ""))
        #expect((strip.help ?? "") == (target.strip.tooltip ?? ""))
        #expect(!shown.elements.contains { $0.role == NSAccessibility.Role.image.rawValue && $0.frame.minY >= strip.frame.minY },
                "the triangle says nothing that the words don't")
        switch target {
        case .failed, .noConnection, .noSpace, .notWorking: #expect(shown.stripButton?.label == "Try again")
        case .notAvailable: #expect(shown.stripButton?.label == "Check for updates")
        case .downloading, .settingUp, .notAvailableNoUpdater: #expect(shown.stripButton == nil)
        }
        if let button = shown.stripButton {
            #expect(button.role == NSAccessibility.Role.button.rawValue && button.frame.height == 28)
            // Read last, after everything about the recording.
            #expect(shown.elements.last { $0.label != nil }?.label == button.label)
        }
    }

    @Test("A first download has no strip", arguments: StemsSurface.allCases)
    func firstDownload(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        rig.models.start()
        await waitUntil("the store to be read") { rig.status.settings == .off }
        rig.status.chooseOn(in: .settings)
        rig.status.confirmDownload()
        await waitUntil("the download") { rig.downloader.started == 1 }
        rig.downloader.reach(0.5, of: StemsSettingsRig.entry)
        let shown = await shown(surface, rig)
        defer { shown.close() }
        #expect(rig.status.settings.isDownloading && shown.strip == nil)
    }

    // MARK: - Where it isn't

    @Test("It goes with the file controls when a recording starts, and comes back with them",
          arguments: StemsSurface.allCases)
    func hiddenWhileRecording(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.failed)
        let shown = await shown(surface, rig)
        defer { shown.close() }
        #expect(shown.strip != nil)
        await rig.recorder.startRecording()
        #expect(rig.recorder.isRecording)
        await shown.update()
        #expect(shown.strip == nil && shown.stripButton == nil)
        await rig.recorder.stopRecording()
        await shown.update()
        #expect(shown.strip != nil && rig.status.strip == .failed(.download))
    }

    @Test("Without recording permission or a usable place for the app there is none",
          arguments: StemsSurface.allCases, [PermissionStatus.granted, .denied])
    func hiddenWhereTheAppCannotRecord(_ surface: StemsSurface, _ permission: PermissionStatus) async throws {
        let rig = try await StemsStatusLineRig(permission: permission,
                                               install: permission == .granted ? .translocated : .applications)
        defer { rig.cleanUp() }
        try await rig.showStrip(.failed)
        try await rig.showTake()
        let shown = await shown(surface, rig)
        defer { shown.close() }
        #expect(!rig.recorder.canRecord && shown.strip == nil && shown.stripButton == nil)
    }

    @Test("In the window it waits for the Applications folder notice to go; the popover has no such notice",
          arguments: StemsSurface.allCases)
    func oneAlertAtATime(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig(
            install: .elsewhere(URL(fileURLWithPath: "/Users/me/Downloads/Home Rec.app", isDirectory: true)))
        defer { rig.cleanUp() }
        try await rig.showStrip(.failed)
        let shown = await shown(surface, rig)
        defer { shown.close() }
        #expect(rig.recorder.installNotice != nil)
        #expect((shown.strip == nil) == (surface == .window))
        rig.recorder.dismissInstallLocationNotice()
        await shown.update()
        #expect(shown.strip != nil)
    }

    // MARK: - The button

    @Test("Try again downloads the model again, and the recording waits for it", arguments: StemsSurface.allCases)
    func triesAgain(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.noConnection)
        try await rig.showTake()
        let shown = await shown(surface, rig)
        defer { shown.close() }
        #expect(shown.line == nil)
        #expect(shown.elements.filter { $0.label == "Try again" }.count == 1)

        try #require(shown.stripButton).press()
        await shown.update()
        #expect(shown.strip?.label == "Downloading stems model" && shown.strip?.value == "0 percent")
        #expect(shown.stripButton == nil)
        await waitUntil("the second download") { rig.downloader.started == 2 }
        #expect(rig.queue.jobs.count == 1)
    }

    @Test("Without an updater that can be asked, the words say what the button would have offered", arguments: StemsSurface.allCases)
    func checksForUpdates(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.notAvailable)
        var checks = 0
        rig.status.checkForUpdates = { checks += 1 }
        let offered = await shown(surface, rig)
        defer { offered.close() }
        try #require(offered.stripButton).press()
        #expect(checks == 1 && offered.strip?.label == "Stems model isn't available.")

        rig.status.canCheckForUpdates = { false }
        let greyed = await shown(surface, rig)
        defer { greyed.close() }
        #expect(greyed.stripButton == nil)
        #expect(greyed.strip?.label == "Stems model isn't available. Check for an update to Home Rec.")
    }

    @Test("The button answers the pointer", arguments: StemsSurface.allCases)
    func hover(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.failed)
        let shown = await shown(surface, rig)
        defer { shown.close() }
        let button = try #require(shown.stripButton)
        let atRest = shown.render()
        await shown.point(at: button.center)
        #expect(shown.render().part(button.frame) != atRest.part(button.frame))
    }

    // MARK: - The keyboard

    @Test("Space on Try again hands the keyboard to Show in Finder, as the button goes", arguments: StemsSurface.allCases)
    func keyboardAfterTryAgain(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.failed)
        try await rig.showTake()
        let shown = await shown(surface, rig, hasKeyboardNavigation: true)
        defer { shown.close() }
        #expect(await shown.focus(controlAt: try #require(shown.stripButton).frame), "nothing there takes the keyboard")
        await shown.pressSpace()
        #expect(shown.stripButton == nil && rig.status.strip?.spokenValue == "0 percent")
        #expect(shown.focusedButton == "Show in Finder")
    }

    @Test("Space on a button that stays leaves the keyboard on it", arguments: StemsSurface.allCases)
    func keyboardStays(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.notAvailable)
        try await rig.showTake()
        let shown = await shown(surface, rig, hasKeyboardNavigation: true)
        defer { shown.close() }
        #expect(await shown.focus(controlAt: try #require(shown.stripButton).frame))
        await shown.pressSpace()
        #expect(shown.focusedButton == "Check for updates")
    }

    @Test("VoiceOver's press leaves the keyboard where it is", arguments: StemsSurface.allCases)
    func voiceOverPress(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.failed)
        try await rig.showTake()
        let shown = await shown(surface, rig, hasKeyboardNavigation: true)
        defer { shown.close() }
        let record = try #require(shown.element("Start recording"))
        #expect(await shown.focus(controlAt: record.frame.insetBy(dx: 4, dy: 4)))
        #expect(shown.focusedButton == "Start recording")
        await shown.voiceOverPress(try #require(shown.stripButton))
        #expect(shown.stripButton == nil)
        #expect(shown.focusedButton == "Start recording")
    }
}

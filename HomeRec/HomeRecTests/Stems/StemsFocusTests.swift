//
//  StemsFocusTests.swift
//  HomeRecTests
//
//  Where the keyboard is after a stems control took itself away, on the real
//  surfaces.
//
//  No window is shown or made key, so no other app loses the keyboard: these
//  only say that they are key, and that Keyboard navigation is on. What they
//  can't tell is what a Mac does with Tab from there, or the focus ring; that
//  is in `docs/manual-acceptance.md`.
//

import AppKit
import Combine
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsFocusTests {
    typealias Control = StemsFocus.Control
    typealias Panel = StemsFocus.Panel

    // MARK: - The rule

    @Test("The keyboard follows a control that is gone to the one the panel is then about", arguments: [
        // "Set up…", and Try again that has to ask first.
        (.setUp, .termsStep, .licenseLink), (.tryAgain, .termsStep, .licenseLink),
        (.download, .toggle, .toggle), (.tryAgain, .toggle, .toggle),
        // An old failure under the terms, and none.
        (.notNow, .toggleAndTryAgain, .tryAgain), (.notNow, .setUp, .setUp),
        (.toggle, .offQuestion, .keepOn),
        (.keepOn, .toggle, .toggle), (.keepOn, .toggleAndTryAgain, .toggle),
        (.turnOff, .toggle, .toggle), (.turnOff, .setUp, .setUp),
        // Without a model, and with one.
        (.toggle, .setUp, .setUp), (.toggle, .toggle, nil),
        // Still there: a failure whose store is being read.
        (.tryAgain, .toggleAndTryAgain, nil), (.setUp, .setUp, nil), (.licenseLink, .termsStep, nil),
        (.toggle, .nothing, nil),
    ] as [(Control, Panel, Control?)])
    func rule(_ pressed: Control, _ panel: Panel, _ expected: Control?) {
        #expect(StemsFocus.destination(afterPressing: pressed, showing: panel) == expected)
    }

    @Test("Nothing ever sends the keyboard to Download or to Turn off")
    func neverToWhatAgreesOrLoses() {
        for panel in Panel.allCases {
            for pressed in Control.allCases {
                let next = StemsFocus.destination(afterPressing: pressed, showing: panel)
                #expect(next != .download && next != .turnOff, "\(pressed), \(panel)")
            }
            #expect(StemsFocus.first(in: panel) != .download && StemsFocus.first(in: panel) != .turnOff)
        }
    }

    @Test("Only a press with the keyboard moves it: no click, and no control that didn't have it")
    func onlyByKeyboard() {
        for event in [NSEvent.EventType.keyDown, .keyUp, .mouseMoved, nil] {
            #expect(StemsFocus.movesKeyboard(hadKeyboard: true, during: event))
            #expect(!StemsFocus.movesKeyboard(hadKeyboard: false, during: event))
        }
        for event in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            #expect(!StemsFocus.movesKeyboard(hadKeyboard: true, during: event))
        }
    }

    // MARK: - The line

    /// Where the ✕ is kept, seen or not.
    private func cancelPlace(_ shown: UnseenSurface) throws -> CGRect {
        let line = try #require(shown.line).frame
        return CGRect(x: line.maxX - 28, y: line.minY, width: 28, height: 28)
    }

    @Test("After the ✕ of the line, Show in Finder has the keyboard", arguments: StemsSurface.allCases)
    func cancelStems(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .making)
        let shown = await UnseenSurface(surface, rig, stems: rig.status, hasKeyboardNavigation: true)
        defer { shown.close() }
        #expect(await shown.focus(controlAt: try cancelPlace(shown)))
        #expect(shown.focusedButton == StemsCopy.spokenCancelStems)
        await shown.pressSpace()
        #expect(shown.line == nil)
        #expect(shown.focusedButton == "Show in Finder")
    }

    /// Nothing in the app does this. If a macOS stops doing it, the rule needs
    /// one more row.
    @Test("After Try again of the line, the ✕ of the same row has the keyboard", arguments: StemsSurface.allCases)
    func tryStemsAgain(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .failed)
        let shown = await UnseenSurface(surface, rig, stems: rig.status, hasKeyboardNavigation: true)
        defer { shown.close() }
        #expect(await shown.focus(controlAt: try #require(shown.tryAgainButton).frame))
        await shown.pressSpace()
        #expect(shown.line?.value == "Waiting")
        #expect(shown.cancelButton != nil, "nothing in the row has the keyboard")
        // It is the ✕ that has it: this is what Space presses.
        await shown.pressSpace()
        #expect(shown.line == nil && rig.queue.jobs.isEmpty)
    }

    @Test("A press of the ✕ of the line by mouse or VoiceOver leaves the keyboard where it is", arguments: [true, false])
    func pressWithoutTheKeyboard(byMouse: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .making)
        let shown = await UnseenSurface(.popover, rig, stems: rig.status, hasKeyboardNavigation: true)
        defer { shown.close() }
        #expect(await shown.focus(controlAt: try #require(shown.element("Start recording")).frame))
        let place = try cancelPlace(shown)
        if byMouse {
            await shown.click(at: CGPoint(x: place.midX, y: place.midY))
        } else {
            await shown.point(at: CGPoint(x: place.midX, y: place.midY))
            await shown.voiceOverPress(try #require(shown.cancelButton))
        }
        #expect(shown.line == nil, "nothing was pressed")
        #expect(shown.focusedButton == "Start recording")
    }

    @Test("A click on the ✕ of the line moves the keyboard nowhere, even from that ✕")
    func clickOnFocusedCancelStems() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .making)
        let shown = await UnseenSurface(.popover, rig, stems: rig.status, hasKeyboardNavigation: true)
        defer { shown.close() }
        let place = try cancelPlace(shown)
        #expect(await shown.focus(controlAt: place))
        await shown.click(at: CGPoint(x: place.midX, y: place.midY))
        #expect(shown.line == nil, "the click pressed nothing")
        #expect(shown.focusedButton != "Show in Finder")
    }

    // MARK: - Settings

    private func settings(_ status: StemsStatusModel, _ rig: StemsSettingsRig) async -> UnseenSurface {
        await UnseenSurface(
            SettingsPopoverContent(stems: status)
                .heldToTop(over: Color(glassHex: 0x26282E))
                .homeRecTheme()
                .environmentObject(rig.recorder),
            hasKeyboardNavigation: true)
    }

    private func window(_ status: StemsStatusModel) async -> UnseenSurface {
        await UnseenSurface(StemsWindowController.section(status, notNow: { status.placeDidClose(.window) }).homeRecTheme(),
                            hasKeyboardNavigation: true)
    }

    private func focus(_ label: String, in shown: UnseenSurface) async throws {
        #expect(await shown.focus(controlAt: try #require(shown.element(label), "there is no \(label)").frame), "\(label)")
    }

    private static let license = "MIT license, stated by the publisher"

    // What Space does tells what has the keyboard: a control that has just
    // appeared has no view of its own to ask until the window next works out
    // its Tab order.

    @Test("From Set up… the keyboard goes to the licence link, after Download to the switch, and after Off back to Set up…")
    func throughTheFirstDownload() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        try await focus("Set up…", in: shown)
        await shown.pressSpace()
        #expect(rig.status.entryAskedAbout(in: .settings) != nil)
        await shown.pressSpace()
        #expect(rig.openedURLs.count == 1 && !rig.isOn, "the licence link didn't have the keyboard")

        try await focus(StemsSettingsRig.download, in: shown)
        await shown.pressSpace()
        #expect(rig.status.settings.isDownloading)
        await shown.pressSpace()
        #expect(rig.status.settings == .off, "the switch didn't have the keyboard")
        await shown.pressSpace()
        #expect(rig.status.entryAskedAbout(in: .settings) != nil, "Set up… didn't have the keyboard")
    }

    @Test("After Try again the switch has the keyboard", arguments: [false, true])
    func tryAgain(duringARecording: Bool) async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        if duringARecording { rig.isFileClosed.send(false) }
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        try await focus("Try again", in: shown)
        await shown.pressSpace()
        #expect(rig.status.settings.isDownloading)
        await shown.pressSpace()
        #expect(rig.status.settings == .off)
    }

    /// The failure is one from before launch, so the store is read again and
    /// the terms are asked again.
    @Test("After Try again that has to ask, the licence link has the keyboard, and after Not now Try again")
    func tryAgainThatAsks() async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        let status = rig.statusOfTheNextLaunch()
        let shown = await settings(status, rig)
        defer { shown.close() }
        try await focus("Try again", in: shown)
        await shown.pressSpace()
        await waitUntil("the question") { status.entryAskedAbout(in: .settings) != nil }
        await shown.update()
        await shown.pressSpace()
        #expect(rig.openedURLs.count == 1, "the licence link didn't have the keyboard")

        try await focus("Not now", in: shown)
        await shown.pressSpace()
        #expect(status.step == nil)
        await shown.pressSpace()
        await waitUntil("the question again") { status.entryAskedAbout(in: .settings) != nil }
        #expect(rig.isOn, "the switch had the keyboard")
    }

    @Test("After Not now in Settings, Set up… has the keyboard")
    func notNow() async throws {
        let rig = try await StemsSettingsRig.showing(.consent)
        defer { rig.cleanUp() }
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        try await focus("Not now", in: shown)
        await shown.pressSpace()
        #expect(rig.status.step == nil)
        await shown.pressSpace()
        #expect(rig.status.entryAskedAbout(in: .settings) != nil)
    }

    /// The menu opens the window with its question already asked.
    @Test("Opened by the menu, the window has the keyboard on the licence link, on Keep on, or on its first control")
    func arrivingInTheWindow() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        rig.status.chooseOn(in: .window)
        var shown = await window(rig.status)
        shown.window.becomeKey()
        await shown.update()
        await shown.pressSpace()
        #expect(rig.openedURLs.count == 1 && !rig.isOn)
        shown.close()

        let on = try await StemsSettingsRig.showing(.on)
        defer { on.cleanUp() }
        try await on.finishTakes()
        on.status.chooseOff(in: .window)
        shown = await window(on.status)
        defer { shown.close() }
        shown.window.becomeKey()
        await shown.update()
        await shown.pressSpace()
        #expect(on.status.step == nil && on.isOn)
    }

    @Test("Return agrees to nothing at the terms, wherever the keyboard is", arguments: StemsPlace.allCases)
    func returnNeverDownloads(place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        rig.status.chooseOn(in: place)
        let shown = place == .settings ? await settings(rig.status, rig) : await window(rig.status)
        defer { shown.close() }
        for control in [Self.license, StemsSettingsRig.download, "Not now"] {
            try await focus(control, in: shown)
            await shown.pressReturn()
            #expect(rig.preferenceWrites.isEmpty && rig.downloader.started == 0, "\(control)")
            #expect(rig.models.state == .notInstalled)
        }
    }

    @Test("The Off question has the keyboard on Keep on; from there it goes to the switch, and after Turn off to Set up…, or the switch with a model",
          arguments: [StemsSettingsRig.Scene.downloading, .on])
    func offQuestion(_ scene: StemsSettingsRig.Scene) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        try await rig.finishTakes()
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        #expect(await shown.focusSwitch())
        await shown.pressSpace()
        #expect(rig.status.step?.kind == .offQuestion)
        await shown.pressSpace()
        #expect(rig.status.step == nil && rig.isOn, "Keep on didn't have the keyboard")
        await shown.pressSpace()
        #expect(rig.status.step?.kind == .offQuestion, "the switch didn't have the keyboard")

        try await focus("Turn off", in: shown)
        await shown.pressSpace()
        #expect(!rig.isOn)
        await shown.pressSpace()
        if scene == .on {
            #expect(rig.isOn, "the switch didn't have the keyboard")
        } else {
            #expect(rig.status.entryAskedAbout(in: .settings) != nil, "Set up… didn't have the keyboard")
        }
    }

    @Test("When the last waiting recording is done, the Off question goes and the keyboard with it to the switch; elsewhere it stays",
          arguments: ["Keep on", "Turn off", "M4A"])
    func offQuestionEndsByItself(_ button: String) async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        let job = try await rig.finishTakes()[0]
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        rig.status.chooseOff(in: .settings)
        await shown.update()
        try await focus(button, in: shown)
        #expect(shown.focusedButton == button)

        try await rig.finish(job, with: .done(folder: rig.harness.saveDirectory))
        await shown.update()
        #expect(rig.status.step == nil && rig.isOn)
        #expect(shown.element("Keep on") == nil)
        #expect(shown.hasSwitchFocus == (button != "M4A"))
        if button == "M4A" { #expect(shown.focusedButton == "M4A") }
    }

    /// What ends with each press, by its place in the panel.
    nonisolated static let presses: [(StemsSettingsRig.Scene, String)] = [
        (.consent, StemsSettingsRig.download), (.consent, "Not now"), (.noConnection, "Try again"),
    ]

    @Test("In Settings, a press by mouse or VoiceOver leaves the keyboard where it is", arguments: presses, [true, false])
    func settingsPressWithoutTheKeyboard(_ press: (StemsSettingsRig.Scene, String), byMouse: Bool) async throws {
        let (scene, button) = press
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        try await focus("M4A", in: shown)
        let element = try #require(shown.element(button))
        if byMouse { await shown.click(at: element.center) } else { await shown.voiceOverPress(element) }
        #expect(shown.element(button) == nil, "nothing was pressed")
        // Like every pill, these take the keyboard when they are clicked, and
        // what macOS then does with it is left alone.
        if !byMouse { #expect(shown.focusedButton == "M4A") }
        let isOn = rig.isOn
        await shown.pressSpace()
        #expect(rig.isOn == isOn && rig.status.step == nil, "a control of the panel was given the keyboard")
    }
}

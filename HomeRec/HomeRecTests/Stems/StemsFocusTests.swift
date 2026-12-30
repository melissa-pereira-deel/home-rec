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

    // MARK: - The rule

    @Test("Only a control that is gone after a press sends the keyboard anywhere", arguments: Control.allCases)
    func rule(_ pressed: Control) {
        let expected: Control? = switch pressed {
        case .cancelStems: .showInFinder
        case .cancelDownload: .off
        case .download, .tryDownloadAgain: .cancelDownload
        case .keepOn: .on
        case .turnOff: .off
        case .showInFinder, .off, .on: nil
        }
        for event in [NSEvent.EventType.keyDown, .keyUp, .mouseMoved, nil] {
            #expect(StemsFocus.destination(afterPressing: pressed, hadKeyboard: true, during: event) == expected)
        }
        for event in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            #expect(StemsFocus.destination(afterPressing: pressed, hadKeyboard: true, during: event) == nil)
        }
        #expect(StemsFocus.destination(afterPressing: pressed, hadKeyboard: false, during: .keyUp) == nil)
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

    /// The controls that start a download, and where each of them is.
    nonisolated static let starts: [(StemsSettingsRig.Scene, String)] = [
        (.consent, "Download 84.3 megabytes"), (.noConnection, StemsCopy.tryAgain),
    ]

    @Test("In Settings, the keyboard goes from what starts a download to the ✕, and from there to Off",
          arguments: starts, [false, true])
    func startAndCancelDownload(_ start: (StemsSettingsRig.Scene, String), duringARecording: Bool) async throws {
        let (scene, button) = start
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        if duringARecording { rig.isFileClosed.send(false) }
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        #expect(await shown.focus(controlAt: try #require(shown.element(button)).frame))
        await shown.pressSpace()
        #expect(rig.status.settings.offersCancel)
        // What Space presses is what has the keyboard. The ✕ has no view of its
        // own to ask until the window next works out its Tab order.
        await shown.pressSpace()
        #expect(rig.status.settings == .off)
        #expect(shown.focusedButton == StemsCopy.off)
    }

    /// What asks before Stems goes off with a recording waiting.
    nonisolated static let waysOff = [StemsCopy.off, StemsCopy.spokenCancelDownload]

    @Test("The Off question has the keyboard on Keep on, and from there it goes to On, or after Turn off to Off", arguments: waysOff)
    func offQuestion(_ button: String) async throws {
        let rig = try await StemsSettingsRig.showing(.downloading)
        defer { rig.cleanUp() }
        try await rig.finishTakes()
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        #expect(await shown.focus(controlAt: try #require(shown.element(button)).frame))
        await shown.pressSpace()
        #expect(rig.status.step?.kind == .offQuestion)
        // What Space presses is what has the keyboard.
        await shown.pressSpace()
        #expect(rig.status.step == nil && rig.isOn, "Keep on didn't have the keyboard")
        #expect(shown.focusedButton == StemsCopy.on)

        rig.status.chooseOff(in: .settings)
        await shown.update()
        #expect(await shown.focus(controlAt: try #require(shown.element(StemsCopy.turnOff)).frame))
        await shown.pressSpace()
        #expect(!rig.isOn)
        #expect(shown.focusedButton == StemsCopy.off)
    }

    @Test("When the last waiting recording is done, the Off question goes and the keyboard with it to On; elsewhere it stays",
          arguments: [StemsCopy.keepOn, StemsCopy.turnOff, "M4A"])
    func offQuestionEndsByItself(_ button: String) async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        let job = try await rig.finishTakes()[0]
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        rig.status.chooseOff(in: .settings)
        await shown.update()
        #expect(await shown.focus(controlAt: try #require(shown.element(button)).frame))
        #expect(shown.focusedButton == button)

        try await rig.finish(job, with: .done(folder: rig.harness.saveDirectory))
        await shown.update()
        #expect(rig.status.step == nil && rig.isOn)
        #expect(shown.element(StemsCopy.keepOn) == nil)
        #expect(shown.focusedButton == (button == "M4A" ? "M4A" : StemsCopy.on))
    }

    nonisolated static let cancels: [StemsSettingsRig.Scene] = [.waitingForRecording, .downloading]
    nonisolated static let presses = starts + cancels.map { ($0, StemsCopy.spokenCancelDownload) }

    @Test("In Settings, a press by mouse or VoiceOver leaves the keyboard where it is", arguments: presses, [true, false])
    func settingsPressWithoutTheKeyboard(_ press: (StemsSettingsRig.Scene, String), byMouse: Bool) async throws {
        let (scene, button) = press
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        let shown = await settings(rig.status, rig)
        defer { shown.close() }
        #expect(await shown.focus(controlAt: try #require(shown.element("M4A")).frame))
        let element = try #require(shown.element(button))
        if byMouse { await shown.click(at: element.center) } else { await shown.voiceOverPress(element) }
        #expect(shown.element(button) == nil, "nothing was pressed")
        // Like every pill, Download takes the keyboard when it is clicked, and
        // what macOS then does with it is left alone.
        if scene != .consent || !byMouse { #expect(shown.focusedButton == "M4A") }
        await shown.pressSpace()
        #expect(rig.status.settings.offersCancel == !Self.cancels.contains(scene), "the ✕ was given the keyboard")
    }

    /// The failure is one from before launch, so the store is read again and
    /// the terms are asked again: there is no ✕ to go to.
    @Test("In Settings, Try again that leads to a question leaves the keyboard to macOS")
    func tryAgainWithoutADownload() async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        let status = rig.statusOfTheNextLaunch()
        let shown = await settings(status, rig)
        defer { shown.close() }
        #expect(await shown.focus(controlAt: try #require(shown.element(StemsCopy.tryAgain)).frame))
        await shown.pressSpace()
        await waitUntil("the question") { if case .consent = status.settings(in: .settings) { true } else { false } }
        await shown.update()
        #expect(shown.focusedButton != nil)
    }
}

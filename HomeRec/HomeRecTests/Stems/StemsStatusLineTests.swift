//
//  StemsStatusLineTests.swift
//  HomeRecTests
//
//  What the line under Show in Finder says and does, on the window and on the
//  menu-bar popover: read as VoiceOver reads it, and used by pointer, keyboard
//  and VoiceOver.
//

import AppKit
import Combine
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsStatusLineTests {

    // MARK: - What it says

    @Test("Each state is one line under Show in Finder, with its words, tooltip and buttons",
          arguments: StemsSurface.allCases, StemsLineCase.allCases)
    func says(_ surface: StemsSurface, _ target: StemsLineCase) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: target)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }

        #expect(shown.elements.filter { $0.label == "Stems" }.count == 1)
        let line = try #require(shown.line)
        #expect(line.value == target.line.spokenValue)
        // The tooltip, unless VoiceOver has just read the same.
        let tooltip = target.line.tooltip ?? ""
        #expect((line.help ?? "") == (tooltip == target.line.spokenValue ? "" : tooltip))
        #expect(line.actions.map(\.name) == ["Cancel stems for this recording"])

        let above = try #require(shown.showInFinder).frame
        #expect(abs(line.frame.minY - (above.maxY + 4)) < 0.6, "the line is not right under Show in Finder")
        #expect(line.frame.height >= 28)

        let tryAgain = shown.tryAgainButton
        #expect((tryAgain != nil) == target.line.offersTryAgain)
        if let tryAgain {
            // The tooltip of the line must not take this place.
            #expect(tryAgain.help == (target.setupError == nil ? "Makes stems for this recording again"
                                                               : "Downloads the model again"))
            #expect(tryAgain.role == NSAccessibility.Role.button.rawValue)
            #expect(tryAgain.frame.height >= 28 && tryAgain.frame.width >= 28)
            #expect(tryAgain.frame.minX >= line.frame.maxX - 0.6)
        }
    }

    @Test("With nothing to say there is no line, before, after or without a job", arguments: StemsSurface.allCases)
    func saysNothing(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        #expect(shown.line == nil)

        try await rig.showTake()
        await shown.update()
        #expect(shown.line != nil)
        try await rig.finishStems()
        await shown.update()
        #expect(shown.line == nil && shown.cancelButton == nil)
        #expect(shown.showInFinder != nil)

        // A microphone take, say: on show, and never queued.
        rig.recorder.lastRecordingURL = try rig.harness.makeTakeFile()
        await shown.update()
        #expect(shown.line == nil)
        #expect(shown.showInFinder != nil)
    }

    @Test("Without recording permission the line is hidden, and it comes back with it", arguments: StemsSurface.allCases)
    func hiddenWithoutPermission(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .failed)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        #expect(shown.line != nil)

        rig.recorder.permissionStatus = .denied
        await shown.update()
        #expect(shown.line == nil && shown.tryAgainButton == nil)
        #expect(shown.showInFinder != nil, "the recording is still there to show")

        rig.recorder.permissionStatus = .granted
        await shown.update()
        #expect(shown.line != nil)
    }

    @Test("While a recording is under way there is no line", arguments: StemsSurface.allCases)
    func noLineWhileRecording(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .battery)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        #expect(shown.line != nil)

        await rig.recorder.startRecording()
        #expect(rig.recorder.state == .recording)
        await shown.update()
        #expect(shown.line == nil)
    }

    @Test("While a recording is under way the line is gone, and the panel still turns Stems off and on",
          arguments: StemsSurface.allCases)
    func panelAnswersWhileRecording(_ surface: StemsSurface) async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        let take = try #require(try await rig.finishTakes().first).takeURL
        // It keeps to the old recording, so the line is only the window's to hide.
        let status = rig.makeStatus(over: rig.queue, lastRecording: Just(take))
        rig.recorder.lastRecordingURL = take
        let shown = await UnseenSurface(surface.view(of: rig.recorder, stems: status).homeRecTheme())
        defer { shown.close() }
        #expect(shown.line != nil, "there is nothing to hide")

        await rig.recorder.startRecording()
        #expect(rig.recorder.state == .recording)
        rig.isFileClosed.send(false)
        await shown.update()
        #expect(status.line != nil && shown.line == nil)

        let panel = HostedSettings(AnyView(StemsWindowController.section(status, notNow: {}).homeRecTheme()))
        try panel.pressSwitch()
        #expect(status.step?.kind == .offQuestion)
        await shown.update()
        #expect(shown.line == nil)
        try panel.press("Turn off")
        #expect(!rig.isOn && panel.panel().first?.isOn == false)
        try panel.pressSwitch()
        #expect(rig.isOn && panel.panel().first?.isOn == true)
    }

    // MARK: - The ✕

    @Test("The ✕ comes with the pointer, goes with it, and the words stay where they are",
          arguments: StemsSurface.allCases, [StemsLineCase.making, .noSpace])
    func cancelComesWithThePointer(_ surface: StemsSurface, _ target: StemsLineCase) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: target)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        let line = try #require(shown.line).frame
        let atRest = shown.render()
        #expect(shown.cancelButton == nil)

        await shown.point(at: CGPoint(x: line.midX, y: line.midY))
        let button = try #require(shown.cancelButton).frame
        #expect(button.width >= 28 && button.height >= 28)
        #expect(shown.line?.frame == line)
        let pointedAt = shown.render()
        #expect(pointedAt.part(button) != atRest.part(button), "nothing was drawn")
        // All the way across, up to where the ✕ is.
        let words = CGRect(x: 0, y: line.minY, width: button.minX, height: line.height)
        #expect(pointedAt.part(words) == atRest.part(words))
        #expect(pointedAt.isSame(as: atRest, above: line.minY))

        await shown.point(at: nil)
        #expect(shown.cancelButton == nil)
        #expect(shown.render().isSame(as: atRest))
    }

    @Test("The keyboard can reach the ✕, which then shows, and Space presses it", arguments: StemsSurface.allCases)
    func cancelByKeyboard(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .making)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        let line = try #require(shown.line).frame
        #expect(shown.cancelButton == nil)

        // The line ends with the room that is kept for it.
        let place = CGRect(x: line.maxX - 28, y: line.minY, width: 28, height: 28)
        #expect(await shown.focus(controlAt: place), "nothing there takes the keyboard")
        #expect(shown.cancelButton != nil)
        #expect(shown.line?.frame == line)

        await shown.pressSpace()
        #expect(rig.status.recording == .nothing)
        #expect(shown.line == nil)
    }

    @Test("Try again is reached by keyboard too, and brings the ✕ out")
    func tryAgainByKeyboard() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .failed)
        let shown = await UnseenSurface(.window, rig, stems: rig.status)
        defer { shown.close() }
        let button = try #require(shown.tryAgainButton).frame
        #expect(await shown.focus(controlAt: button))
        #expect(shown.cancelButton != nil)
        await shown.pressSpace()
        #expect(rig.status.line == .waiting(for: .itsTurn))
    }

    private enum Way: CaseIterable { case click, voiceOver }

    @Test("Cancelling drops this recording's stems and no other's", arguments: Way.allCases)
    private func cancels(by way: Way) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .waiting)
        #expect(rig.queue.jobs.count == 2)
        let shown = await UnseenSurface(.window, rig, stems: rig.status)
        defer { shown.close() }

        switch way {
        case .click:
            await shown.point(at: try #require(shown.line).center)
            try #require(shown.cancelButton).press()
        case .voiceOver:
            // At rest: nothing has pointed at the line.
            let action = try #require(shown.line?.actions.first)
            #expect(action.handler?() == true)
        }
        await shown.update()
        #expect(shown.line == nil)
        #expect(rig.queue.jobs.count == 1)
        #expect(rig.queue.jobs.first?.takePath != StemPath.canonical(try #require(rig.take)))
        #expect(shown.showInFinder != nil)
    }

    @Test("Try again queues the stems again", arguments: StemsSurface.allCases, [StemsLineCase.failed, .noSpace])
    func triesAgain(_ surface: StemsSurface, _ target: StemsLineCase) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: target)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        try #require(shown.tryAgainButton).press()
        await shown.update()
        #expect(shown.line?.value == "Waiting")
        #expect(shown.tryAgainButton == nil)
        #expect(rig.queue.jobs.count == 1)
    }

    @Test("Try again after a failed setup downloads the model again, once, and the recording goes on waiting",
          arguments: StemsSurface.allCases, [StemsLineCase.downloadFailed, .noConnection, .notEnoughSpace])
    func triesTheSetupAgain(_ surface: StemsSurface, _ target: StemsLineCase) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        rig.status.showWindow = { Issue.record("the terms were agreed to a moment ago") }
        try await rig.showTake(at: target)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        let button = try #require(shown.tryAgainButton)
        button.press()
        button.press()
        await waitUntil("the second download") { rig.downloader.started == 2 }
        await shown.update()
        #expect(rig.downloader.started == 2)
        #expect(shown.line?.value == "Waiting" && shown.tryAgainButton == nil)
        #expect(rig.queue.jobs.count == 1)
    }

    // MARK: - Contrast

    /// Compared with the filename and Show in Finder, which were settled long
    /// before: the words are as bright as the one, Try again as the other.
    @Test("The line is as bright as the controls above it, and brighter with Increase Contrast",
          arguments: StemsSurface.allCases)
    func contrast(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .failed)
        var brightness: [[CGFloat]] = []
        for contrast in [ColorSchemeContrast.standard, .increased] {
            let shown = await UnseenSurface(surface, rig, stems: rig.status, contrast: contrast)
            defer { shown.close() }
            let image = shown.render()
            let words = image.brightest(in: try #require(shown.line).frame)
            let tryAgain = image.brightest(in: try #require(shown.tryAgainButton).frame)
            #expect(abs(tryAgain - image.brightest(in: try #require(shown.showInFinder).frame)) < 0.03)
            #expect(words < tryAgain)
            brightness.append([words, tryAgain])
        }
        #expect(brightness[1][0] > brightness[0][0] + 0.08)
        #expect(brightness[1][1] > brightness[0][1] + 0.08)
    }
}

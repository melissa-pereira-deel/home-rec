//
//  StemsMenuClickTests.swift
//  HomeRecTests
//
//  What a click on a Stems row of the ••• menu does. The menu shows how things
//  were when it opened, and a download can finish or a recording stop while it
//  is open: the click has to do what is right by then.
//
//  The menu comes from the factory the app's own menu comes from, and its rows
//  are clicked as AppKit does, by sending their action. It is never opened. "Showing the window" only
//  takes a note of what was asked at that moment.
//

import AppKit
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsMenuClickTests {

    /// A menu that was opened at some point, and stays as it was.
    @MainActor
    private final class OpenMenu {
        private let menu: NSMenu
        /// The question in the window each time it was to be shown.
        var shown: [StemsStep.Kind?] { note.shown }
        private let note: Note
        private let models: ModelManager

        @MainActor
        private final class Note { var shown: [StemsStep.Kind?] = [] }

        init(_ rig: StemsSettingsRig, _ status: StemsStatusModel? = nil) {
            let status = status ?? rig.status
            let note = Note()
            self.note = note
            models = rig.models
            menu = MenuBarController.makeOverflowMenu(
                for: rig.recorder, apps: nil, updaterIsUsable: true, stems: status,
                showStemsWindow: { note.shown.append(status.step?.place == .window ? status.step?.kind : nil) }
            )
        }

        private var rows: [NSMenuItem] {
            menu.items.first { $0.identifier?.rawValue == "stems" }?.submenu?.items ?? []
        }

        /// The rows that can be clicked.
        var titles: [String] { rows.filter { $0.isEnabled && !$0.isSeparatorItem }.map(\.title) }

        func click(_ title: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
            let row = try #require(rows.first { $0.title == title }, "there is no \(title) row", sourceLocation: sourceLocation)
            let action = try #require(row.action, "\(title) is grey", sourceLocation: sourceLocation)
            let target = try #require(row.target as? NSObject, sourceLocation: sourceLocation)
            target.perform(action, with: row)
        }

        /// Clicks, and waits for the read of the disk that Try Again… begins.
        func choose(_ title: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try click(title, sourceLocation: sourceLocation)
            if title == "Try Again…" { await readsEnded() }
        }

        /// Returns once the reads begun by clicks have ended. The first read
        /// here lets those begin, and the second one queues behind them.
        func readsEnded() async {
            for _ in 0..<2 { await models.refresh() }
            await settle()
        }
    }

    private static let terms = StemsStep.Kind.terms(StemsSettingsRig.entry)

    // MARK: - Which rows open the window

    /// The state the menu opens in.
    enum Opening: CaseIterable, Sendable {
        case off, offWithAModel, on, onWithJobs, waiting, downloading, downloadingWithJobs, settingUp
        case failed, failedWithJobs, failedBeforeThisLaunch
    }

    private func rig(for opening: Opening) async throws -> (StemsSettingsRig, StemsStatusModel) {
        let rig = switch opening {
        case .off: try await StemsSettingsRig()
        case .offWithAModel: try await StemsSettingsRig(installed: StemsSettingsRig.receipt)
        case .on, .onWithJobs: try await StemsSettingsRig.showing(.on)
        case .waiting: try await StemsSettingsRig.showing(.waitingForRecording)
        case .downloading, .downloadingWithJobs, .failedWithJobs: try await StemsSettingsRig.showing(.downloading)
        case .settingUp: try await StemsSettingsRig.showing(.settingUp)
        case .failed, .failedBeforeThisLaunch: try await StemsSettingsRig.showing(.noConnection)
        }
        switch opening {
        case .onWithJobs, .downloadingWithJobs: try await rig.finishTakes(2)
        case .failedWithJobs:
            // Only a recording from before the failure waits.
            try await rig.finishTakes()
            rig.downloader.end(.failure(.offline))
            await waitUntil("the failure") { rig.models.state == .failed(.offline) }
        case .off, .offWithAModel, .on, .waiting, .downloading, .settingUp, .failed, .failedBeforeThisLaunch: break
        }
        return (rig, opening == .failedBeforeThisLaunch ? rig.statusOfTheNextLaunch() : rig.status)
    }

    @Test("A row opens the window exactly if it ends in “…”, and then at its question", arguments: Opening.allCases)
    func whichRowsOpenTheWindow(opening: Opening) async throws {
        let (first, status) = try await rig(for: opening)
        let titles = OpenMenu(first, status).titles
        first.cleanUp()
        #expect(titles.count >= 2)

        for title in titles {
            let (rig, status) = try await rig(for: opening)
            defer { rig.cleanUp() }
            let menu = OpenMenu(rig, status)
            try await menu.choose(title)
            await settle()
            #expect((menu.shown.count == 1) == title.hasSuffix("…"), "\(title) in \(opening)")
            #expect(menu.shown.count <= 1)
            for kind in menu.shown { #expect(kind == (title == "Off…" ? .offQuestion : Self.terms), "\(title)") }
            #expect((status.step != nil) == title.hasSuffix("…"), "\(title) in \(opening)")
        }
    }

    @Test("Each row does what it says")
    func eachRow() async throws {
        let off = try await StemsSettingsRig()
        defer { off.cleanUp() }
        try OpenMenu(off).click("New Recordings…")
        #expect(off.preferenceWrites.isEmpty && off.models.state == .notInstalled && off.downloader.started == 0)

        let here = try await StemsSettingsRig(installed: StemsSettingsRig.receipt)
        defer { here.cleanUp() }
        try OpenMenu(here).click("New Recordings")
        #expect(here.preferenceWrites == [true] && here.status.settings == .on(.ready))
        try OpenMenu(here).click("Off")
        #expect(here.preferenceWrites == [true, false] && here.models.isModelInstalled)

        // Stops the download, and keeps the setting until the question is answered.
        let (downloading, _) = try await rig(for: .downloading)
        defer { downloading.cleanUp() }
        try OpenMenu(downloading).click("Off")
        #expect(!downloading.isOn && downloading.models.state == .notInstalled)
        let (waiting, _) = try await rig(for: .downloadingWithJobs)
        defer { waiting.cleanUp() }
        try OpenMenu(waiting).click("Off…")
        #expect(waiting.isOn && waiting.queue.jobs.count == 2 && waiting.status.settings.isOn == true)

        let (failed, _) = try await rig(for: .failed)
        defer { failed.cleanUp() }
        try OpenMenu(failed).click("Try Again")
        await waitUntil("the second download") { failed.downloader.started == 2 }
    }

    // MARK: - A menu that is out of date

    @Test("Off, chosen as a recording begins to wait, asks instead of dropping it")
    func staleOff() async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        let writes = rig.preferenceWrites
        let menu = OpenMenu(rig)
        #expect(menu.titles == ["Off", "New Recordings"])
        // In the same turn, before anything else has followed.
        rig.queue.takeDidFinalize(rig.harness.take(at: try rig.harness.makeTakeFile()))
        try menu.click("Off")
        #expect(menu.shown == [.offQuestion])
        #expect(rig.queue.jobs.count == 1 && rig.preferenceWrites == writes)
        await rig.queue.waitUntilSettled()
    }

    /// AC30: a menu was built, the state changed, and the click is judged on
    /// the new state.
    enum Change: CaseIterable, Sendable {
        case theLastRecordingIsDone, theModelArrives, theModelGoes
        case aDownloadBegins, aDownloadFails, offWasChosen
        case theFailureIsRetried, theFailureIsOver, theFileIsGone, stemsAreHidden
    }

    @Test("A click is judged on what is true by then", arguments: Change.allCases)
    func staleClick(change: Change) async throws {
        let rig: StemsSettingsRig
        let menu: OpenMenu
        switch change {
        case .theLastRecordingIsDone:
            rig = try await StemsSettingsRig.showing(.on)
            let job = try await rig.finishTakes()[0]
            menu = OpenMenu(rig)
            try await rig.finish(job, with: .done(folder: rig.harness.saveDirectory))
            try await menu.choose("Off…")
            #expect(!rig.isOn && rig.status.step == nil, "there was nothing left to ask about")
            #expect(menu.shown.isEmpty)

        case .theModelArrives:
            rig = try await StemsSettingsRig()
            menu = OpenMenu(rig)
            try rig.store.install(StemsSettingsRig.receipt)
            await rig.models.refresh()
            try await menu.choose("New Recordings…")
            #expect(rig.isOn && rig.status.settings == .on(.ready))
            #expect(menu.shown.isEmpty && rig.status.step == nil)

        case .theModelGoes:
            rig = try await StemsSettingsRig(installed: StemsSettingsRig.receipt)
            menu = OpenMenu(rig)
            try FileManager.default.removeItem(at: rig.store.root)
            await rig.models.refresh()
            try await menu.choose("New Recordings")
            #expect(rig.preferenceWrites.isEmpty && rig.downloader.started == 0)
            #expect(menu.shown == [Self.terms])

        case .aDownloadBegins:
            rig = try await StemsSettingsRig()
            menu = OpenMenu(rig)
            await rig.startDownload(reaching: 0.5)
            let writes = rig.preferenceWrites
            try await menu.choose("New Recordings…")
            #expect(rig.preferenceWrites == writes && rig.downloader.started == 1)
            #expect(menu.shown.isEmpty && rig.status.step == nil)
            // Its tick was on Off, which is no longer in force.
            try await menu.choose("Off")
            #expect(!rig.isOn && rig.models.state == .notInstalled)

        case .aDownloadFails:
            rig = try await StemsSettingsRig()
            menu = OpenMenu(rig)
            await rig.failDownload(.offline)
            let writes = rig.preferenceWrites
            try await menu.choose("New Recordings…")
            await settle()
            // On is in force, and trying again is another row's.
            #expect(rig.status.settings == .on(.failed(.noConnection)))
            #expect(rig.preferenceWrites == writes && rig.downloader.started == 1)
            #expect(menu.shown.isEmpty && rig.status.step == nil)

        case .offWasChosen:
            rig = try await StemsSettingsRig.showing(.noConnection)
            menu = OpenMenu(rig)
            rig.status.chooseOff(in: .settings)
            let writes = rig.preferenceWrites
            try await menu.choose("Try Again")
            try await menu.choose("Off")
            #expect(rig.preferenceWrites == writes && rig.downloader.started == 1)
            #expect(menu.shown.isEmpty && rig.status.settings == .off)

        case .theFailureIsRetried:
            rig = try await StemsSettingsRig.showing(.noConnection)
            menu = OpenMenu(rig)
            rig.status.tryDownloadAgain(in: .settings)
            await waitUntil("the second download") { rig.downloader.started == 2 }
            try await menu.choose("Try Again")
            await settle()
            #expect(rig.downloader.started == 2 && menu.shown.isEmpty)

        case .theFailureIsOver:
            rig = try await StemsSettingsRig.showing(.noConnection)
            menu = OpenMenu(rig)
            try rig.store.install(StemsSettingsRig.receipt)
            await rig.models.refresh()
            #expect(rig.status.settings == .on(.ready))
            try await menu.choose("Try Again")
            await settle()
            #expect(rig.status.settings == .on(.ready) && rig.downloader.started == 1)
            #expect(menu.shown.isEmpty && rig.status.step == nil)

        case .theFileIsGone:
            rig = try await StemsSettingsRig.showing(.noConnection)
            menu = OpenMenu(rig)
            rig.status.tryDownloadAgain(in: .settings)
            await waitUntil("the second download") { rig.downloader.started == 2 }
            rig.downloader.end(.failure(.withdrawn))
            await waitUntil("the failure") { rig.models.state == .failed(.downloadNotAvailable) }
            try await menu.choose("Try Again")
            await settle()
            #expect(rig.downloader.started == 2 && menu.shown.isEmpty)

        case .stemsAreHidden:
            rig = try await StemsSettingsRig(canSplitStems: false, installed: StemsSettingsRig.receipt)
            menu = OpenMenu(rig)
            #expect(menu.titles.isEmpty)
            for click in StemsMenuClick.allCases {
                rig.status.menuRowChosen(click) { Issue.record("the window was to be shown") }
            }
            #expect(rig.preferenceWrites.isEmpty && rig.status.step == nil)
        }
        rig.cleanUp()
    }

    @Test("Nothing happens before it is known what is on")
    func notKnownYet() async throws {
        let rig = try await StemsSettingsRig.showing(.notKnownYet)
        defer { rig.cleanUp() }
        #expect(OpenMenu(rig).titles.isEmpty)
        for click in StemsMenuClick.allCases {
            rig.status.menuRowChosen(click) { Issue.record("the window was to be shown") }
        }
        #expect(rig.preferenceWrites.isEmpty && rig.status.step == nil && rig.downloader.started == 0)
    }

    // MARK: - What is in force already

    @Test("The ticked row does nothing, also to a question that is open", arguments: StemsPlace.allCases)
    func chosenAgain(place: StemsPlace) async throws {
        let off = try await StemsSettingsRig()
        defer { off.cleanUp() }
        off.status.chooseOn(in: place)
        let asked = off.status.step
        var menu = OpenMenu(off)
        try await menu.choose("Off")
        #expect(off.preferenceWrites.isEmpty && off.status.step == asked && asked != nil)
        #expect(menu.shown.isEmpty)

        let on = try await StemsSettingsRig.showing(.on)
        defer { on.cleanUp() }
        let writes = on.preferenceWrites
        menu = OpenMenu(on)
        try await menu.choose("New Recordings")
        #expect(on.status.step == nil)
        try await on.finishTakes()
        on.status.chooseOff(in: place)
        try await menu.choose("New Recordings")
        #expect(on.preferenceWrites == writes && on.status.step?.place == place)
        #expect(menu.shown.isEmpty)
    }

    // MARK: - A question that is open already

    @Test("A row with “…” brings the window forward if it asks already, and takes the question from Settings",
          arguments: StemsPlace.allCases)
    func askedAlready(place: StemsPlace) async throws {
        let off = try await StemsSettingsRig()
        defer { off.cleanUp() }
        off.status.chooseOn(in: place)
        var menu = OpenMenu(off)
        try await menu.choose("New Recordings…")
        #expect(menu.shown == [Self.terms] && off.status.step?.place == .window)

        let (on, _) = try await rig(for: .onWithJobs)
        defer { on.cleanUp() }
        on.status.chooseOff(in: place)
        menu = OpenMenu(on)
        try await menu.choose("Off…")
        #expect(menu.shown == [.offQuestion] && on.status.step?.place == .window)

        let (failed, status) = try await rig(for: .failedBeforeThisLaunch)
        defer { failed.cleanUp() }
        await status.tryDownloadAgain(in: place)?.value
        #expect(status.step?.place == place)
        menu = OpenMenu(failed, status)
        try await menu.choose("Try Again…")
        #expect(menu.shown == [Self.terms] && status.step?.place == .window)
        #expect(failed.downloader.started == 1, "downloaded without asking")
    }

    // MARK: - Try Again…, which reads the disk first

    @Test("Try Again… opens the window after the disk was read, and only if a download is needed",
          arguments: [false, true])
    func tryAgainReadsTheDisk(isModelThere: Bool) async throws {
        let (rig, status) = try await rig(for: .failedBeforeThisLaunch)
        defer { rig.cleanUp() }
        if isModelThere { try rig.store.install(StemsSettingsRig.receipt) }
        let menu = OpenMenu(rig, status)
        try menu.click("Try Again…")
        #expect(menu.shown.isEmpty, "shown before the disk was read")
        await menu.readsEnded()
        #expect(menu.shown == (isModelThere ? [] : [Self.terms]))
        #expect(status.settings == .on(isModelThere ? .ready : .failed(.noConnection)))
        #expect(rig.downloader.started == 1)
    }

    /// Settings pressed last, or the user decided, before the disk answered.
    @Test("Settled elsewhere before the disk was read, Try Again… opens no window", arguments: [true, false])
    func tryAgainOvertaken(byOff: Bool) async throws {
        let (rig, status) = try await rig(for: .failedBeforeThisLaunch)
        defer { rig.cleanUp() }
        let menu = OpenMenu(rig, status)
        try menu.click("Try Again…")
        let other = byOff ? nil : status.tryDownloadAgain(in: .settings)
        if byOff { status.chooseOff(in: .settings) }
        await menu.readsEnded()
        await other?.value
        #expect(menu.shown.isEmpty)
        #expect(status.step?.place == (byOff ? nil : .settings))
    }

    /// The window is for the question that a read opened, and each time once: a
    /// second read that ends later must not raise it over what the user is
    /// doing by then.
    enum Before: CaseIterable, Sendable { case tryAgain, tryAgainInSettings, offAndNewRecordings, askedThenSettings }

    @Test("However many clicks come before the disk was read, the window opens for the last one, and once", arguments: Before.allCases)
    func windowOpensOnce(before: Before) async throws {
        let (rig, status) = try await rig(for: .failedBeforeThisLaunch)
        defer { rig.cleanUp() }
        let menu = OpenMenu(rig, status)
        var expected = [Self.terms]
        switch before {
        case .tryAgain:
            try menu.click("Try Again…")
            try menu.click("Try Again…")
            #expect(menu.shown.isEmpty)
        case .tryAgainInSettings:
            // Whichever read ends first answers for the last press: the menu's.
            status.tryDownloadAgain(in: .settings)
            try menu.click("Try Again…")
            #expect(menu.shown.isEmpty)
        case .offAndNewRecordings:
            try menu.click("Try Again…")
            try menu.click("Off")
            try menu.click("New Recordings")
            #expect(menu.shown == expected, "New Recordings asks at once")
        case .askedThenSettings:
            try await menu.choose("Try Again…")
            #expect(menu.shown == expected)
            // Settings waits for its answer as the menu is used again. The
            // window comes forward, and the last press keeps the question.
            status.tryDownloadAgain(in: .settings)
            try menu.click("Try Again…")
            expected.append(Self.terms)
            #expect(menu.shown == expected, "it asks already, so there is nothing to wait for")
        }
        await menu.readsEnded()
        #expect(menu.shown == expected)
        #expect(status.step == StemsStep(place: .window, kind: Self.terms))
        #expect(rig.downloader.started == 1)
    }
}

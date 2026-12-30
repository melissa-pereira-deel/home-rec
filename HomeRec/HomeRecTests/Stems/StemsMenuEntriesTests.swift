//
//  StemsMenuEntriesTests.swift
//  HomeRecTests
//
//  The Stems row of the ••• menu: what it says in every state, where it sits,
//  and that without Stems the menu is the one it was before.
//
//  The words are written out here and never taken from `StemsCopy`. No menu is
//  opened: the rows are read from the builder and from the `NSMenu` that both
//  surfaces show.
//

import AppKit
import Foundation
import SwiftUI
import Testing
@testable import HomeRec

/// A menu in lines of text: "✓" for a tick, brackets for a grey row, "—" for a
/// separator, ">" for a row with a submenu, whose rows follow, indented.
@MainActor
enum MenuOutline {
    static func lines(_ entries: [OverflowEntry]) -> [String] {
        entries.flatMap { entry -> [String] in
            switch entry {
            case .separator: ["—"]
            case .sectionHeader(let title): ["# \(title)"]
            case .disabledNotice(let title): ["(\(title))"]
            case .action(let row): [line(row.title, row.isChecked, row.isEnabled)]
            case .submenu(let row):
                [line(row.title + " >", row.isChecked, row.isEnabled)] + lines(row.entries).map { "  " + $0 }
            }
        }
    }

    static func lines(_ menu: NSMenu) -> [String] {
        menu.items.flatMap { item -> [String] in
            if item.isSeparatorItem { return ["—"] }
            if item.isSectionHeader { return ["# \(item.title)"] }
            let title = line(item.title + (item.hasSubmenu ? " >" : ""), item.state == .on, item.isEnabled)
            return [title] + (item.submenu.map(lines) ?? []).map { "  " + $0 }
        }
    }

    /// Everything a row is made of but its closure, for "the same menu".
    static func everything(_ entries: [OverflowEntry]) -> [String] {
        entries.flatMap { entry -> [String] in
            switch entry {
            case .separator, .sectionHeader, .disabledNotice: lines([entry])
            case .action(let row):
                ["\(row.id) | \(line(row.title, row.isChecked, row.isEnabled)) | \(row.toolTip ?? "no tooltip")"
                    + " | \(row.commandKey.map(String.init) ?? "no key") | \(row.isSourceRow ? "source" : "no source")"]
            case .submenu(let row):
                ["\(row.id) | \(line(row.title + " >", row.isChecked, row.isEnabled))"
                    + " | \(row.isSourceRow ? "source" : "no source")"] + everything(row.entries).map { "  " + $0 }
            }
        }
    }

    private static func line(_ title: String, _ isChecked: Bool, _ isEnabled: Bool) -> String {
        let text = (isChecked ? "✓ " : "") + title
        return isEnabled ? text : "(\(text))"
    }
}

@MainActor
@Suite(.serialized)
struct StemsMenuEntriesTests {

    // MARK: - Every state

    struct State: Sendable, CustomTestStringConvertible {
        let stems: StemsMenuSnapshot
        let row: String
        let submenu: [String]
        var testDescription: String { ([row] + submenu).joined(separator: " · ") }
    }

    /// Every state and its rows, both ways where "…" differs.
    nonisolated static let states: [State] = [
        State(stems: .notKnownYet, row: "Split into Stems >",
              submenu: ["(Off)", "(New Recordings)", "(Checking whether a model is on this Mac.)"]),
        State(stems: .off(needsTerms: true), row: "Split into Stems >", submenu: ["✓ Off", "New Recordings…"]),
        State(stems: .off(needsTerms: false), row: "Split into Stems >", submenu: ["✓ Off", "New Recordings"]),
        State(stems: .on(.waitingForRecording, offAsks: false), row: "✓ Split into Stems >",
              submenu: ["Off", "✓ New Recordings", "—", "(Downloads after this recording)"]),
        State(stems: .on(.downloading, offAsks: false), row: "✓ Split into Stems >",
              submenu: ["Off", "✓ New Recordings", "—", "(Downloading…)"]),
        State(stems: .on(.settingUp, offAsks: true), row: "✓ Split into Stems >",
              submenu: ["Off…", "✓ New Recordings", "—", "(Setting up…)"]),
        State(stems: .on(.ready, offAsks: false), row: "✓ Split into Stems >", submenu: ["Off", "✓ New Recordings"]),
        State(stems: .on(.ready, offAsks: true), row: "✓ Split into Stems >", submenu: ["Off…", "✓ New Recordings"]),
        State(stems: .on(.failed(.download, tryAgainAsks: false), offAsks: false),
              row: "✓ Split into Stems (model didn't download) >", submenu: ["Off", "✓ New Recordings", "—", "Try Again"]),
        State(stems: .on(.failed(.notWorking, tryAgainAsks: false), offAsks: false),
              row: "✓ Split into Stems (model not working) >", submenu: ["Off", "✓ New Recordings", "—", "Try Again"]),
        State(stems: .on(.failed(.noConnection, tryAgainAsks: true), offAsks: true),
              row: "✓ Split into Stems (no connection) >", submenu: ["Off…", "✓ New Recordings", "—", "Try Again…"]),
        State(stems: .on(.failed(.notEnoughSpace(requiredBytes: 224_000_000), tryAgainAsks: false), offAsks: false),
              row: "✓ Split into Stems (not enough space) >", submenu: ["Off", "✓ New Recordings", "—", "Try Again"]),
        State(stems: .on(.failed(.downloadNotAvailable, tryAgainAsks: true), offAsks: false),
              row: "✓ Split into Stems (model not available) >",
              submenu: ["Off", "✓ New Recordings", "—", "(Check for an update to Home Rec.)"]),
    ]

    private static let sources = [
        "# Capture Source", "✓ All System Audio", "App >", "  (Looking for open apps…)",
        "Microphone >", "  (No microphones found)", "—",
    ]
    private static let appActions = [
        "Show Window", "—", "Recover Recordings…", "—", "Export Diagnostics…", "Report a Problem", "About Home Rec",
        "Check for Updates…", "—", "Quit Home Rec",
    ]

    private static func stemsRow(_ context: OverflowContext) -> OverflowSubmenu? {
        OverflowMenu.entries(context).lazy.compactMap { entry in
            if case .submenu(let row) = entry, row.id == "stems" { row } else { nil }
        }.first
    }

    @Test("Every state has the approved rows, after the sources, and first while recording", arguments: states)
    func rowsPerState(_ state: State) throws {
        let stems = [state.row] + state.submenu.map { "  " + $0 } + ["—"]
        let idle = OverflowContext(stems: state.stems)
        #expect(MenuOutline.lines(OverflowMenu.entries(idle)) == Self.sources + stems + Self.appActions)
        let recording = OverflowContext(allowsCaptureSourceChange: false, stems: state.stems)
        #expect(MenuOutline.lines(OverflowMenu.entries(recording)) == stems + Self.appActions)

        let row = try #require(Self.stemsRow(idle))
        #expect(!row.isSourceRow)
        #expect(!OverflowMenu.actions(recording).contains { $0.isSourceRow })
    }

    /// VoiceOver reads the menu's own items: the tick from their state, and a
    /// grey row from their being disabled, as for the capture sources.
    @Test("The menu itself has the same rows, ticks and grey rows, and New Recordings has the only tooltip",
          arguments: states)
    func menuItems(_ state: State) throws {
        let context = OverflowContext(stems: state.stems)
        let menu = OverflowMenu.makeNSMenu(context, onStems: { _ in })
        #expect(MenuOutline.lines(menu) == MenuOutline.lines(OverflowMenu.entries(context)))

        let item = try #require(menu.items.first { $0.identifier?.rawValue == "stems" })
        let rows = try #require(item.submenu).items
        // macOS draws the tooltip of a row with a submenu over the submenu's
        // first item. So that row has none, in this menu or any later one.
        for parent in menu.items where parent.hasSubmenu {
            #expect(parent.toolTip == nil, "\(parent.title)")
        }
        let adds = "Adds 4 files: vocals, drums, bass, other."
        for row in rows {
            let isOn = row.title.hasPrefix("New Recordings")
            #expect(row.toolTip == (isOn ? adds : nil), "\(row.title)")
        }
        #expect(rows.count { $0.toolTip != nil } == 1)
        // Nothing beside the tooltip says it, or VoiceOver could say it twice.
        #expect((menu.items + rows).allSatisfy { $0.accessibilityHelp() == nil && $0.accessibilityLabel() ?? "" != adds })
        for row in rows where !row.isSeparatorItem {
            // Without an action AppKit can't light a grey row again.
            #expect((row.action != nil) == row.isEnabled, "\(row.title)")
            #expect((row.target != nil) == row.isEnabled, "\(row.title)")
        }
    }

    // MARK: - Beside the panel

    /// Without what differs on purpose: a capital, how far a download is, and
    /// the "…" of something that goes on or asks.
    private static func core(_ words: String) -> String {
        words.lowercased().replacing(/…$| \d+%$/, with: "")
    }

    /// Each surface has its words in a table of its own. This holds the two
    /// together: a state added or reworded on one side only fails here.
    @Test("In every state the menu says what the panel says, and offers what it offers",
          arguments: StemsSettingsRig.Scene.allCases, [false, true])
    func saysWhatThePanelSays(scene: StemsSettingsRig.Scene, afterRelaunch: Bool) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        let status = afterRelaunch ? rig.statusOfTheNextLaunch() : rig.status
        // The window's, so that terms asked in Settings leave the state on show.
        let shown = HostedSettings(AnyView(StemsWindowController.section(status, notNow: {}).homeRecTheme()))
        let panel = shown.panel()
        let context = MenuBarController.context(for: rig.recorder, apps: nil, updaterIsUsable: true, stems: status)
        let found = Self.stemsRow(context)
        #expect((found == nil) == (scene == .hidden) && panel.isEmpty == (scene == .hidden))
        guard let row = found else { return }

        let lines = MenuOutline.lines(row.entries)
        let buttons = panel.filter(\.isButton).map(\.label)
        let toggle = panel.first(where: \.isSwitch)

        // What is on, and whether that can be told.
        #expect(row.isChecked == (toggle?.isOn == true))
        #expect(lines.contains("✓ New Recordings") == (toggle?.isOn == true))
        #expect(lines.contains("✓ Off") == (toggle?.isOn == false || buttons.contains("Set up…")))
        // On asks first in both, or in neither.
        #expect(lines.contains("New Recordings…") == buttons.contains("Set up…"))

        // What goes on or went wrong: in brackets in the title, or a grey row.
        let problem = row.title.firstMatch(of: /\((.+)\)$/).map { String($0.1) }
        let notice = row.entries.lazy.compactMap { if case .disabledNotice(let words) = $0 { words } else { nil } }.first
        // Both only for a file that is gone, where the row is what helps.
        #expect((problem != nil && notice != nil) == (scene == .downloadNotAvailable))
        if problem != nil { #expect(notice == (scene == .downloadNotAvailable ? status.settings.advice : nil)) }
        if scene == .notKnownYet {
            // The panel has nothing to press then, and only the menu says why.
            #expect(buttons.isEmpty && toggle == nil && status.settings.text == nil)
            #expect(lines.allSatisfy { $0.hasPrefix("(") })
        } else {
            #expect((problem ?? notice).map(Self.core) == status.settings.text.map(Self.core))
        }
        #expect((problem != nil) == status.settings.isFailure)

        // Never for a file that is gone, whatever was agreed to.
        let retries = lines.filter { $0.localizedCaseInsensitiveContains("try again") }
        #expect(retries.map(Self.core) == buttons.filter { $0 == "Try again" }.map(Self.core))
        if scene == .downloadNotAvailable { #expect(retries.isEmpty) }

        // The tooltip is the panel's own line, where nothing else is there.
        let tips = OverflowMenu.actions(OverflowContext(stems: context.stems)).filter { $0.id == "stems.on" }.map(\.toolTip)
        let adds = panel.map(\.value).filter { $0.hasPrefix("Adds") }
        let namesTheModel = status.settings == .on(.ready) && status.installedModel != nil
        #expect(adds == (status.settings.text == nil && !namesTheModel ? tips : []))
    }

    // MARK: - Without Stems

    /// Written out from the menu as it was before Stems.
    @Test("Without Stems the menu is the one from before, entry by entry")
    func withoutStems() {
        let app = [
            "showWindow | Show Window | no tooltip | no key | no source",
            "—",
            "recoverRecordings | Recover Recordings…"
                + " | Useful if you forgot to save a recording, or if Home Rec crashed mid-recording. | no key | no source",
            "—",
            "exportDiagnostics | Export Diagnostics… | no tooltip | no key | no source",
            "reportProblem | Report a Problem | no tooltip | no key | no source",
            "about | About Home Rec | no tooltip | no key | no source",
            "checkForUpdates | Check for Updates… | no tooltip | no key | no source",
            "—",
            "quit | Quit Home Rec | no tooltip | q | no source",
        ]
        #expect(MenuOutline.everything(OverflowMenu.entries(OverflowContext(stems: nil))) == [
            "# Capture Source",
            "sourceSystemAll | ✓ All System Audio | no tooltip | no key | source",
            "sourcePerApp | App > | source",
            "  (Looking for open apps…)",
            "sourceMicrophone | Microphone > | source",
            "  (No microphones found)",
            "—",
        ] + app)
        let recording = OverflowContext(allowsCaptureSourceChange: false, stems: nil)
        #expect(MenuOutline.everything(OverflowMenu.entries(recording)) == app)
        #expect(OverflowContext().stems == nil)
    }

    // MARK: - From what Stems knows

    @Test("The menu shows the state that Settings and the window share", arguments: [
        (.hidden, nil), (.notKnownYet, .notKnownYet), (.off, .off(needsTerms: true)),
        // The terms are open in Settings, and nothing is on.
        (.consent, .off(needsTerms: true)),
        (.waitingForRecording, .on(.waitingForRecording, offAsks: false)),
        (.downloading, .on(.downloading, offAsks: false)), (.settingUp, .on(.settingUp, offAsks: false)),
        (.on, .on(.ready, offAsks: false)),
        (.offModelHere, .off(needsTerms: false)), (.onOldReceipt, .on(.ready, offAsks: false)),
        (.downloadNotAvailable, .on(.failed(.downloadNotAvailable, tryAgainAsks: false), offAsks: false)),
        // Agreed to in this launch, so Try Again asks nothing.
        (.downloadFailed, .on(.failed(.download, tryAgainAsks: false), offAsks: false)),
        (.notWorking, .on(.failed(.notWorking, tryAgainAsks: false), offAsks: false)),
        (.noConnection, .on(.failed(.noConnection, tryAgainAsks: false), offAsks: false)),
        (.notEnoughSpace,
         .on(.failed(.notEnoughSpace(requiredBytes: 224_000_000), tryAgainAsks: false), offAsks: false)),
    ] as [(StemsSettingsRig.Scene, StemsMenuSnapshot?)])
    func snapshot(of scene: StemsSettingsRig.Scene, is expected: StemsMenuSnapshot?) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        #expect(rig.status.menuSnapshot == expected)
        let context = MenuBarController.context(for: rig.recorder, apps: nil, updaterIsUsable: true, stems: rig.status)
        #expect(context.stems == expected)
    }

    @Test("A model that is here needs no terms, and one that is gone from the host no Try Again")
    func modelHereOrGone() async throws {
        let here = try await StemsSettingsRig(installed: StemsSettingsRig.receipt)
        defer { here.cleanUp() }
        #expect(here.status.menuSnapshot == .off(needsTerms: false))

        let gone = try await StemsSettingsRig()
        defer { gone.cleanUp() }
        await gone.startDownload(reaching: 0.1)
        gone.downloader.end(.failure(.withdrawn))
        await waitUntil("the failure") { gone.models.state == .failed(.downloadNotAvailable) }
        let context = OverflowContext(stems: gone.status.menuSnapshot)
        #expect(MenuOutline.lines(Self.stemsRow(context)?.entries ?? [])
                == ["Off", "✓ New Recordings", "—", "(Check for an update to Home Rec.)"])
    }

    /// What the row says and what the click does come from the same condition.
    @Test("Try Again says that it asks exactly when nothing was agreed to since launch")
    func tryAgainAsks() async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        let next = rig.statusOfTheNextLaunch()
        #expect(next.menuSnapshot == .on(.failed(.noConnection, tryAgainAsks: true), offAsks: false))
        await next.tryDownloadAgain(in: .window)?.value
        #expect(next.step?.kind == .terms(StemsSettingsRig.entry))
        next.confirmDownload()
        await waitUntil("the second download") { rig.downloader.started == 2 }
        rig.downloader.end(.failure(.offline))
        await waitUntil("the second failure") { rig.models.state == .failed(.offline) }
        #expect(next.menuSnapshot == .on(.failed(.noConnection, tryAgainAsks: false), offAsks: false))
    }

    /// `unfinishedCount` follows a turn later, and the menu may open before it.
    @Test("Off says that it asks from the moment a recording waits until the last one is done")
    func offAsks() async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        rig.queue.takeDidFinalize(rig.harness.take(at: try rig.harness.makeTakeFile()))
        #expect(rig.status.unfinishedCount == 0, "this was to be before the number follows")
        #expect(rig.status.menuSnapshot == .on(.ready, offAsks: true))
        await rig.queue.waitUntilSettled()
        await settle()
        try await rig.finish(rig.queue.jobs[0], with: .done(folder: rig.harness.saveDirectory))
        #expect(rig.status.menuSnapshot == .on(.ready, offAsks: false))
    }

    @Test("A question changes nothing in the menu, wherever it is asked", arguments: StemsPlace.allCases)
    func questionIsNotShown(place: StemsPlace) async throws {
        let off = try await StemsSettingsRig()
        defer { off.cleanUp() }
        off.status.chooseOn(in: place)
        #expect(off.status.step?.place == place)
        #expect(off.status.menuSnapshot == .off(needsTerms: true))

        let on = try await StemsSettingsRig.showing(.on)
        defer { on.cleanUp() }
        try await on.finishTakes()
        on.status.chooseOff(in: place)
        #expect(on.status.step?.kind == .offQuestion)
        #expect(on.status.menuSnapshot == .on(.ready, offAsks: true))
    }
}

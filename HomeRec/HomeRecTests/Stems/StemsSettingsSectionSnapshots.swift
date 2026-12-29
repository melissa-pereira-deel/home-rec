//
//  StemsSettingsSectionSnapshots.swift
//  HomeRecTests
//
//  Renders Settings in every state stems can put it in, in both palettes, and
//  the Stems window's panel, so that someone can look at all of them. Nothing
//  here compares images; see `ReskinSnapshots` for why. There is no light set
//  because the app has no light palette.
//
//  Each state is reached by the clicks that lead to it, over the real status
//  model. Opt-in, because it writes files:
//
//      TEST_RUNNER_HR_STEMS_SETTINGS_SNAPSHOT=/tmp/stems-settings xcodebuild test \
//        -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
//        -destination 'platform=macOS' \
//        -only-testing:HomeRecTests/StemsSettingsSectionSnapshots
//
//  The `TEST_RUNNER_` prefix is required: xcodebuild hands the test process only
//  variables that carry it, and takes it off on the way.
//

import AppKit
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsSettingsSectionSnapshots {

    private nonisolated static var outputPath: String? {
        ProcessInfo.processInfo.environment["HR_STEMS_SETTINGS_SNAPSHOT"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// What the glass measures over a mid-grey desktop. An offscreen window has
    /// no desktop to blur.
    private static let ground = Color(glassHex: 0x26282E)

    private func write(_ name: String, _ view: some View) async throws {
        let folder = URL(fileURLWithPath: try #require(Self.outputPath), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shown = await UnseenSurface(view.background(Self.ground).homeRecTheme())
        defer { shown.close() }
        // In a window without the keyboard, macOS leaves the switch's tint out.
        shown.window.becomeKey()
        await shown.update()
        let png = try #require(shown.render().png)
        try png.write(to: folder.appendingPathComponent("\(name).png", isDirectory: false))
    }

    private func write(_ name: String, _ rig: StemsSettingsRig, stems: Bool = true) async throws {
        for contrast in [ColorSchemeContrast.standard, .increased] {
            try await write("\(name)\(contrast == .increased ? "-increased-contrast" : "")",
                            SettingsPopoverContent(stems: stems ? rig.status : nil)
                                .environment(\.glassTheme, .homeRec(contrast: contrast))
                                .environmentObject(rig.recorder))
        }
        // Below the title bar, which is the window's own.
        if stems, rig.status.settings != .hidden {
            try await write("window-\(name)", StemsWindowController.section(rig.status, notNow: {}).padding(.top, 28))
        }
    }

    /// What is asked is asked in both places for the pictures, one after the
    /// other: only one asks at a time.
    @Test("Settings and the window, every state of stems", .enabled(if: outputPath != nil),
          arguments: StemsSettingsRig.Scene.allCases)
    func everyState(scene: StemsSettingsRig.Scene) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        try await write(scene.rawValue, rig)
        if scene == .consent {
            rig.status.chooseOn(in: .window)
            try await write("\(scene.rawValue)-asked-in-the-window", rig)
        }
    }

    @Test("The terms with a size in gigabytes, and with one that takes Not now to a row of its own",
          .enabled(if: outputPath != nil), arguments: [Int64(1_200_000_000), 999_900_000])
    func sizes(bytes: Int64) async throws {
        let rig = try await StemsSettingsRig(offering: StemsSettingsRig.entry(bytes: bytes))
        defer { rig.cleanUp() }
        rig.status.chooseOn(in: .settings)
        try await write("02-consent-\(bytes / 1_000_000)-MB", rig)
    }

    @Test("Settings and the window, the Off question", .enabled(if: outputPath != nil), arguments: [1, 12], StemsPlace.allCases)
    func offQuestion(waiting: Int, place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        try await rig.finishTakes(waiting)
        rig.status.chooseOff(in: place)
        try await write("16-off-question-\(waiting)\(place == .window ? "-asked-in-the-window" : "")", rig)
    }

    @Test("Settings with no stems", .enabled(if: outputPath != nil))
    func withoutStems() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        try await write("00-stems-dark", rig, stems: false)
    }
}

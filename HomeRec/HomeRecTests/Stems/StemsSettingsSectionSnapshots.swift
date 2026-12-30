//
//  StemsSettingsSectionSnapshots.swift
//  HomeRecTests
//
//  Renders Settings in every state stems can put it in, in both palettes, so
//  that someone can look at all of them. Nothing here compares images; see
//  `ReskinSnapshots` for why. There is no light set because the app has no light
//  palette.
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

    private func write(_ name: String, _ rig: StemsSettingsRig, stems: Bool = true) throws {
        let folder = URL(fileURLWithPath: try #require(Self.outputPath), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for contrast in [ColorSchemeContrast.standard, .increased] {
            let image = try HostedSettings(rig, stems: stems, contrast: contrast).image()
            let suffix = contrast == .increased ? "-increased-contrast" : ""
            let png = try #require(image.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("\(name)\(suffix).png", isDirectory: false))
        }
    }

    @Test("Settings, every state of stems", .enabled(if: outputPath != nil), arguments: StemsSettingsRig.Scene.allCases)
    func everyState(scene: StemsSettingsRig.Scene) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        try write(scene.rawValue, rig)
    }

    @Test("Settings, the Off question", .enabled(if: outputPath != nil), arguments: [1, 12])
    func offQuestion(waiting: Int) async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        try await rig.finishTakes(waiting)
        rig.status.chooseOff(in: .settings)
        try write("off-question-\(waiting)", rig)
    }

    @Test("Settings with no stems", .enabled(if: outputPath != nil))
    func withoutStems() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        try write("00-stems-dark", rig, stems: false)
    }
}

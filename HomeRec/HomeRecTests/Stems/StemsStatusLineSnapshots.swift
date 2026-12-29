//
//  StemsStatusLineSnapshots.swift
//  HomeRecTests
//
//  Photographs the line under Show in Finder in every state, on both surfaces,
//  at 2x, so that someone can look at all of them beside the approved design.
//  Nothing here asserts how a state looks; what must never change is checked in
//  `StemsStatusLineLayoutTests`. `ReskinSnapshots` says why that is split.
//
//  Opt-in, because it writes files:
//
//      TEST_RUNNER_HR_STEMS_LINE_SHOTS=/tmp/stems-line xcodebuild test \
//        -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
//        -destination 'platform=macOS' \
//        -only-testing:HomeRecTests/StemsStatusLineSnapshots
//
//  The `TEST_RUNNER_` prefix is required. xcodebuild hands the test host only
//  the variables that carry it, without it, and with a plain name every case
//  passes and writes nothing.
//

import AppKit
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsStatusLineSnapshots {
    private static var outputDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["HR_STEMS_LINE_SHOTS"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func write(_ name: String, _ surface: StemsSurface, _ rig: StemsStatusLineRig, stems: StemsStatusModel?,
                       contrast: ColorSchemeContrast = .standard, isPointedAt: Bool = false) async throws {
        guard let directory = Self.outputDirectory else { return }
        let shown = await UnseenSurface(surface, rig, stems: stems, contrast: contrast)
        defer { shown.close() }
        if isPointedAt { await shown.point(at: try #require(shown.line).center) }
        let suffix = contrast == .increased ? "-increased-contrast" : ""
        let file = directory.appendingPathComponent("\(surface.rawValue)/\(name)\(suffix).png", isDirectory: false)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try shown.render().png?.write(to: file)
    }

    private static let names: [(StemsLineCase, String)] = [
        (.waiting, "01-waiting"), (.making, "02-separating"), (.paused, "04-paused"), (.battery, "05-paused-battery"),
        (.lowPower, "06-paused-low-power"), (.failed, "07-failed"), (.noSpace, "08-no-space"),
        (.downloadFailed, "12-download-failed"), (.noConnection, "13-no-connection"),
        (.notEnoughSpace, "14-not-enough-space"), (.downloadNotAvailable, "15-download-not-available"),
    ]

    @Test("Every state of the line", arguments: StemsSurface.allCases)
    func states(_ surface: StemsSurface) async throws {
        guard Self.outputDirectory != nil else { return }
        for (target, name) in Self.names {
            let rig = try await StemsStatusLineRig()
            defer { rig.cleanUp() }
            try await rig.showTake(at: target)
            try await write(name, surface, rig, stems: rig.status)
            try await write(name, surface, rig, stems: rig.status, contrast: .increased)
            if target == .making { try await write("03-separating-hover", surface, rig, stems: rig.status, isPointedAt: true) }
            if target == .failed { try await write("07-failed-hover", surface, rig, stems: rig.status, isPointedAt: true) }
        }

        let long = try await StemsStatusLineRig(folder: "Rehearsals and demos, winter")
        defer { long.cleanUp() }
        try await long.showTake(StemsStatusLineRig.longFileName, at: .noSpace)
        try await write("10-long-name", surface, long, stems: long.status, isPointedAt: true)
    }

    /// With no line on show. Run on the commit before a change too, the ones
    /// without stems say whether the change touched the app as it ships.
    @Test("Every state without the line", arguments: StemsSurface.allCases)
    func withoutTheLine(_ surface: StemsSurface) async throws {
        guard Self.outputDirectory != nil else { return }
        for contrast in [ColorSchemeContrast.standard, .increased] {
            for (name, permission, install) in [
                ("ready", PermissionStatus.granted, InstallLocation.applications),
                ("permission-lost", .denied, .applications),
                ("install-notice", .granted, .elsewhere(URL(fileURLWithPath: "/Users/me/Downloads/Home Rec.app", isDirectory: true))),
            ] {
                let rig = try await StemsStatusLineRig(permission: permission, install: install)
                defer { rig.cleanUp() }
                try await write("no-stems-\(name)-no-recording", surface, rig, stems: nil, contrast: contrast)
                try await rig.showTake(at: .making)
                try await write("no-stems-\(name)", surface, rig, stems: nil, contrast: contrast)
                if name == "permission-lost" {
                    try await write("11-permission-lost", surface, rig, stems: rig.status, contrast: contrast)
                }
            }
            let rig = try await StemsStatusLineRig(folder: "Rehearsals and demos, winter")
            defer { rig.cleanUp() }
            try await rig.showTake(StemsStatusLineRig.longFileName)
            try await write("no-stems-long-name", surface, rig, stems: nil, contrast: contrast)
            await rig.recorder.startRecording()
            try await write("no-stems-recording", surface, rig, stems: nil, contrast: contrast)

            let done = try await StemsStatusLineRig()
            defer { done.cleanUp() }
            try await done.showTake()
            try await done.finishStems()
            try await write("09-done", surface, done, stems: done.status, contrast: contrast)
        }
    }
}

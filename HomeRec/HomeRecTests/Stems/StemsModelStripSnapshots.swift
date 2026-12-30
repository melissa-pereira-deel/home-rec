//
//  StemsModelStripSnapshots.swift
//  HomeRecTests
//
//  Photographs the strip about a model that can't be used in every state, on
//  both surfaces, at 2x, and five moments of each way it comes, changes and
//  goes. Nothing here asserts how it looks; what must never change is checked in
//  `StemsModelStripLayoutTests` and `StemsModelStripMotionTests`.
//
//  Opt-in, because it writes files:
//
//      TEST_RUNNER_HR_STEMS_STRIP_SHOTS=/tmp/stems-strip xcodebuild test \
//        -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
//        -destination 'platform=macOS' \
//        -only-testing:HomeRecTests/StemsModelStripSnapshots
//
//  `StemsStatusLineSnapshots` says why the prefix is required.
//

import AppKit
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["HR_STEMS_STRIP_SHOTS"]?.isEmpty == false))
struct StemsModelStripSnapshots {

    private func write(_ picture: RenderedSurface, _ name: String, _ surface: StemsSurface) throws {
        let path = try #require(ProcessInfo.processInfo.environment["HR_STEMS_STRIP_SHOTS"])
        let folder = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(surface.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try picture.png?.write(to: folder.appendingPathComponent("\(name).png", isDirectory: false))
    }

    private func write(_ name: String, _ surface: StemsSurface, _ rig: StemsStatusLineRig,
                       contrast: ColorSchemeContrast = .standard, isPointedAt: Bool = false) async throws {
        let shown = await UnseenSurface(surface, rig, stems: rig.status, contrast: contrast)
        defer { shown.close() }
        if isPointedAt { await shown.point(at: try #require(shown.stripButton).center) }
        try write(shown.render(), name + (contrast == .increased ? "-increased-contrast" : ""), surface)
    }

    @Test("Every state", arguments: StemsSurface.allCases)
    func states(_ surface: StemsSurface) async throws {
        for (index, target) in StemsStripCase.allCases.enumerated() {
            let rig = try await StemsStatusLineRig()
            defer { rig.cleanUp() }
            try await rig.showTake()
            try await rig.showStrip(target)
            let name = "\(index + 1)-\(target.rawValue)"
            try await write(name, surface, rig)
            try await write(name, surface, rig, contrast: .increased)
            if target == .failed { try await write("\(name)-hover", surface, rig, isPointedAt: true) }
        }
    }

    @Test("Beside the longest names, with no recording, and with the installation notice", arguments: StemsSurface.allCases)
    func company(_ surface: StemsSurface) async throws {
        let long = try await StemsStatusLineRig(folder: "Rehearsals and demos, winter 2026, second studio")
        defer { long.cleanUp() }
        try await long.showTake(StemsStatusLineRig.longFileName, at: .noSpace)
        try await long.failSetup(.offline)
        try await write("9-longest", surface, long)

        let empty = try await StemsStatusLineRig()
        defer { empty.cleanUp() }
        try await write("10-no-recording-no-strip", surface, empty)
        try await empty.failSetup(.offline)
        try await write("10-no-recording", surface, empty)

        let elsewhere = try await StemsStatusLineRig(
            install: .elsewhere(URL(fileURLWithPath: "/Users/me/Downloads/Home Rec.app", isDirectory: true)))
        defer { elsewhere.cleanUp() }
        try await elsewhere.showTake()
        try await elsewhere.failSetup(.offline)
        try await write("11-installation-notice", surface, elsewhere)
    }

    /// Five moments from `change` on, about 45 ms apart. The number at the end
    /// is the time that a picture was really taken at.
    private func film(_ name: String, _ surface: StemsSurface, _ shown: UnseenSurface, _ change: () async throws -> Void) async throws {
        try await change()
        let clock = ContinuousClock(), start = clock.now
        var pictures: [(Duration, RenderedSurface)] = []
        for step in 0..<5 {
            try await Task.sleep(until: start + .milliseconds(45 * step), clock: clock)
            pictures.append((clock.now - start, shown.render()))
        }
        for (step, (time, picture)) in pictures.enumerated() {
            let milliseconds = Int(time / .milliseconds(1))
            try write(picture, "motion-\(name)-\(step + 1)-\(milliseconds)ms", surface)
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    @Test("Coming, changing and going", arguments: StemsSurface.allCases, [false, true])
    func motion(_ surface: StemsSurface, reduceMotion: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let shown = await UnseenSurface(surface, rig, stems: rig.status, reduceMotion: reduceMotion)
        defer { shown.close() }
        let suffix = reduceMotion ? "-reduce-motion" : ""
        // As high as with the strip, which AppKit takes some time for in the app.
        try await film("a-comes\(suffix)", surface, shown) {
            try await rig.failSetup(.offline)
            shown.window.setContentSize(shown.hosting.fittingSize)
        }
        try await film("b-tries-again\(suffix)", surface, shown) { rig.status.runStripAction() }
        try await film("c-goes\(suffix)", surface, shown) { rig.turnOff() }
    }
}

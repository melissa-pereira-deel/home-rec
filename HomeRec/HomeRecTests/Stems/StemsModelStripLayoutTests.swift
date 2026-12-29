//
//  StemsModelStripLayoutTests.swift
//  HomeRecTests
//
//  What the strip about the model must leave alone: the window's size, every
//  other thing on both surfaces, the bodies of the views it is in, and the whole
//  surface where there is no strip.
//

import AppKit
import Combine
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsModelStripLayoutTests {

    enum Content: String, CaseIterable, Sendable { case noRecording, usual, longest, unavailableFolder }

    private func rig(_ content: Content) async throws -> StemsStatusLineRig {
        let rig = try await StemsStatusLineRig(
            folder: content == .longest ? "Rehearsals and demos, winter 2026, second studio" : "Desktop",
            isFolderUnavailable: content == .unavailableFolder)
        switch content {
        case .noRecording: break
        case .usual, .unavailableFolder: try await rig.showTake()
        case .longest:
            // The line that is longest, on a failure of the recording's own.
            try await rig.showTake(StemsStatusLineRig.longFileName, at: .noSpace)
        }
        return rig
    }

    /// Everything that is on show but the strip.
    private func others(_ shown: UnseenSurface) -> [String] {
        let strip = [shown.strip?.frame, shown.stripButton?.frame].compactMap { $0 }
        return shown.elements.filter { $0.label != nil && !strip.contains($0.frame) }
            .map { "\($0.role ?? "") \($0.label ?? ""): \($0.frame)" }
    }

    private static func height(_ surface: StemsSurface) -> CGFloat { surface == .window ? 36 : 40 }

    // MARK: - Nothing moves

    @Test("The strip comes, changes and goes, and nothing else moves by a pixel",
          arguments: StemsSurface.allCases, Content.allCases)
    func nothingElseMoves(_ surface: StemsSurface, _ content: Content) async throws {
        let rig = try await rig(content)
        defer { rig.cleanUp() }
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        // The setup fails with the recording waiting, so the line stays as it is.
        let size = shown.hosting.fittingSize, frames = others(shown), before = shown.render()
        #expect(shown.strip == nil && !frames.isEmpty)
        if surface == .window { #expect(size == CGSize(width: 450, height: 450)) }

        var said: [String] = []
        func check() async throws {
            await shown.update()
            // In the window it slides in.
            await waitUntil("the strip to arrive") { shown.strip.map { $0.frame.maxY <= shown.hosting.bounds.height } ?? false }
            let strip = try #require(shown.strip)
            said.append(strip.label ?? "")
            let grown = surface == .window ? size : CGSize(width: size.width, height: size.height + 40)
            #expect(shown.hosting.fittingSize == grown)
            #expect(others(shown) == frames)
            let picture = shown.render()
            let top = grown.height - Self.height(surface)
            #expect(picture.isSame(as: before, above: top), "\(said.last ?? "") moved something")
            // From edge to edge, and up to the very bottom.
            #expect(strip.frame.minY >= top && strip.frame.maxY <= grown.height)
            let button = shown.stripButton?.frame
            #expect(button.map { $0.minY >= top && $0.minX >= strip.frame.maxX } ?? true)
            if surface == .window {
                for corner in [CGRect(x: 0, y: top, width: 2, height: 36), CGRect(x: 448, y: top, width: 2, height: 36)] {
                    #expect(picture.part(corner) != before.part(corner))
                }
            }
        }
        try await rig.failSetup(.noSpace(requiredBytes: 224_000_000))
        try await check()
        try await rig.downloadAgain(reaching: 0.341)
        try await check()
        try await rig.stayInSetup()
        try await check()
        #expect(Set(said).count == 3, "every state was meant to be on show: \(said)")

        rig.turnOff()
        await waitUntil("the strip to have gone") { shown.strip == nil }
        #expect(rig.status.strip == nil)
        #expect(shown.hosting.fittingSize == size, "a gap is left")
    }

    @Test("Nothing of the surface is under the strip, whatever is on show",
          arguments: StemsSurface.allCases, Content.allCases)
    func nothingIsUnderIt(_ surface: StemsSurface, _ content: Content) async throws {
        let rig = try await rig(content)
        defer { rig.cleanUp() }
        try await rig.failSetup(.offline)
        let shown = await UnseenSurface(surface, rig, stems: rig.status, contrast: .increased)
        defer { shown.close() }
        let strip = try #require(shown.strip).frame
        let top = shown.hosting.fittingSize.height - Self.height(surface)
        let own = [strip, try #require(shown.stripButton).frame]
        for element in shown.elements where element.label != nil && !own.contains(element.frame) {
            #expect(element.frame.maxY <= top, "\(element.label ?? "") goes under it")
        }
    }

    @Test("Every state's words fit in the strip, whole", arguments: StemsSurface.allCases, StemsStripCase.allCases)
    func wordsFit(_ surface: StemsSurface, _ target: StemsStripCase) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let empty = await UnseenSurface(surface, rig, stems: rig.status)
        defer { empty.close() }
        try await rig.showStrip(target)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        let strip = try #require(shown.strip).frame
        let size = shown.hosting.fittingSize
        #expect(size.width == (surface == .window ? 450 : 280), "the words made it wider")
        #expect(try #require(shown.element("Start recording")).frame == empty.element("Start recording")?.frame)
        #expect(strip.minY >= size.height - Self.height(surface) + 4 && strip.maxY <= size.height - 4)
        #expect(strip.minX >= 16 && (shown.stripButton?.frame.maxX ?? strip.maxX) <= size.width - 16)
        // One line in the window. In the popover the reason is on a second.
        #expect(strip.height < (surface == .window ? 18 : 32))
    }

    // MARK: - Where there is none

    @Test("With no strip there is nothing: the same picture as without a failure, and as without stems",
          arguments: StemsSurface.allCases, [ColorSchemeContrast.standard, .increased])
    func noStripNoTrace(_ surface: StemsSurface, _ contrast: ColorSchemeContrast) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        func picture(_ stems: StemsStatusModel?) async -> RenderedSurface {
            let shown = await UnseenSurface(surface, rig, stems: stems, contrast: contrast)
            defer { shown.close() }
            return shown.render()
        }
        let without = await picture(nil)
        #expect(await picture(rig.status).isSame(as: without))
        try await rig.failSetup(.offline)
        #expect(!(await picture(rig.status).isSame(as: without)), "the comparison sees no strip")
        #expect(await picture(nil).isSame(as: without))
        rig.status.chooseOff(in: .settings)
        #expect(await picture(rig.status).isSame(as: without))
    }

    /// AppKit animates the popover's height, and SwiftUI centres in it whatever
    /// is not as high.
    @Test("While the popover is on its way to its new height nothing in it moves", arguments: [0, 13, 40])
    func popoverOnItsWay(_ missing: CGFloat) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        try await rig.failSetup(.offline)
        let shown = HostedSettings(StemsSurface.popover.view(rig, stems: rig.status))
        func frames(height: CGFloat? = nil) -> [String: CGRect] {
            let labelled = shown.read(height: height).descendants.filter { !$0.label.isEmpty }
            return Dictionary(labelled.map { ($0.label, shown.position(of: $0)) }, uniquingKeysWith: { first, _ in first })
        }
        let full = frames()
        #expect(full["Start recording"] != nil && full[StemsModelStrip.failed(.noConnection).spokenLabel] != nil)
        #expect(frames(height: shown.size.height - missing) == full)
    }

    // MARK: - Redrawing

    @Test("A new percent redraws the strip, and not the recording UI it is in", arguments: StemsSurface.allCases)
    func percentRedrawsOnlyTheStrip(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        try await rig.showStrip(.downloading)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        let surfaceBodies = rig.recorder.surfaceBodies, controlsBodies = rig.recorder.controlsBodies
        let place = try #require(shown.strip).frame
        for percent in [40, 50, 60, 70] {
            rig.downloader.reach(Double(percent) / 100 + 0.001, of: StemsSettingsRig.entry)
            await shown.update()
            #expect(shown.strip?.value == "\(percent) percent")
            #expect(shown.strip?.frame == place)
        }
        #expect(rig.recorder.surfaceBodies == surfaceBodies)
        #expect(rig.recorder.controlsBodies == controlsBodies)
        rig.recorder.objectWillChange.send()
        await shown.update()
        #expect(rig.recorder.surfaceBodies > surfaceBodies)
    }
}

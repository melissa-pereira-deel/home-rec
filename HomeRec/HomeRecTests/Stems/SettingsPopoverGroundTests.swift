//
//  SettingsPopoverGroundTests.swift
//  HomeRecTests
//
//  Without stems the Settings popover is laid out as it was before there were
//  any: its content on a plain background. Only the stems panel changes height
//  while the popover is open, and needs `heldToTop`.
//

import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct SettingsPopoverGroundTests {

    /// Where everything is, and the size asked for, at the popover's own height
    /// and in one that has yet to shrink, where the two layouts differ.
    private func layout(_ view: some View, _ rig: StemsSettingsRig, extraHeight: CGFloat) -> (size: CGSize, frames: [String]) {
        let shown = HostedSettings(AnyView(view.homeRecTheme().environmentObject(rig.recorder)))
        let read = shown.read(height: shown.size.height + extraHeight)
        return (shown.size, read.descendants.map { "\($0.label): \(shown.position(of: $0))" })
    }

    @Test("Without stems the popover has the size and the places of a plain background, and with them those of heldToTop",
          arguments: [false, true], [CGFloat(0), 40])
    func ground(hasStems: Bool, extraHeight: CGFloat) async throws {
        let rig = try await StemsSettingsRig.showing(.off)
        defer { rig.cleanUp() }
        let stems = hasStems ? rig.status : nil
        let content = SettingsPopoverContent(stems: stems)
        let shown = layout(SettingsPopoverSurface(stems: stems), rig, extraHeight: extraHeight)
        let plain = layout(content.background(GlassWindowGround()), rig, extraHeight: extraHeight)
        let held = layout(content.heldToTop(over: GlassWindowGround()), rig, extraHeight: extraHeight)
        #expect(!shown.frames.isEmpty)
        #expect(shown == (hasStems ? held : plain))
        #expect((plain.frames == held.frames) == (extraHeight == 0), "the comparison can't tell the two apart")
    }
}

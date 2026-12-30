//
//  StemsSettingsSectionPopoverTests.swift
//  HomeRecTests
//
//  The gear and the popover it opens, which only a window on screen can have.
//  What only this can show: that every way of closing it ends the question it
//  asks, and that the popover follows its content without the panel moving. And
//  that the menu bar popover holds still as the line under a recording, or the
//  strip about a model that didn't download, comes and goes.
//
//  Opt-in, because a test host shows no window (`TestHostLaunchTests`). Both
//  windows here are transparent and let clicks through, so there is nothing to
//  see:
//
//      TEST_RUNNER_HR_STEMS_SETTINGS_POPOVER=1 xcodebuild test … \
//        -only-testing:HomeRecTests/StemsSettingsSectionPopoverTests
//

import AppKit
import Combine
import SwiftUI
import Testing
@testable import HomeRec

/// The gear in a window, and whatever it opens.
@MainActor
final class LivePopover {
    private struct Face: View {
        let stems: StemsStatusModel?
        @ObservedObject var switches: Switches

        var body: some View {
            ZStack {
                if switches.showsGear { SettingsPopover(stems: stems) }
            }
            .frame(width: 300, height: 300, alignment: .top)
        }
    }

    final class Switches: ObservableObject { @Published var showsGear = true }

    let switches = Switches()
    private let window: NSWindow
    private let hosting: NSHostingView<AnyView>
    private(set) var popover: NSPopover?
    private var observers: [any NSObjectProtocol] = []

    init(_ rig: StemsSettingsRig, stems: Bool = true) {
        hosting = NSHostingView(rootView: AnyView(
            Face(stems: stems ? rig.status : nil, switches: switches).environmentObject(rig.recorder)))
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 300),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = hosting
        for name in [NSPopover.willShowNotification, NSPopover.didShowNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let shown = note.object as? NSPopover
                MainActor.assumeIsolated {
                    self?.popover = shown
                    self?.hidePopover()
                }
            })
        }
        window.center()
        window.orderFrontRegardless()
    }

    private func hidePopover() {
        popover?.contentViewController?.view.window?.alphaValue = 0
        popover?.contentViewController?.view.window?.ignoresMouseEvents = true
    }

    func tearDown() {
        popover?.close()
        window.close()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func buttons(in view: NSView) async -> [SpokenElement] {
        SpokenElement.wakeSwiftUI
        _ = SpokenElement(view)
        await settle()
        return SpokenElement(view).descendants.filter(\.isButton)
    }

    func pressGear() async throws {
        try #require(await buttons(in: hosting).first { $0.label == "Settings" }).press()
    }

    func open() async throws {
        try await pressGear()
        await waitUntil("the popover") { popover?.isShown == true && content != nil }
        if let content { _ = await buttons(in: content) }
    }

    var content: NSView? { popover?.contentViewController?.view }

    /// The Stems panel's top left corner on screen.
    var panelCorner: CGPoint? {
        guard let content else { return nil }
        return SpokenElement(content).descendants.first { $0.role == .group && $0.label == StemsCopy.spokenLabel }
            .map { CGPoint(x: $0.frame.minX, y: $0.frame.maxY) }
    }
}

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["HR_STEMS_SETTINGS_POPOVER"] == "1"))
struct StemsSettingsSectionPopoverTests {

    enum Closing: String, CaseIterable, Sendable {
        case gear, clickOutside, takeBegins
    }

    @Test("However the popover closes, consent closes with it", arguments: Closing.allCases)
    func closingClosesConsent(_ closing: Closing) async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        let live = LivePopover(rig)
        defer { live.tearDown() }
        try await live.open()
        rig.status.chooseOn(in: .settings)
        #expect(rig.status.entryAskedAbout(in: .settings) != nil)

        switch closing {
        case .gear: try await live.pressGear()
        // What AppKit calls for a click outside and for Escape.
        case .clickOutside: live.popover?.performClose(nil)
        case .takeBegins: live.switches.showsGear = false
        }
        await waitUntil("consent to close") { rig.status.step == nil }
        await waitUntil("the popover to close") { live.popover?.isShown != true }
    }

    @Test("The popover follows its content, and the panel's top stays where it is on screen")
    func followsItsContent() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        let live = LivePopover(rig)
        defer { live.tearDown() }
        try await live.open()
        // Until it has stopped arriving.
        try await Task.sleep(for: .milliseconds(600))
        let start = try #require(live.panelCorner)
        let height = try #require(live.content?.window?.frame.height)
        var moved: [CGFloat] = []

        func watch(_ change: () async throws -> Void) async throws -> CGFloat {
            try await change()
            // Real time, because it is AppKit's own animation that is watched.
            for _ in 0..<60 {
                if let now = live.panelCorner { moved.append(max(abs(now.x - start.x), abs(now.y - start.y))) }
                try await Task.sleep(for: .milliseconds(10))
            }
            return try #require(live.content?.window?.frame.height)
        }

        let consent = try await watch { rig.status.chooseOn(in: .settings) }
        #expect(consent > height + 60)
        let downloading = try await watch { rig.status.confirmDownload() }
        // Without Set up… and the 10 points above it.
        #expect(downloading == height - 38)
        let off = try await watch { rig.status.chooseOff(in: .settings) }
        #expect(off == height)
        #expect((moved.max() ?? .infinity) < 1)
    }

    /// Built as `MenuBarController` builds it, which can't be made in a test:
    /// it puts an icon in the menu bar.
    @Test("The menu bar popover stays where it is when the stems line and the strip come and go")
    func menuBarPopoverHoldsStill() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: .making)
        let anchor = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 40, height: 24),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        anchor.isReleasedWhenClosed = false
        anchor.alphaValue = 0
        anchor.ignoresMouseEvents = true
        if let screen = NSScreen.main {
            anchor.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY - 24))
        }
        anchor.orderFrontRegardless()
        let popover = NSPopover()
        rig.status.follow(popover)
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPopoverView(stems: rig.status).environmentObject(rig.recorder as RecorderViewModel))
        popover.contentSize = NSSize(width: 280, height: 240)
        defer { popover.close(); anchor.close() }
        let view = try #require(anchor.contentView)
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        let content = try #require(popover.contentViewController?.view)
        content.window?.alphaValue = 0
        content.window?.ignoresMouseEvents = true
        SpokenElement.wakeSwiftUI
        _ = SpokenElement(content)
        try await Task.sleep(for: .milliseconds(600))

        func top(_ label: String) -> CGFloat? {
            SpokenElement(content).descendants.first { $0.isButton && $0.label == label }?.frame.maxY
        }
        let start = try #require(top("Start recording"))
        let height = try #require(content.window?.frame.height)
        var moved: [CGFloat] = []
        func watch(_ change: () async throws -> Void) async throws -> CGFloat {
            try await change()
            for step in 0..<60 {
                if let now = top("Start recording") { moved.append(abs(now - start)) }
                // What has gone gives its height back after a while.
                if step == 20 { rig.stripClock.advance(by: 1) }
                try await Task.sleep(for: .milliseconds(10))
            }
            return try #require(content.window?.frame.height)
        }

        let gone = try await watch {
            await rig.finish(try #require(rig.queue.currentAttempt), with: .done(folder: rig.harness.saveDirectory))
        }
        #expect(gone < height, "the line went and the popover did not shrink")
        let back = try await watch { try await rig.showTake("recording_2026-12-26_11-00-00.wav", at: .making) }
        #expect(back == height)
        let withStrip = try await watch { try await rig.failSetup(.offline) }
        // The line gives way to it.
        #expect(withStrip == gone + 40)
        let tryingAgain = try await watch { rig.status.runStripAction() }
        #expect(tryingAgain == gone + 40)
        // The job goes with the choice, and its line with it.
        let off = try await watch { rig.turnOff() }
        #expect(off == gone)
        #expect((moved.max() ?? .infinity) < 1)
    }
}

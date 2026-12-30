//
//  StemsStatusLineLayoutTests.swift
//  HomeRecTests
//
//  What the line must leave alone: every pixel above it, the whole surface when
//  there is no line, the popover's fit around its content, and the bodies of
//  the views it is in.
//

import AppKit
import Combine
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsStatusLineLayoutTests {

    // MARK: - Pixels

    private enum Setting: CaseIterable { case ready, installNotice, longNames }

    @Test("Nothing above the line moves by a pixel, whatever the line says and when it goes",
          arguments: StemsSurface.allCases, Setting.allCases)
    private func nothingAboveMoves(_ surface: StemsSurface, _ setting: Setting) async throws {
        let rig = try await StemsStatusLineRig(
            folder: setting == .longNames ? "Rehearsals and demos, winter" : "Desktop",
            install: setting == .installNotice
                ? .elsewhere(URL(fileURLWithPath: "/Users/me/Downloads/Home Rec.app", isDirectory: true)) : .applications
        )
        defer { rig.cleanUp() }
        let name = setting == .longNames ? StemsStatusLineRig.longFileName : StemsStatusLineRig.fileName
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }

        // The same surface all the way through, as in the app.
        rig.recorder.lastRecordingURL = rig.harness.saveDirectory.appendingPathComponent(name, isDirectory: false)
        await shown.update()
        #expect(shown.line == nil)
        let without = shown.render()
        let bottom = try #require(shown.showInFinder).frame.maxY

        try await rig.showTake(name)
        let attempt = try rig.begin()
        var lines: [String] = []
        func check(_ what: String) async throws {
            await shown.update()
            lines.append(try #require(shown.line?.value))
            #expect(shown.render().isSame(as: without, above: bottom), "\(what) moved something")
            #expect(!shown.render().isSame(as: without), "nothing was drawn for \(what)")
        }
        try await check("the first percent")
        rig.queue.reportProgress(0.34, for: attempt)
        try await check("34%")
        for reason in [StemsPauseReason.battery, .lowPowerMode, .thermal] {
            rig.queue.setPauseReasons([reason])
            try await check("\(reason)")
        }
        rig.queue.setPauseReasons([])
        await rig.finish(attempt, with: .failed(.insufficientSpace(requiredBytes: 1_200_000_000)))
        try await check("no space")
        rig.status.tryStemsAgain()
        if surface == .popover { await rig.letPopoverShrink() }
        await shown.update()
        #expect(shown.render().isSame(as: without), "it only waits, and there is a line")
        #expect(Set(lines).count == 6, "every state was meant to be on show: \(lines)")

        try await rig.finishStems()
        await shown.update()
        #expect(shown.render().isSame(as: without), "the line left something behind")
    }

    @Test("Without stems, with nothing to say and once finished, the surface is the same picture",
          arguments: StemsSurface.allCases, [ColorSchemeContrast.standard, .increased])
    func sameWithoutALine(_ surface: StemsSurface, _ contrast: ColorSchemeContrast) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        func picture(_ stems: StemsStatusModel?) async -> RenderedSurface {
            let shown = await UnseenSurface(surface, rig, stems: stems, contrast: contrast)
            defer { shown.close() }
            return shown.render()
        }
        #expect(await picture(rig.status).isSame(as: picture(nil)), "with no recording")
        try await rig.showTake()
        let withoutStems = await picture(nil)
        #expect(await picture(rig.status).isSame(as: withoutStems), "waiting")
        let attempt = try rig.begin()
        await settle()
        #expect(!(await picture(rig.status).isSame(as: withoutStems)), "the comparison sees no line")
        await rig.finish(attempt, with: .done(folder: rig.harness.saveDirectory))
        #expect(await picture(rig.status).isSame(as: withoutStems))
    }

    @Test("Without recording permission the permission buttons are where they are without stems",
          arguments: StemsSurface.allCases)
    func permissionButtonsStay(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig(permission: .denied)
        defer { rig.cleanUp() }
        try await rig.showTake(at: .failed)
        let with = await UnseenSurface(surface, rig, stems: rig.status)
        defer { with.close() }
        let without = await UnseenSurface(surface, rig, stems: nil)
        defer { without.close() }
        #expect(with.element("Allow access") != nil)
        #expect(with.render().isSame(as: without.render()))
    }

    @Test("A new percent never shifts the words", arguments: StemsSurface.allCases)
    func percentsAreOfOneWidth(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let attempt = try rig.begin()
        rig.queue.reportProgress(0.111, for: attempt)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        let eleven = try #require(shown.line).frame
        let picture = shown.render()
        rig.queue.reportProgress(0.448, for: attempt)
        await shown.update()
        #expect(try #require(shown.line).frame == eleven)
        #expect(!shown.render().isSame(as: picture))
    }

    // MARK: - The popover's size

    /// The menu-bar controller itself can't be built here: it adds an icon to
    /// the menu bar. This fills a window the way it fills its popover, content
    /// replaced when stems connect included. Both take their size from the
    /// hosting controller's view.
    @Test("The popover grows by the line and shrinks back, and nothing is cut off", arguments: [false, true])
    func popoverFollowsItsContent(hasLongNames: Bool) async throws {
        let rig = try await StemsStatusLineRig(folder: hasLongNames ? "Rehearsals and demos, winter" : "Desktop")
        defer { rig.cleanUp() }
        let window = UnseenWindow(contentRect: CGRect(x: 0, y: 0, width: 280, height: 240),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func fill(_ stems: StemsStatusModel?) {
            window.contentViewController = NSHostingController(rootView: StemsSurface.popover.view(rig, stems: stems))
            window.setContentSize(NSSize(width: 280, height: 240))
        }
        func size() async -> CGSize {
            for _ in 0..<3 {
                await settle()
                window.layoutIfNeeded()
            }
            let view = window.contentViewController?.view
            #expect(view?.frame.size == view?.fittingSize, "cut off, or with a gap")
            return window.frame.size
        }

        fill(nil)
        let empty = await size()
        fill(rig.status)
        // The window stands in for an open popover.
        let popover = NSPopover()
        rig.status.follow(popover)
        NotificationCenter.default.post(name: NSPopover.didShowNotification, object: popover)
        #expect(await size() == empty)

        try await rig.showTake(hasLongNames ? StemsStatusLineRig.longFileName : StemsStatusLineRig.fileName)
        let waiting = await size()
        #expect(waiting.height > empty.height)
        let attempt = try rig.begin()
        let withLine = await size()
        #expect(withLine == CGSize(width: 280, height: waiting.height + 32), "the line and the gap above it")
        rig.queue.setPauseReasons([.lowPowerMode])
        #expect(await size() == withLine, "the longest line made it wider or taller")
        rig.queue.setPauseReasons([])
        await rig.finish(attempt, with: .failed(.engine))
        #expect(await size() == withLine)

        rig.status.cancelStems()
        #expect(await size() == withLine, "it gives the height back at once")
        await rig.letPopoverShrink()
        #expect(await size() == waiting)
    }

    /// AppKit animates the popover's height, and SwiftUI centres in it whatever
    /// is not as high.
    @Test("As the line first comes, with a percent, nothing moves while the popover grows", arguments: [0, 13, 32])
    func popoverOnItsWay(_ missing: CGFloat) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let shown = HostedSettings(StemsSurface.popover.view(rig, stems: rig.status))
        func frames(height: CGFloat? = nil) -> [String: CGRect] {
            let labelled = shown.read(height: height).descendants.filter { !$0.label.isEmpty && $0.label != "Stems" }
            return Dictionary(labelled.map { ($0.label, shown.position(of: $0)) }, uniquingKeysWith: { first, _ in first })
        }
        let waiting = frames(), height = shown.size.height
        #expect(waiting["Start recording"] != nil && waiting["Show in Finder"] != nil)
        _ = try rig.begin()
        await settle()
        #expect(frames() == waiting)
        #expect(shown.size.height == height + 32)
        #expect(frames(height: height + 32 - missing) == waiting)
    }

    @Test("The whole line fits both surfaces, the ✕ included",
          arguments: StemsSurface.allCases, StemsLineCase.allCases)
    func fits(_ surface: StemsSurface, _ target: StemsLineCase) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(at: target)
        let shown = await UnseenSurface(surface, rig, stems: rig.status, contrast: .increased)
        defer { shown.close() }
        let line = try #require(shown.line).frame
        await shown.point(at: CGPoint(x: line.midX, y: line.midY))
        let cancel = try #require(shown.cancelButton).frame
        let bounds = CGRect(origin: .zero, size: shown.hosting.fittingSize).insetBy(dx: 16, dy: 16)
        #expect(bounds.contains(line.union(cancel)))
        // Lettering that did not fit would end in an ellipsis, narrower than
        // the text is by itself.
        let font = try #require(NSFont(name: "Archivo", size: surface == .popover ? 10.5 : 11.5))
        let natural = (target.line.text as NSString).size(withAttributes: [.font: font]).width
        let end = shown.tryAgainButton?.frame.minX ?? cancel.minX
        #expect(end - line.minX - 28 >= natural - 1)
        // Centred like the filename, with or without the ✕.
        #expect(abs((line.minX + cancel.maxX) / 2 - shown.hosting.fittingSize.width / 2) < 0.6)
    }

    // MARK: - Redrawing

    @Test("A new percent redraws the line, and not the recording UI it is in", arguments: StemsSurface.allCases)
    func percentRedrawsOnlyTheLine(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let attempt = try rig.begin()
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        let surfaceBodies = rig.recorder.surfaceBodies, controlsBodies = rig.recorder.controlsBodies

        for percent in [10, 20, 30, 40, 50] {
            rig.queue.reportProgress(Double(percent) / 100 + 0.001, for: attempt)
            await shown.update()
            #expect(shown.line?.value == "\(percent) percent")
        }
        #expect(rig.recorder.surfaceBodies == surfaceBodies)
        #expect(rig.recorder.controlsBodies == controlsBodies)

        // What was counted does go up when those bodies run.
        rig.recorder.objectWillChange.send()
        await shown.update()
        #expect(rig.recorder.surfaceBodies > surfaceBodies)
        #expect(rig.recorder.controlsBodies > controlsBodies)
    }
}

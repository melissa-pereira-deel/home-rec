//
//  StemsWindowControllerTests.swift
//  HomeRecTests
//
//  The small Stems window: that there is one, how it closes, where it opens
//  and how it grows.
//
//  The window is the real one, and nobody sees it. It asks the window server
//  for nothing until it is first put on screen, and `StemsWindowRig.close()`
//  checks after every test that it never did.
//

import AppKit
import Combine
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsWindowControllerTests {

    /// A display with a 25 pt menu bar and no Dock.
    private static let first = display(CGRect(x: 0, y: 0, width: 1000, height: 800))
    /// Left of the first one, and lower.
    private static let second = display(CGRect(x: -1200, y: -300, width: 1200, height: 900))

    private static func display(_ frame: CGRect, dock: CGFloat = 0) -> StemsWindowPlace.Display {
        .init(frame: frame, visibleFrame: CGRect(x: frame.minX, y: frame.minY + dock,
                                                 width: frame.width, height: frame.height - 25 - dock))
    }

    /// In the menu bar of `display`, `x` from its left edge.
    private static func icon(at x: CGFloat, on display: StemsWindowPlace.Display) -> CGRect {
        CGRect(x: display.frame.minX + x, y: display.frame.maxY - 25, width: 30, height: 25)
    }

    private static let panelSwitch = "Split new recordings into stems"

    // MARK: - One window

    @Test("There is no window until it is asked for, and then the same one, however often it opens")
    func oneWindow() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        let controller = rig.controller
        #expect(controller.window == nil && !controller.isOpen)

        controller.show()
        let window = try #require(controller.window)
        #expect(controller.isOpen)
        controller.show()
        #expect(rig.broughtForward == [window, window])
        controller.close()
        #expect(!controller.isOpen)

        // The second time by its own button, as a user would.
        rig.status.chooseOn(in: .window)
        controller.show()
        #expect(controller.isOpen && controller.window === window)
        #expect(rig.broughtForward.count == 3)
        window.performClose(nil)
        #expect(!controller.isOpen && rig.status.step == nil)
    }

    @Test("A normal dark window, titled for VoiceOver only, that comes to the Space in use")
    func whatItIs() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.controller.show()
        let window = try #require(rig.controller.window)
        #expect(window.styleMask == [.titled, .closable, .fullSizeContentView])
        #expect(!(window is NSPanel) && window.level == .normal && !window.hidesOnDeactivate)
        #expect(window.canBecomeKey, "it could not take the keyboard")
        #expect(window.title == "Stems" && window.titleVisibility == .hidden)
        #expect(window.collectionBehavior.contains(.moveToActiveSpace))
        #expect(window.appearance?.name == .darkAqua)
    }

    @Test("Without Stems there is no controller, and with it one, for as long as Stems is the same")
    func madeOnlyForStems() async throws {
        let rig = try await StemsWindowRig(), other = try await StemsWindowRig()
        defer { rig.close(); other.close() }
        func reusing(_ current: StemsWindowController?, _ stems: StemsStatusModel?) -> StemsWindowController? {
            .reusing(current, for: stems) { StemsWindowPlace(icon: nil, displays: [], pointer: .zero) }
        }
        #expect(reusing(nil, nil) == nil)
        let made = try #require(reusing(nil, rig.status))
        #expect(made.window == nil, "made before it was shown")
        #expect(reusing(made, rig.status) === made)

        rig.controller.show()
        #expect(reusing(rig.controller, other.status)?.stems === other.status)
        #expect(!rig.controller.isOpen, "a window was left open that nothing can reach")
    }

    @Test("Where this Mac can't split stems nothing opens, and an open window closes")
    func hidden() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.controller.show()
        _ = try rig.controls()
        rig.canSplitStems = false
        rig.status.refresh()
        #expect(rig.status.settings == .hidden)
        await waitUntil("the window to close") { !rig.controller.isOpen }
        rig.controller.show()
        #expect(!rig.controller.isOpen && rig.broughtForward.count == 1)
    }

    // MARK: - Closing

    enum Closing: CaseIterable, Sendable { case closeButton, commandW, escape, notNow, code }

    @Test("Every way of closing ends the question once, and answers nothing", arguments: Closing.allCases)
    func closing(_ closing: Closing) async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.status.chooseOn(in: .window)
        rig.controller.show()
        let window = try #require(rig.controller.window)
        #expect(rig.status.step?.place == .window)

        switch closing {
        case .closeButton: try #require(window.standardWindowButton(.closeButton)).performClick(nil)
        case .commandW:
            let command = try #require(Self.closeCommand(in: NSApp.mainMenu), "the app has no ⌘W")
            // What the menu sends to the window with the keyboard.
            #expect(window.tryToPerform(try #require(command.action), with: command))
        case .escape: window.sendEvent(try Self.escape(in: window))
        case .notNow: try rig.press("Not now")
        case .code: rig.controller.close()
        }
        #expect(!rig.controller.isOpen)
        #expect(rig.closes == 1)
        #expect(rig.status.step == nil)
        #expect(rig.status.settings == .off)
        #expect(rig.preferenceWrites.isEmpty && rig.settings.downloader.started == 0)

        // Closed is closed: a question asked since is not this window's to end.
        rig.status.chooseOn(in: .window)
        rig.controller.close()
        #expect(rig.closes == 1)
        #expect(rig.status.step?.place == .window)
    }

    private static func closeCommand(in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.keyEquivalent == "w", item.keyEquivalentModifierMask == .command { return item }
            if let found = closeCommand(in: item.submenu) { return found }
        }
        return nil
    }

    private static func escape(in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
    }

    @Test("No choice closes it: not Set up…, not Download, not the switch, not an answer to Off")
    func choicesKeepItOpen() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.controller.show()
        try rig.press("Set up…")
        #expect(rig.status.step?.place == .window && rig.controller.isOpen)
        try rig.press(StemsSettingsRig.download)
        #expect(rig.status.step == nil && rig.status.settings.isDownloading)
        await settle()
        #expect(rig.controller.isOpen, "the end of the question closed the window")
        try await rig.finishTake()
        try rig.press(Self.panelSwitch)
        #expect(rig.status.step?.kind == .offQuestion)
        try rig.press("Keep on")
        await settle()
        #expect(rig.controller.isOpen && rig.status.step == nil)
        try rig.press(Self.panelSwitch)
        try rig.press("Turn off")
        #expect(rig.status.settings == .off)
        await settle()
        #expect(rig.controller.isOpen && rig.closes == 0)
    }

    @Test("Reading the terms leaves it open, and its next close is the user's")
    func readingTheTerms() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.status.chooseOn(in: .window)
        rig.controller.show()
        rig.status.openTerms()
        await settle()
        #expect(rig.controller.isOpen && rig.status.step?.place == .window)
        rig.controller.close()
        #expect(rig.status.step == nil)
    }

    @Test("Closing it leaves a question that Settings asks")
    func otherPlace() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.controller.show()
        rig.status.chooseOn(in: .settings)
        rig.controller.close()
        #expect(rig.status.step?.place == .settings)
    }

    // MARK: - What it shows

    @Test("Opened again, it shows what is asked now and nothing of the last visit")
    func startsAfresh() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.status.chooseOn(in: .window)
        rig.controller.show()
        #expect(try rig.buttons().contains(StemsSettingsRig.download))
        let last = try #require(rig.controller.window?.contentViewController)
        rig.controller.close()
        rig.controller.show()
        #expect(rig.controller.window?.contentViewController !== last)
        #expect(try rig.buttons() == ["Set up…"])
    }

    @Test("Closed, it lets its content go, a turn later; opened again at once, it keeps the new one")
    func dropsItsContent() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.controller.show()
        let window = try #require(rig.controller.window)
        _ = try rig.controls()
        weak var first: NSViewController?
        first = window.contentViewController
        rig.controller.close()
        #expect(window.contentViewController != nil, "taken away under the button that closed it")
        await waitUntil("the content to go") { window.contentViewController == nil && first == nil }

        rig.controller.show()
        rig.controller.close()
        rig.controller.show()
        let new = try #require(window.contentViewController)
        await settle()
        #expect(window.contentViewController === new)
        #expect(try rig.buttons() == ["Set up…"])
    }

    @Test("It follows its content's height, and its top edge and width stay")
    func growsDownwards() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.controller.show()
        let window = try #require(rig.controller.window)
        _ = try rig.controls()
        let small = window.frame
        #expect(small.width == 280 && small.height > 40)

        rig.status.chooseOn(in: .window)
        await waitUntil("the window to grow") {
            window.layoutIfNeeded()
            return window.frame.height > small.height + 50
        }
        #expect(window.frame.maxY == small.maxY && window.frame.minX == small.minX)
        #expect(window.frame.width == small.width)

        rig.status.dismissStep(in: .window)
        await waitUntil("the window to shrink") {
            window.layoutIfNeeded()
            return window.frame.height == small.height
        }
        #expect(window.frame == small)
    }

    @Test("When the file turns out to be gone it grows by one line, and its top edge and width stay")
    func growsForTheAdvice() async throws {
        let rig = try await StemsWindowRig(startingWith: .downloading)
        defer { rig.close() }
        rig.controller.show()
        let window = try #require(rig.controller.window)
        func onOff() throws -> CGRect? { try rig.controls().first(where: \.isSwitch)?.frame }
        let start = try #require(try onOff())
        let before = window.frame

        rig.settings.downloader.end(.failure(.withdrawn))
        await waitUntil("the failure") { rig.status.settings.isFailure }
        await waitUntil("the window to grow") {
            window.layoutIfNeeded()
            return window.frame.height > before.height
        }
        let after = try rig.controls()
        #expect(window.frame == CGRect(x: before.minX, y: before.minY - 16, width: before.width, height: before.height + 16))
        #expect(try onOff() == start)
        #expect(after.map(\.summary).last == "text Check for an update to Home Rec.")
        #expect(window.frame.contains(try #require(after.last).frame))
    }

    /// There should be 8 points between the title bar and the label's
    /// row, which is 28 points high.
    @Test("The label is 22 points under the title bar, and the window as high as that needs",
          arguments: [StemsSettingsRig.Scene.off, .on])
    func roomAboveTheLabel(scene: StemsSettingsRig.Scene) async throws {
        let rig = try await StemsWindowRig(startingWith: scene)
        defer { rig.close() }
        rig.place = StemsWindowPlace(icon: Self.icon(at: 485, on: Self.first), displays: [Self.first], pointer: .zero)
        rig.controller.show()
        let window = try #require(rig.controller.window)
        // The label, or the switch in the middle of the same row.
        let label = try #require(try rig.controls().first {
            $0.isSwitch || [$0.label, $0.value].contains(StemsCopy.panelLabel)
        })
        let content = window.contentLayoutRect
        #expect(abs(window.convertToScreen(content).maxY - label.frame.midY - 22) <= 0.5)
        // The row, the line, Set up… with its gap, and what is under it.
        let needed: CGFloat = 8 + 28 + 14 + (scene == .off ? 10 + 28 : 0) + 18
        #expect(abs(content.height - needed) <= 1, "\(content.height), not \(needed)")
        #expect(window.frame.maxY == 767)
    }

    // MARK: - Its place

    /// Where the window ends up, by its left edge, its top edge and its size.
    private func frame(_ size: CGSize, icon: CGRect?, on displays: [StemsWindowPlace.Display],
                       pointer: CGPoint = .zero) throws -> CGRect {
        let place = StemsWindowPlace(icon: icon, displays: displays, pointer: pointer)
        return CGRect(origin: try #require(place.origin(for: size)), size: size)
    }

    @Test("Under the icon, and inside the display at either edge", arguments: [
        (icon: 485, left: 375), (icon: 0, left: 8), (icon: 970, left: 742),
    ] as [(icon: CGFloat, left: CGFloat)])
    func place(icon: CGFloat, left: CGFloat) throws {
        let size = CGSize(width: 250, height: 200)
        let frame = try frame(size, icon: Self.icon(at: icon, on: Self.first), on: [Self.first, Self.second])
        #expect(frame.minX == left)
        #expect(frame.maxY == 767)
    }

    @Test("On the display that has the icon, wherever the pointer is", arguments: [
        (icon: 585, left: -725), (icon: 0, left: -1192), (icon: 1170, left: -258),
    ] as [(icon: CGFloat, left: CGFloat)])
    func placeOnTheSecondDisplay(icon: CGFloat, left: CGFloat) throws {
        let size = CGSize(width: 250, height: 200)
        let frame = try frame(size, icon: Self.icon(at: icon, on: Self.second), on: [Self.first, Self.second],
                              pointer: CGPoint(x: 500, y: 400))
        #expect(frame.minX == left)
        #expect(frame.maxY == 567)
        #expect(Self.second.visibleFrame.contains(frame))
    }

    /// An icon that AppKit has put where no display is counts as hidden too.
    @Test("With the icon hidden, in the middle of the display with the pointer", arguments: [
        (CGPoint(x: 500, y: 400), 0), (CGPoint(x: 999, y: 800), 0), (CGPoint(x: -600, y: -299), 1),
        // Pushed against the top edge, and nowhere.
        (CGPoint(x: -600, y: 600), 1), (CGPoint(x: 5000, y: 5000), 0),
    ], [nil, CGRect(x: 3000, y: 775, width: 30, height: 25)])
    func placeWithoutTheIcon(pointer: (CGPoint, Int), icon: CGRect?) throws {
        let displays = [Self.first, Self.second], area = displays[pointer.1].visibleFrame
        let frame = try frame(CGSize(width: 250, height: 200), icon: icon, on: displays, pointer: pointer.0)
        #expect(frame.midX == area.midX && frame.midY == area.midY)
    }

    @Test("A window taller than expected keeps off the bottom, and if it can't, its top stays inside")
    func placeOfATallWindow() throws {
        let display = Self.display(Self.first.frame, dock: 70), icon = Self.icon(at: 485, on: display)
        let fits = try frame(CGSize(width: 250, height: 689), icon: icon, on: [display])
        #expect(fits.maxY == 767 && fits.minY == 78)
        // An icon lower than the menu bar would leave it too little room.
        let low = try frame(CGSize(width: 250, height: 600), icon: icon.offsetBy(dx: 0, dy: -200), on: [display])
        #expect(low.minY == 78 && low.maxY == 678)
        for hidden in [icon, nil] {
            let tooTall = try frame(CGSize(width: 1200, height: 900), icon: hidden, on: [display])
            #expect(tooTall.maxY == 767 && tooTall.minX == 8, "the close button is out of reach")
        }
        #expect(StemsWindowPlace(icon: icon, displays: [], pointer: .zero).origin(for: .zero) == nil)
    }

    @Test("The icon counts as shown only in the menu bar and in sight", arguments: [
        (true, .visible, true), (true, [], false), (false, .visible, false), (false, [], false),
    ] as [(Bool, NSWindow.OcclusionState, Bool)])
    func shownIcon(isInMenuBar: Bool, occlusion: NSWindow.OcclusionState, isShown: Bool) {
        let icon = Self.icon(at: 485, on: Self.first)
        #expect(StemsWindowPlace.shownIcon(icon, isInMenuBar: isInMenuBar, occlusion: occlusion) == (isShown ? icon : nil))
        #expect(StemsWindowPlace.shownIcon(nil, isInMenuBar: isInMenuBar, occlusion: occlusion) == nil)
    }

    /// On displays with a 70 pt Dock, the second one straight below the first.
    @Test("An open window goes up just enough to end inside its display, and otherwise stays", arguments: [
        // Inside, also with its edge on the Dock's; then hanging below.
        (y: 300, height: 200, before: 200, to: 300), (y: 70, height: 200, before: 200, to: 70),
        (y: 50, height: 200, before: 200, to: 70), (y: -30, height: 300, before: 150, to: 70),
        // Grown on to the display below, where it now has most of its area.
        (y: -250, height: 400, before: 150, to: 70),
        // On the display below from the start.
        (y: -500, height: 200, before: 200, to: -500), (y: -800, height: 200, before: 150, to: -730),
        // Too tall: no higher than the menu bar.
        (y: -100, height: 800, before: 200, to: -25),
        // Dragged under the menu bar, and on no display.
        (y: 700, height: 200, before: 200, to: 700), (y: 2000, height: 200, before: 200, to: 2000),
    ] as [(y: CGFloat, height: CGFloat, before: CGFloat, to: CGFloat)])
    func raised(y: CGFloat, height: CGFloat, before: CGFloat, to: CGFloat) {
        let displays = [Self.display(Self.first.frame, dock: 70),
                        Self.display(CGRect(x: 0, y: -800, width: 1000, height: 800), dock: 70)]
        let place = StemsWindowPlace(icon: nil, displays: displays, pointer: .zero)
        // Past the left edge, where the user may have put it.
        let frame = CGRect(x: -100, y: y, width: 250, height: height)
        let old = CGRect(x: -100, y: frame.maxY - before, width: 250, height: before)
        #expect(place.raised(frame, on: old) == CGPoint(x: -100, y: to))
    }

    @Test("Dragged low, it goes up when the terms need the room or it is asked for again, and only then")
    func staysInsideWhileOpen() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.place = StemsWindowPlace(icon: nil, displays: [Self.display(Self.first.frame, dock: 70)], pointer: .zero)
        rig.controller.show()
        let window = try #require(rig.controller.window)
        _ = try rig.controls()
        let small = window.frame.size

        window.setFrameOrigin(CGPoint(x: -100, y: 80))
        rig.status.chooseOn(in: .window)
        await waitUntil("the window to grow") {
            window.layoutIfNeeded()
            return window.frame.height > small.height + 50
        }
        #expect(window.frame.origin == CGPoint(x: -100, y: 70), "Download is under the Dock")

        // Smaller again, nothing is in the way.
        let top = window.frame.maxY
        rig.status.dismissStep(in: .window)
        await waitUntil("the window to shrink") {
            window.layoutIfNeeded()
            return window.frame.height == small.height
        }
        #expect(window.frame.maxY == top)

        // The user may put it anywhere, until it is asked for.
        window.setFrameOrigin(CGPoint(x: -100, y: -20))
        #expect(window.frame.minY == -20)
        rig.controller.show()
        #expect(window.frame.origin == CGPoint(x: -100, y: 70))
        rig.controller.show()
        #expect(window.frame.origin == CGPoint(x: -100, y: 70))
    }

    @Test("It opens where the icon is then, and asking again doesn't move it")
    func opensAtItsPlace() async throws {
        let rig = try await StemsWindowRig()
        defer { rig.close() }
        rig.place = StemsWindowPlace(icon: Self.icon(at: 485, on: Self.first), displays: [Self.first], pointer: .zero)
        rig.controller.show()
        let window = try #require(rig.controller.window)
        #expect(window.frame.midX == 500 && window.frame.maxY == 767)

        rig.place.icon = Self.icon(at: 200, on: Self.first)
        rig.controller.show()
        #expect(window.frame.midX == 500)
        rig.controller.close()
        rig.controller.show()
        #expect(window.frame.midX == 215 && window.frame.maxY == 767)
    }

    // MARK: - For the menu

    @Test("Try Again… opens the window only if the disk says that the terms are needed", arguments: [true, false])
    func afterADiskRead(isModelThere: Bool) async throws {
        let rig = try await StemsWindowRig(startingWith: .noConnection)
        defer { rig.close() }
        if isModelThere { try rig.settings.store.install(StemsSettingsRig.receipt) }
        // As `show()` says to do it.
        let answer = try #require(rig.status.tryDownloadAgain(in: .window))
        await answer.value
        if rig.status.step?.place == .window { rig.controller.show() }
        #expect(rig.controller.isOpen == !isModelThere)
        if !isModelThere { #expect(try rig.buttons().contains(StemsSettingsRig.download)) }
    }

    // MARK: - Nobody sees it

    /// With the app's own way of putting it in front. That the window server
    /// was never asked is checked when the rig closes.
    @Test("In a test host the app's own way of showing it shows nothing and takes no focus")
    func neverOnScreen() async throws {
        let rig = try await StemsWindowRig(bringsForwardLikeTheApp: true)
        defer { rig.close() }
        rig.controller.show()
        rig.controller.show()
        let window = try #require(rig.controller.window)
        #expect(rig.controller.isOpen && rig.broughtForward.count == 2)
        #expect(!window.isVisible && !window.isKeyWindow)
        #expect(!NSApp.isActive)
    }

    @Test("A window that has asked the window server for something can be told from one that hasn't")
    func whatIsChecked() {
        // Not deferred: it asks at once, and still isn't shown.
        let asked = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        asked.isReleasedWhenClosed = false
        #expect(asked.windowNumber > 0 && !asked.isVisible)
        asked.close()
    }
}

// MARK: - The rig

/// The window over a real status model, with everything it takes from the Mac
/// in the test's hands.
@MainActor
private final class StemsWindowRig {
    let settings: StemsSettingsRig
    let status: StemsStatusModel
    private(set) lazy var controller = StemsWindowController(
        stems: status, place: { [unowned self] in place },
        bringForward: { [unowned self] in
            broughtForward.append($0)
            if bringsForwardLikeTheApp { StemsWindowController.activateAndOrderFront($0) }
        }
    )
    private let bringsForwardLikeTheApp: Bool
    private let queue: StemJobQueueHarness
    private let jobs: StemJobQueue
    private let choice: Choice

    var place = StemsWindowPlace(icon: nil, displays: [], pointer: .zero)
    private(set) var broughtForward: [NSWindow] = []
    /// How often AppKit announced that the window closes.
    private(set) var closes = 0
    private var observer: (any NSObjectProtocol)?

    private final class Choice {
        var isOn = false
        var writes: [Bool] = []
        var canSplitStems = true
        var announced: [String] = []
    }

    var preferenceWrites: [Bool] { choice.writes }
    var announced: [String] { choice.announced }
    var canSplitStems: Bool {
        get { choice.canSplitStems }
        set { choice.canSplitStems = newValue }
    }

    init(startingWith scene: StemsSettingsRig.Scene = .off, bringsForwardLikeTheApp: Bool = false) async throws {
        self.bringsForwardLikeTheApp = bringsForwardLikeTheApp
        settings = try await StemsSettingsRig.showing(scene)
        queue = try StemJobQueueHarness()
        jobs = await queue.makeLoadedQueue()
        let choice = Choice()
        choice.isOn = settings.isOn
        self.choice = choice
        status = StemsStatusModel(
            models: settings.models, queue: jobs,
            preference: .init(isOn: { choice.isOn }, set: { choice.isOn = $0; choice.writes.append($0) }),
            canSplitStems: { choice.canSplitStems }, openURL: { _ in },
            isAppActive: { true }, announce: { choice.announced.append($0) }
        )
        status.bind(recordingGate: Just(true).eraseToAnyPublisher(), isQuitting: { false })
        status.follow(lastRecording: Empty<URL?, Never>())
        status.refresh()
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: nil
        ) { [weak self] notification in
            let closing = (notification.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let closing, closing == self.controller.window.map(ObjectIdentifier.init) else { return }
                self.closes += 1
            }
        }
    }

    /// One that waits for its stems.
    func finishTake() async throws {
        try await queue.finalizeNewTake(into: jobs)
        await settle()
    }

    // MARK: The controls

    func controls() throws -> [SpokenElement] {
        let content = try #require(controller.window?.contentView)
        SpokenElement.wakeSwiftUI
        // The first question only makes SwiftUI build the answer.
        for _ in 0..<2 {
            content.layoutSubtreeIfNeeded()
            _ = SpokenElement(content)
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return SpokenElement(content).descendants
    }

    func buttons() throws -> [String] { try controls().filter(\.isButton).map(\.label) }

    func press(_ label: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let control = try controls().first { ($0.isButton || $0.isSwitch) && $0.label == label }
        try #require(control, "there is no \(label)", sourceLocation: sourceLocation).press()
    }

    // MARK: The end

    /// AppKit gives a window its number when it first asks the window server
    /// for one, which it does no later than on putting it on screen, and keeps
    /// the number after hiding it. Without one it was never seen, not even for
    /// a moment.
    func close(sourceLocation: SourceLocation = #_sourceLocation) {
        if let window = controller.window {
            #expect(window.windowNumber <= 0, "the window may have been on screen", sourceLocation: sourceLocation)
            #expect(!window.isVisible, sourceLocation: sourceLocation)
        }
        controller.close()
        controller.window?.contentViewController = nil
        observer.map(NotificationCenter.default.removeObserver)
        queue.cleanUp()
        settings.cleanUp()
    }
}

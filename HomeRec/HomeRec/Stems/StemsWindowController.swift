//
//  StemsWindowController.swift
//  HomeRec
//
//  The small Stems window: the Stems controls on their own, for the menu.
//
//  A normal window, like Recover Recordings, and not a `FloatingPanelHost`: it
//  needs the keyboard, and must not cover the browser that shows the terms. It
//  stays open behind it.
//
//  Every way of closing it ends in `windowWillClose`, the one place that tells
//  the model. Nothing may hide it with `orderOut`, which tells nobody.
//

import AppKit
import SwiftUI

@MainActor
final class StemsWindowController: NSObject {

    /// The controls in the window. They bring their own width and insets, and
    /// call `notNow` from the button that ends the question without an answer.
    /// It closes the window, and no other control may.
    typealias Panel = @MainActor (_ stems: StemsStatusModel, _ notNow: @escaping @MainActor () -> Void) -> AnyView

    let stems: StemsStatusModel
    /// Nil until the first `show()`. The same one from then on.
    private(set) var window: NSWindow?
    /// Not the window's `isVisible`, which is always false in a test host.
    private(set) var isOpen = false
    /// As it was before its content last changed it.
    private var height: CGFloat = 0

    private let place: @MainActor () -> StemsWindowPlace
    private let panel: Panel
    private let bringForward: @MainActor (NSWindow) -> Void

    /// - Parameters:
    ///   - place: what the window's place depends on, read each time it opens.
    ///   - bringForward: puts the window on screen, in front, with the keyboard.
    ///     Nothing else here does.
    init(stems: StemsStatusModel,
         place: @escaping @MainActor () -> StemsWindowPlace,
         panel: @escaping Panel = StemsWindowController.section,
         bringForward: @escaping @MainActor (NSWindow) -> Void = StemsWindowController.activateAndOrderFront) {
        self.stems = stems
        self.place = place
        self.panel = panel
        self.bringForward = bringForward
    }

    /// The controller to go on with: `current`, or one made now. Nil without
    /// Stems, so that nothing of the window exists then.
    static func reusing(_ current: StemsWindowController?, for stems: StemsStatusModel?,
                        place: @escaping @MainActor () -> StemsWindowPlace) -> StemsWindowController? {
        if let current, current.stems === stems { return current }
        current?.close()
        return stems.map { StemsWindowController(stems: $0, place: place) }
    }

    /// Opens the window under the menu bar icon, or brings it forward where it
    /// is, or just above if it hangs below its display. It asks nothing: it shows the question that is open for `.window`,
    /// or else the state.
    ///
    /// For a menu row that asks for something:
    ///
    ///     stems.chooseOn(in: .window)
    ///     show()
    ///
    /// For "Try Again…", where only a read of the disk tells whether the terms
    /// are needed. The window must not open before, or without a question:
    ///
    ///     await stems.tryDownloadAgain(in: .window)?.value
    ///     if stems.step?.place == .window { show() }
    func show() {
        guard stems.settings != .hidden else { return }
        let window = window ?? StemsWindow()
        self.window = window
        if isOpen { keepOffTheBottom(window) } else { open(window) }
        bringForward(window)
    }

    func close() { window?.close() }

    private func open(_ window: NSWindow) {
        window.delegate = self
        // New each time, so that nothing is left of the last visit. It follows
        // its content's height from here, with its top edge where it is as long
        // as there is room below.
        let hosting = NSHostingController(rootView: StemsWindowContent(
            stems: stems, panel: panel(stems) { [weak self] in self?.close() }
        ) { [weak self] in self?.close() })
        window.contentViewController = hosting
        window.setContentSize(hosting.view.fittingSize)
        if let origin = place().origin(for: window.frame.size) { window.setFrameOrigin(origin) }
        height = window.frame.height
        // Only now: until it is in its place, its size is no reason to move it.
        isOpen = true
    }

    /// The buttons are the last thing in the window, and must not end up where
    /// nobody can press them.
    private func keepOffTheBottom(_ window: NSWindow) {
        let frame = window.frame
        let before = CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
        height = frame.height
        let origin = place().raised(frame, on: before)
        if origin != frame.origin { window.setFrameOrigin(origin) }
    }

    /// As the main window and Recover Recordings do it. The app is often not in
    /// front when its menu is used, and a window can't take the keyboard until
    /// it is. A test host has no user to show it to.
    static func activateAndOrderFront(_ window: NSWindow) {
        guard LaunchContext.current == .app else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// The panel as Settings shows it, at the same width, with some room under
    /// the title bar.
    static func section(_ stems: StemsStatusModel, notNow: @escaping @MainActor () -> Void) -> AnyView {
        AnyView(
            StemsSettingsSection(stems: stems, place: .window, notNow: notNow)
                .padding([.horizontal, .bottom], GlassSpacing.xl)
                .padding(.top, GlassSpacing.s)
        )
    }
}

extension StemsWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // It may be told twice, and the second time a question asked since is
        // not this window's to end.
        guard isOpen else { return }
        isOpen = false
        stems.placeDidClose(.window)
        // Unseen, the controls would go on following every percent of a
        // download. Not in this turn: the button that closed the window may be
        // one of them. Opened again before that, the window has new ones.
        Task { [weak self] in
            guard let self, !isOpen else { return }
            window?.contentViewController = nil
        }
    }

    func windowDidResize(_ notification: Notification) {
        guard isOpen, let window else { return }
        if window.frame.height > height { keepOffTheBottom(window) } else { height = window.frame.height }
    }
}

// MARK: - The window

private final class StemsWindow: NSWindow {
    init() {
        // Deferred: the window server hears of it when it is first shown.
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                   backing: .buffered, defer: true)
        // For VoiceOver and the Window menu: it isn't drawn, and the panel under
        // it has no heading.
        title = StemsCopy.spokenLabel
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        collectionBehavior = .moveToActiveSpace
        appearance = NSAppearance(named: .darkAqua)
        isReleasedWhenClosed = false
    }

    /// Escape.
    override func cancelOperation(_ sender: Any?) { close() }

    /// AppKit announces only the first close of a window that has not been on
    /// screen since. In a test host this one never is, so the delegate is told
    /// here as well. It listens once for each time the window opens.
    override func close() {
        super.close()
        delegate?.windowWillClose?(Notification(name: NSWindow.willCloseNotification, object: self))
    }
}

/// What every window of its own needs around the controls: a separate window
/// inherits neither ground nor theme.
private struct StemsWindowContent: View {
    let stems: StemsStatusModel
    let panel: AnyView
    let close: () -> Void

    var body: some View {
        panel
            .background(GlassWindowGround())
            .homeRecTheme()
            // Nothing of Stems is left to show.
            .onChange(of: stems.settings == .hidden) { _, isHidden in
                if isHidden { close() }
            }
    }
}

// MARK: - Its place

/// Where the window opens, from rectangles alone. All of them in AppKit's
/// screen coordinates: y grows upwards, and a display left of or below the
/// first one has negative ones.
nonisolated struct StemsWindowPlace {
    struct Display {
        var frame: CGRect
        /// Without the menu bar and the Dock.
        var visibleFrame: CGRect
    }

    /// Nil while the icon is hidden, as in a menu bar that is full.
    var icon: CGRect?
    /// The one with the origin first, as in `NSScreen.screens`.
    var displays: [Display]
    var pointer: CGPoint

    @MainActor
    static func now(icon: CGRect?) -> StemsWindowPlace {
        StemsWindowPlace(icon: icon,
                         displays: NSScreen.screens.map { Display(frame: $0.frame, visibleFrame: $0.visibleFrame) },
                         pointer: NSEvent.mouseLocation)
    }

    /// The icon's rectangle, or nil if nobody can see it: the user has taken it
    /// out of the menu bar, or the menu bar has no room for it. In the second
    /// case it still has a window, somewhere, and only AppKit's word that it is
    /// covered.
    static func shownIcon(_ frame: CGRect?, isInMenuBar: Bool, occlusion: NSWindow.OcclusionState) -> CGRect? {
        isInMenuBar && occlusion.contains(.visible) ? frame : nil
    }

    /// From the icon, and from every edge of the display.
    private static let gap: CGFloat = 8

    /// The bottom left corner: centred under the icon, on its display. With the
    /// icon hidden, in the middle of the display with the pointer. Always inside
    /// the display; a window too big for it keeps its top left corner there,
    /// with the close button. Nil without a display.
    func origin(for size: CGSize) -> CGPoint? {
        let underIcon = icon.flatMap { icon in
            displays.first { $0.frame.contains(CGPoint(x: icon.midX, y: icon.midY)) }.map { (icon, $0) }
        }
        let area: CGRect, middle: CGFloat, top: CGFloat
        if let (icon, display) = underIcon {
            area = display.visibleFrame.insetBy(dx: Self.gap, dy: Self.gap)
            (middle, top) = (icon.midX, icon.minY - Self.gap)
        } else {
            // Not `contains`: a pointer pushed against the top of a display is at
            // its `maxY`, which `contains` leaves out.
            guard let display = displays.first(where: { NSMouseInRect(pointer, $0.frame, false) }) ?? displays.first
            else { return nil }
            area = display.visibleFrame.insetBy(dx: Self.gap, dy: Self.gap)
            (middle, top) = (area.midX, area.midY + size.height / 2)
        }
        return CGPoint(x: max(area.minX, min(middle - size.width / 2, area.maxX - size.width)),
                       y: min(area.maxY, max(top, area.minY + size.height)) - size.height)
    }

    /// The bottom left corner of an open window: where it is, or as much higher
    /// as it takes to end inside its display. Never so high that its top leaves
    /// the display, and never moved in any other direction.
    ///
    /// - Parameter before: the window before it grew, which tells its display. A
    ///   window that grows on to the display below has not moved there.
    func raised(_ frame: CGRect, on before: CGRect) -> CGPoint {
        func shared(_ display: Display) -> CGFloat {
            let shared = display.frame.intersection(before)
            return shared.width * shared.height
        }
        guard let display = displays.max(by: { shared($0) < shared($1) }), shared(display) > 0 else { return frame.origin }
        let missing = display.visibleFrame.minY - frame.minY, room = display.visibleFrame.maxY - frame.maxY
        return CGPoint(x: frame.minX, y: frame.minY + max(0, min(missing, room)))
    }
}

//
//  HostedView.swift
//  HomeRecTests
//
//  A SwiftUI view laid out in a window that is never shown, with its
//  accessibility elements as VoiceOver would find them (BL-142a).
//
//  The window is never ordered front or made key, so nothing appears on screen
//  and the person running the suite keeps their focus.
//

import AppKit
import ApplicationServices
import SwiftUI

@MainActor
final class HostedView {
    let window: NSWindow
    private let host: NSView

    init(size: CGSize, @ViewBuilder _ content: () -> some View) {
        let host = NSHostingView(rootView: content().frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        self.host = host
        window.layoutIfNeeded()
    }

    /// Takes the view down, so `onDisappear` runs and nothing outlives the test.
    func tearDown() {
        window.contentView = nil
    }

    /// Every accessibility element with this label, in reading order.
    ///
    /// SwiftUI builds no elements until something asks the *process* for them,
    /// so ask first. The question is to our own process: it needs no
    /// Accessibility permission, raises no prompt and changes no setting.
    func elements(labelled label: String) -> [Element] {
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows
        )
        return Self.descendants(of: host).map { Element(node: $0) }.filter { $0.label == label }
    }

    /// One accessibility element.
    ///
    /// SwiftUI's elements answer the `NSAccessibility` messages without
    /// declaring the protocol, so a cast fails and they are asked by name.
    @MainActor struct Element {
        fileprivate let node: NSObject

        var label: String? { HostedView.ask(node, "accessibilityLabel") as? String }
        var value: String? { HostedView.ask(node, "accessibilityValue") as? String }

        /// What VoiceOver does on VO-Space.
        func press() {
            let press = NSSelectorFromString("accessibilityPerformPress")
            if node.responds(to: press) { _ = node.perform(press) }
        }
    }

    private static func descendants(of node: NSObject) -> [NSObject] {
        (ask(node, "accessibilityChildren") as? [NSObject] ?? []).flatMap { [$0] + descendants(of: $0) }
    }

    fileprivate static func ask(_ node: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }
}

//
//  OverflowMenuPlacementTests.swift
//  HomeRecTests
//
//  BL-142a: the "•••" menu opens under its button, wherever the pointer is.
//
//  No real menu opens here: it would take over the screen of whoever is running
//  the suite. What is checked is where the button asks for it. Keyboard focus
//  after Esc, VoiceOver and a second display are in docs/manual-acceptance.md.
//

import Testing
import AppKit
import SwiftUI
@testable import HomeRec

@MainActor
struct OverflowMenuPlacementTests {

    private let bounds = CGRect(x: 10, y: 20, width: 22, height: 30)

    @Test("In an unflipped view, below means a smaller y")
    func unflipped() {
        #expect(OverflowMenuPlacement.menuOrigin(below: bounds, isFlipped: false) == CGPoint(x: 10, y: 16))
    }

    @Test("In a flipped view, below means a larger y")
    func flipped() {
        #expect(OverflowMenuPlacement.menuOrigin(below: bounds, isFlipped: true) == CGPoint(x: 10, y: 54))
    }

    enum Route: CaseIterable { case keyboard, voiceOver }

    /// Presses the real button in a laid-out window. The pointer is wherever
    /// the person running this left it, and must not matter.
    @Test("The menu opens under the button, left edges aligned, 4 pt below", arguments: Route.allCases)
    func opensUnderTheButton(_ route: Route) throws {
        var opened: [(origin: CGPoint, rows: Int)] = []
        let hosted = HostedView(size: CGSize(width: 200, height: 150)) {
            OverflowMenuButton(popUp: { menu, point, view in
                opened.append((view.convert(point, to: nil), menu.items.count))
                return false
            })
            .keyboardShortcut("k", modifiers: .command)
            .padding(.leading, 40)
            .padding(.top, 30)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        defer { hosted.tearDown() }

        switch route {
        case .keyboard:
            let key = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: hosted.window.windowNumber, context: nil, characters: "k",
                charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40
            ))
            #expect(hosted.window.performKeyEquivalent(with: key))
        case .voiceOver:
            // One element: the anchor behind the button must not be a second stop.
            let buttons = hosted.elements(labelled: "More options")
            #expect(buttons.count == 1)
            try #require(buttons.first).press()
        }

        // The 22 pt button spans 98...120 up from the window's bottom edge.
        let menu = try #require(opened.first)
        #expect(opened.count == 1)
        #expect(menu.origin == CGPoint(x: 40, y: 94))
        #expect(menu.rows > 0)
    }
}

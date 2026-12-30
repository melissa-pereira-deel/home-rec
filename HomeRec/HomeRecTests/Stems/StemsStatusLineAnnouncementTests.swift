//
//  StemsStatusLineAnnouncementTests.swift
//  HomeRecTests
//
//  "Stems saved", "Stems failed" and "No space for stems": said once, by a
//  surface that is on screen, and never late.
//

import AppKit
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsStatusLineAnnouncementTests {

    /// One surface's announcer, in a window that is or isn't on screen, and
    /// what it said.
    @MainActor
    private final class Listener {
        let window = UnseenWindow(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        let view = StemsEndAnnouncerView()
        private(set) var heard: [String] = []

        init(_ stems: StemsStatusModel, isOnScreen: Bool) {
            window.isReleasedWhenClosed = false
            window.claimsToBeOnScreen = isOnScreen
            window.contentView?.addSubview(view)
            view.announce = { [weak self] in self?.heard.append($0) }
            view.stems = stems
        }
    }

    @Test("Said once when two surfaces are on screen, and once more for the next recording")
    func saidOnce() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let listeners = [Listener(rig.status, isOnScreen: true), Listener(rig.status, isOnScreen: true)]
        defer { listeners.forEach { $0.window.close() } }
        func heard() -> [String] { listeners.flatMap(\.heard) }
        try await rig.showTake("first.wav")
        #expect(heard().isEmpty)
        try await rig.finishStems()
        #expect(heard() == ["Stems saved"])
        rig.status.refresh()
        await settle()
        #expect(heard().count == 1)

        try await rig.showTake("second.wav")
        try await rig.finishStems()
        #expect(heard() == ["Stems saved", "Stems saved"])
    }

    @Test("A surface that isn't on screen says nothing and leaves it to the one that is", arguments: [0, 1])
    func hiddenSurfaceLeavesItToTheOther(visible: Int) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let listeners = (0..<2).map { Listener(rig.status, isOnScreen: $0 == visible) }
        defer { listeners.forEach { $0.window.close() } }
        try await rig.showTake()
        try await rig.finishStems()
        #expect(listeners[visible].heard == ["Stems saved"])
        #expect(listeners[1 - visible].heard.isEmpty)
    }

    /// Stems can finish with the app out of sight. Opening the popover an hour
    /// later is not the moment to say so.
    @Test("What nobody saw finish is not said when a surface comes on screen")
    func neverLate() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let listener = Listener(rig.status, isOnScreen: false)
        defer { listener.window.close() }
        try await rig.showTake("first.wav")
        try await rig.finishStems()
        listener.window.claimsToBeOnScreen = true
        rig.status.refresh()
        await settle()
        #expect(listener.heard.isEmpty)

        try await rig.showTake("second.wav")
        try await rig.finishStems()
        #expect(listener.heard == ["Stems saved"], "it stopped listening")
    }

    @Test("Cancelled stems are not announced")
    func cancelledIsNoNews() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let listener = Listener(rig.status, isOnScreen: true)
        defer { listener.window.close() }
        try await rig.showTake(at: .making)
        rig.status.cancelStems()
        await settle()
        #expect(listener.heard.isEmpty)
    }

    nonisolated static let failures: [(StemsLineCase, String)] = [(.failed, "Stems failed"), (.noSpace, "No space for stems")]

    @Test("A failure is said once, in the words of the line, with two surfaces on screen", arguments: failures)
    func failureSaidOnce(_ failure: (StemsLineCase, String)) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let listeners = [Listener(rig.status, isOnScreen: true), Listener(rig.status, isOnScreen: true)]
        defer { listeners.forEach { $0.window.close() } }
        // Sorted, because either surface may be the one that speaks.
        func heard() -> [String] { listeners.flatMap(\.heard).sorted() }
        try await rig.showTake(at: failure.0)
        await settle()
        #expect(heard() == [failure.1])
        #expect(rig.status.line?.text == failure.1)
        rig.status.refresh()
        rig.queue.setPauseReasons([.battery])
        rig.queue.setPauseReasons([])
        await settle()
        #expect(heard().count == 1, "said again for the same failure")

        // Another try that fails is another failure.
        rig.status.tryStemsAgain()
        await rig.finish(try rig.begin(), with: .failed(.writeFailed))
        #expect(heard() == [failure.1, "Stems failed"])

        // And the next recording's stems are news like any other.
        try await rig.showTake("second.wav")
        try await rig.finishStems()
        #expect(heard() == [failure.1, "Stems failed", "Stems saved"].sorted())
    }

    @Test("A failure that nobody saw is not said when a surface comes on screen", arguments: failures)
    func failureIsNeverLate(_ failure: (StemsLineCase, String)) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let listener = Listener(rig.status, isOnScreen: false)
        defer { listener.window.close() }
        try await rig.showTake(at: failure.0)
        listener.window.claimsToBeOnScreen = true
        rig.status.refresh()
        await settle()
        #expect(listener.heard.isEmpty)
        rig.status.tryStemsAgain()
        await rig.finish(try rig.begin(), with: .failed(.engine))
        #expect(listener.heard == ["Stems failed"], "it stopped listening")
    }

    /// The strip about the model says it then, and the row has no line.
    @Test("A split that failed with its model is not announced here")
    func failedWithItsModel() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let listener = Listener(rig.status, isOnScreen: true)
        defer { listener.window.close() }
        try await rig.failSetup(.other(.timeout))
        try await rig.showTake()
        await rig.finish(try rig.begin(), with: .failed(.engine))
        await settle()
        #expect(rig.status.line == nil)
        #expect(listener.heard.isEmpty)
    }

    /// The real surfaces. That one of them asked shows in the model, which
    /// answers only once.
    @Test("The window and the popover each say a failure when on screen, and only then",
          arguments: StemsSurface.allCases, [true, false])
    func bothSurfacesListenForFailures(_ surface: StemsSurface, isOnScreen: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        shown.window.claimsToBeOnScreen = isOnScreen
        await rig.finish(try rig.begin(), with: .failed(.engine))
        await shown.update()
        #expect(rig.status.endCount == 1)
        #expect(rig.status.claimEndAnnouncement() == (isOnScreen ? nil : "Stems failed"))
    }

    @Test("The window and the popover each speak when on screen, and only then",
          arguments: StemsSurface.allCases, [true, false])
    func bothSurfacesListen(_ surface: StemsSurface, isOnScreen: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        shown.window.claimsToBeOnScreen = isOnScreen
        try await rig.finishStems()
        await shown.update()
        #expect(rig.status.endCount == 1)
        #expect(rig.status.claimEndAnnouncement() == (isOnScreen ? nil : "Stems saved"))
    }
}

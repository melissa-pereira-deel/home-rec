//
//  StemsPopoverRoomTests.swift
//  HomeRecTests
//
//  The menu-bar popover never dips: it grows at once for the stems line and the
//  strip about the model, and gives the height back only when nothing has
//  needed it for a while. A recording and closing the popover wait for nothing.
//

import AppKit
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsPopoverRoomTests {

    /// Every height that the popover would be given while `change` works its way
    /// through, and after it.
    private func heights(_ shown: UnseenSurface, _ change: () async throws -> Void) async rethrows -> [CGFloat] {
        try await change()
        var seen: [CGFloat] = []
        for _ in 0..<60 {
            seen.append(shown.hosting.fittingSize.height)
            for _ in 0..<5 { await Task.yield() }
        }
        await shown.update()
        return seen + [shown.hosting.fittingSize.height]
    }

    enum Sequence: String, CaseIterable, Sendable {
        case tryAgain, pauseEnds, modelIsReady

        /// How high what is there first is, and what comes back.
        var before: CGFloat { self == .modelIsReady ? 40 : 32 }
    }

    @Test("Between one thing to say and the next the popover keeps its height", arguments: Sequence.allCases)
    func neverDips(_ sequence: Sequence) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let shown = await UnseenSurface(.popover, rig, stems: rig.status)
        defer { shown.close() }
        let bare = shown.hosting.fittingSize.height, picture = shown.render()
        switch sequence {
        case .tryAgain: await rig.finish(try rig.begin(), with: .failed(.engine))
        case .pauseEnds:
            let attempt = try rig.begin()
            rig.queue.setPauseReasons([.battery])
            await rig.finish(attempt, with: .interrupted)
        case .modelIsReady: try await rig.failSetup(.offline)
        }
        await shown.update()
        #expect(shown.hosting.fittingSize.height == bare + sequence.before)

        let between = await heights(shown) {
            switch sequence {
            case .tryAgain: rig.status.tryStemsAgain()
            case .pauseEnds: rig.queue.setPauseReasons([])
            case .modelIsReady:
                // The strip goes and the recording is still to start, which is
                // all that the popover sees of a model that is ready.
                rig.isOn = false
                rig.status.refresh()
            }
        }
        #expect(shown.line == nil && rig.status.strip == nil, "there is nothing in between")
        #expect(between.allSatisfy { $0 == bare + sequence.before }, "it dipped: \(Set(between).sorted())")
        await waitUntil("the strip to have faded") { shown.render().isSame(as: picture, above: bare) }
        rig.stripClock.advance(by: 0.3)
        let after = try await heights(shown) { _ = try rig.begin() }
        #expect(shown.line != nil)
        #expect(after.allSatisfy { $0 >= bare + 32 }, "it dipped: \(Set(after).sorted())")

        // And it is not higher than it has to be for long.
        if sequence == .modelIsReady {
            #expect(shown.hosting.fittingSize.height == bare + 40)
            await rig.letPopoverShrink()
        }
        await shown.update()
        #expect(shown.hosting.fittingSize.height == bare + 32)
        rig.stripClock.advance(by: 5)
        await shown.update()
        #expect(shown.hosting.fittingSize.height == bare + 32, "it shrank under the line")
    }

    @Test("With nothing to follow it shrinks, once, after half a second")
    func shrinksInTheEnd() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let shown = await UnseenSurface(.popover, rig, stems: rig.status)
        defer { shown.close() }
        let bare = shown.hosting.fittingSize.height
        let attempt = try rig.begin()
        await shown.update()
        let held = await heights(shown) { await rig.finish(attempt, with: .done(folder: rig.harness.saveDirectory)) }
        #expect(shown.line == nil && held.allSatisfy { $0 == bare + 32 })
        await waitUntil("the wait") { rig.stripClock.sleeperCount == 1 }
        rig.stripClock.advance(by: 0.49)
        await shown.update()
        #expect(shown.hosting.fittingSize.height == bare + 32)
        rig.stripClock.advance(by: 0.02)
        await shown.update()
        #expect(shown.hosting.fittingSize.height == bare)
        #expect(rig.stripClock.sleeperCount == 0)
    }

    @Test("A recording takes the kept height with it as it starts, and brings none back")
    func recordingWaitsForNothing() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let shown = await UnseenSurface(.popover, rig, stems: rig.status)
        defer { shown.close() }
        let bare = shown.hosting.fittingSize.height
        await rig.finish(try rig.begin(), with: .failed(.engine))
        await shown.update()
        // One height is on show and the next is on its way out.
        rig.status.tryStemsAgain()
        await shown.update()

        await rig.recorder.startRecording()
        #expect(rig.recorder.state == .recording)
        let without = await UnseenSurface(.popover, rig, stems: nil)
        defer { without.close() }
        await shown.update()
        #expect(shown.hosting.fittingSize == without.hosting.fittingSize)

        await rig.recorder.stopRecording()
        await shown.update()
        await without.update()
        #expect(shown.hosting.fittingSize == without.hosting.fittingSize)
        #expect(shown.hosting.fittingSize.height == bare)
    }

    /// AppKit may leave the views in the closed popover's window or take them out
    /// of it, and SwiftUI may tell them so or not. Neither may matter.
    @Test("What went while the popover was closed leaves nothing to wait for on opening", arguments: [false, true])
    func closedMeanwhile(leavesTheWindow: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let attempt = try rig.begin()
        let shown = await UnseenSurface(.popover, rig, stems: rig.status)
        defer { shown.close() }
        let open = shown.hosting.fittingSize.height
        shown.closePopover()
        if leavesTheWindow { shown.window.contentView = nil }
        await settle()
        await rig.finish(attempt, with: .done(folder: rig.harness.saveDirectory))
        if leavesTheWindow { shown.window.contentView = shown.hosting }
        let reopened = await heights(shown) {} + heights(shown) { shown.openPopover() }
        #expect(reopened.allSatisfy { $0 == open - 32 }, "it opened too high: \(Set(reopened).sorted())")
        #expect(rig.stripClock.sleeperCount == 0)

        // Open again, it waits as before.
        await rig.finish(try await rig.beginAnother(), with: .failed(.engine))
        await shown.update()
        #expect(shown.hosting.fittingSize.height == open)
        rig.status.cancelStems()
        await shown.update()
        #expect(shown.hosting.fittingSize.height == open)
        await rig.letPopoverShrink()
        await shown.update()
        #expect(shown.hosting.fittingSize.height == open - 32)
    }

    @Test("Closed while it still keeps a height, it opens without")
    func closedWhileKeeping() async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake()
        let shown = await UnseenSurface(.popover, rig, stems: rig.status)
        defer { shown.close() }
        let bare = shown.hosting.fittingSize.height
        await rig.finish(try rig.begin(), with: .failed(.engine))
        await shown.update()
        rig.status.cancelStems()
        await shown.update()
        #expect(shown.hosting.fittingSize.height == bare + 32)
        await waitUntil("the wait") { rig.stripClock.sleeperCount == 1 }
        shown.closePopover()
        await waitUntil("the wait to be over") { rig.stripClock.sleeperCount == 0 }
        let reopened = await heights(shown) {} + heights(shown) { shown.openPopover() }
        #expect(reopened.allSatisfy { $0 == bare }, "it opened too high: \(Set(reopened).sorted())")
    }
}

//
//  StemsModelStripMotionTests.swift
//  HomeRecTests
//
//  How the strip about the model comes and goes. SwiftUI animates in a window
//  that nobody sees as well, so its frames can be read there, in real time.
//
//  What must not move is looked for in every frame. What must move can be missed
//  by a busy machine, so that is given several goes and has to be seen once.
//  AppKit's own part, the popover on its way to a new height, is in
//  `StemsSettingsSectionPopoverTests`.
//

import AppKit
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsModelStripMotionTests {

    /// Longer than any token the strip uses.
    private static let longest = Duration.milliseconds(350)

    /// What is on show from now until every animation is over.
    private func frames<T>(after change: () -> Void = {}, _ read: () -> T) async -> [T] {
        change()
        var seen: [T] = []
        let clock = ContinuousClock(), end = clock.now + Self.longest
        repeat {
            for _ in 0..<20 { await Task.yield() }
            seen.append(read())
            try? await Task.sleep(for: .milliseconds(5))
        } while clock.now < end
        return seen
    }

    /// Has the setup fail with the surface open, and Off take the strip away
    /// again. Look during both transitions, for up to five attempts.
    private func failAndTurnOff(_ rig: StemsStatusLineRig, _ watch: () async throws -> Bool) async throws -> Bool {
        for go in 0..<5 {
            if go == 0 {
                try await rig.failSetup(.offline)
            } else {
                rig.status.chooseOn(in: .settings)
                await rig.failAgain(.offline) { rig.status.confirmDownload() }
            }
            let entering = try await watch()
            rig.turnOff()
            let leaving = try await watch()
            if entering || leaving { return true }
        }
        return false
    }

    @Test("In the window it slides up from the edge and back down; with Reduce Motion it doesn't travel",
          arguments: [false, true])
    func windowSlides(reduceMotion: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let shown = await UnseenSurface(.window, rig, stems: rig.status, reduceMotion: reduceMotion)
        defer { shown.close() }
        let before = shown.render()
        // Accessibility can report the resting frame throughout a transition.
        // Watch the rendered fill at the left margin as well. A fade changes
        // the whole column at once. A slide uncovers only part of it.
        let height = StemsModelStripSlot.height(compact: false)
        let top = before.size.height - height
        let margin = CGRect(x: 3, y: top, width: 1, height: height)
        let empty = before.part(margin)
        var places: Set<CGFloat> = []
        var edges: Set<Int> = []
        let hasTravelled = try await failAndTurnOff(rig) {
            let end = ContinuousClock.now + Self.longest
            repeat {
                let picture = shown.render()
                #expect(picture.isSame(as: before, above: top), "something else moved with it")
                if let strip = shown.strip { places.insert(strip.frame.minY) }
                let rows = picture.part(margin)
                if let edge = rows.indices.first(where: { rows[$0] != empty[$0] }) {
                    edges.insert(edge)
                }
                try await Task.sleep(for: .milliseconds(5))
            } while ContinuousClock.now < end
            return edges.count > 1 || places.count > 1
        }
        let atRest = try #require(places.min())
        #expect(edges.contains(0), "the strip never filled its slot")
        #expect(hasTravelled == !reduceMotion, "edges \(edges.sorted()), text at \(places.sorted())")
        #expect(places.allSatisfy { $0 - atRest <= height }, "further than its own height: \(places.sorted())")
        #expect(shown.render().isSame(as: before))
    }

    @Test("In the popover it is in its place and the height is new at once: only AppKit moves anything",
          arguments: [false, true])
    func popoverOnlyFades(reduceMotion: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let shown = await UnseenSurface(.popover, rig, stems: rig.status, reduceMotion: reduceMotion)
        defer { shown.close() }
        let height = shown.hosting.fittingSize.height
        var places: Set<CGFloat> = [], heights: Set<CGFloat> = []
        let isDone = try await failAndTurnOff(rig) {
            for (y, now) in await frames({ (shown.strip?.frame, shown.hosting.fittingSize.height) }) {
                if let y { places.insert(y.minY - now) }
                heights.insert(now)
            }
            return true
        }
        #expect(isDone && places.count == 1, "seen at \(places.sorted())")
        #expect(heights.isSubset(of: [height, height + 40]), "in between: \(heights.sorted())")
    }

    @Test("From the failure to the download the strip stays and cross-fades",
          arguments: StemsSurface.allCases, [false, true])
    func crossFades(_ surface: StemsSurface, reduceMotion: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.failed)
        let shown = await UnseenSurface(surface, rig, stems: rig.status, reduceMotion: reduceMotion)
        defer { shown.close() }
        let size = shown.hosting.fittingSize
        // An empty corner of the strip: only the fill is there.
        let corner = CGRect(x: 2, y: size.height - 6, width: 4, height: 4)
        let failed = shown.render().part(corner)
        var between = false
        for _ in 0..<5 where !between {
            try await rig.downloadAgain(reaching: 0.2)
            let pictures = await frames { (shown.render().part(corner), shown.hosting.fittingSize) }
            #expect(pictures.allSatisfy { $0.1 == size })
            let downloading = try #require(pictures.last).0
            #expect(downloading != failed)
            between = pictures.contains { $0.0 != failed && $0.0 != downloading }
            await rig.failDownload(.other(.timeout))
            _ = await frames {}
        }
        #expect(between)
    }

    @Test("The old words and button are gone before the new ones come: no two sentences through each other",
          arguments: StemsSurface.allCases, [false, true])
    func oneSentenceAtATime(_ surface: StemsSurface, reduceMotion: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.noConnection)
        let shown = await UnseenSurface(surface, rig, stems: rig.status, reduceMotion: reduceMotion)
        defer { shown.close() }
        let height = StemsModelStripSlot.height(compact: surface == .popover)
        var both = 0, inBetween = 0
        for _ in 0..<5 {
            let failed = shown.render(), started = rig.downloader.started
            let pictures = await frames(after: { rig.status.runStripAction() }) { shown.render() }
            let downloading = try #require(pictures.last)
            let old = failed.ink(inLowest: height, notIn: downloading), new = downloading.ink(inLowest: height, notIn: failed)
            #expect(failed.shows(old) && downloading.shows(new) && !downloading.shows(old) && !failed.shows(new))
            both += pictures.filter { $0.shows(old) && $0.shows(new) }.count
            inBetween += pictures.filter { !$0.isSame(as: failed) && !$0.isSame(as: downloading) }.count
            await waitUntil("the least time and the download") {
                rig.stripClock.sleeperCount == 1 && rig.downloader.started == started + 1
            }
            rig.stripClock.advance(by: 1)
            await rig.failDownload(.offline)
            _ = await frames {}
        }
        #expect(both == 0, "both sentences in \(both) pictures")
        #expect(inBetween > 0, "nothing was seen of the change")
    }

    @Test("Opened on a failure, and after a recording, it is there at once", arguments: StemsSurface.allCases)
    func alreadyThere(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.failed)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        let first = shown.render()
        #expect(await frames { shown.render().isSame(as: first) }.allSatisfy { $0 }, "it arrived after opening")

        await rig.recorder.startRecording()
        await shown.update()
        #expect(shown.strip == nil, "it was still leaving")
        await rig.recorder.stopRecording()
        // The window is given the popover's size, which takes far less time than
        // any of the strip's animations.
        await shown.update()
        #expect(shown.strip != nil)
        let back = shown.render()
        #expect(await frames { shown.render().isSame(as: back) }.allSatisfy { $0 }, "it arrived after the recording")
    }

    /// As in `StemsPopoverRoomTests`, with the views left in the window or not.
    @Test("What comes, changes or goes while the popover is closed is not animated", arguments: [false, true])
    func closedMeanwhile(leavesTheWindow: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let shown = await UnseenSurface(.popover, rig, stems: rig.status)
        defer { shown.close() }
        func whileClosed(_ change: () async throws -> Void) async throws {
            await shown.update()
            shown.closePopover()
            if leavesTheWindow { shown.window.contentView = nil }
            await settle()
            try await change()
            if leavesTheWindow { shown.window.contentView = shown.hosting }
            await shown.update()
            let first = shown.render()
            shown.openPopover()
            let pictures = await frames { shown.render() }
            #expect(pictures.allSatisfy { $0.isSame(as: first) }, "it moved on opening")
        }
        try await whileClosed { try await rig.failSetup(.offline) }
        #expect(shown.strip?.label == StemsModelStrip.failed(.noConnection).spokenLabel(beside: .tryAgain))
        try await whileClosed { try await rig.downloadAgain(reaching: 0.2) }
        #expect(shown.strip?.value == "20 percent")
        try await whileClosed { rig.turnOff() }
        #expect(shown.strip == nil)
    }

    @Test("A new percent is not animated", arguments: StemsSurface.allCases)
    func percentIsNotAnimated(_ surface: StemsSurface) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showStrip(.downloading)
        let shown = await UnseenSurface(surface, rig, stems: rig.status)
        defer { shown.close() }
        rig.downloader.reach(0.881, of: StemsSettingsRig.entry)
        await waitUntil("the percent") { shown.strip?.value == "80 percent" }
        let first = shown.render()
        #expect(await frames { shown.render().isSame(as: first) }.allSatisfy { $0 })
    }
}

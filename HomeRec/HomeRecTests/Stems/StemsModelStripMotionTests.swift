//
//  StemsModelStripMotionTests.swift
//  HomeRecTests
//
//  How the strip about the model comes and goes. SwiftUI animates in a window
//  that nobody sees as well, so its frames can be read there, in real time.
//
//  The slide is stepped by hand, so that no frame of it is missed, and the
//  surrounding layout is checked in every frame. Short cross-fades get several
//  chances to show an intermediate frame.
//
//  With Reduce Motion on in the Mac's settings, SwiftUI makes a fade of every
//  slide, whatever the environment says. GitHub's Macs have it on, so there
//  only the fade is checked. The slide itself is proved on a Mac without it.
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

    /// Whether a strip that is told to slide does so on this Mac.
    private static var macAllowsSlides: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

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
        // A slow render can straddle the deadline. Take a fresh frame
        // after it so the last sample represents the settled surface.
        await settle()
        seen.append(read())
        return seen
    }

    /// The strip's upper edge at every step of what `change` starts, in rows of
    /// `area` from its top, and nil where nothing is drawn. SwiftUI's clock is
    /// moved by hand and nothing is awaited, so no frame can be missed.
    private func steppedEdges(_ shown: UnseenSurface, in area: CGRect, without empty: [Data],
                              after change: () -> Void) -> [Int?] {
        change()
        return (0..<20).map { _ in
            shown.hosting._renderForTest(interval: 0.02)
            let rows = shown.render().part(area)
            return rows.indices.first { rows[$0] != empty[$0] }
        }
    }

    @Observable
    final class Cover { var isOn = true }

    /// The slot alone. Another notice can cover it and leave it, which brings
    /// the strip in without waiting for a download to fail.
    private struct CoveredSlot: View {
        let stems: StemsStatusModel
        let cover: Cover
        var body: some View {
            StemsModelStripSlot(stems: stems, compact: false, isCovered: cover.isOn).frame(width: 300)
        }
    }

    @Test("The window strip rises from the lower edge and sinks behind it; with Reduce Motion it only fades",
          arguments: [false, true])
    func steppedSlide(reduceMotion: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.failSetup(.offline)
        let cover = Cover()
        let shown = await UnseenSurface(CoveredSlot(stems: rig.status, cover: cover)
            .background(Color.black)
            .homeRecTheme()
            .environment(\._accessibilityReduceMotion, reduceMotion))
        defer { shown.close() }
        let area = CGRect(x: 3, y: 0, width: 1, height: StemsModelStripSlot.height(compact: false))
        let empty = shown.render().part(area)
        let coming = steppedEdges(shown, in: area, without: empty) { cover.isOn = false }
        let going = steppedEdges(shown, in: area, without: empty) { cover.isOn = true }
        #expect(coming.last == .some(0) && going.last == .some(nil), "came \(coming), went \(going)")
        let up = coming.compactMap { $0 }, down = going.compactMap { $0 }
        if reduceMotion || !Self.macAllowsSlides {
            #expect(Set(up + down) == [0], "it moved: \(up), \(down)")
        } else {
            #expect(up == up.sorted(by: >) && Set(up).count > 4, "up through \(up)")
            #expect(down == down.sorted() && Set(down).count > 4, "down through \(down)")
        }
    }

    // Unlike the slide, its two ends are the same with Reduce Motion on in the
    // Mac's settings. Render the production move at each phase, without the
    // accompanying fade that would hide both endpoints.
    @Test("The window strip enters and leaves one height below its resting place")
    func slideEndpoints() async throws {
        let move = try #require(StemsModelStripSlot.movement(compact: false, reduceMotion: false))
        let height = StemsModelStripSlot.height(compact: false)
        let strip = Color.white.frame(width: 40, height: height)
        let slot = CGRect(x: 0, y: 0, width: 40, height: height)
        let below = slot.offsetBy(dx: 0, dy: height)
        var resting: [Data] = []
        for phase in [TransitionPhase.identity, .willAppear, .didDisappear] {
            let surface = await UnseenSurface(
                move.apply(content: strip, phase: phase)
                    .frame(width: 40, height: 2 * height, alignment: .top)
                    .background(Color.black)
            )
            defer { surface.close() }
            let picture = surface.render()
            if phase.isIdentity {
                #expect(picture.brightest(in: slot) == 1)
                #expect(picture.brightest(in: below) == 0)
                resting = picture.part(slot)
            } else {
                #expect(picture.brightest(in: slot) == 0)
                #expect(picture.part(below) == resting)
            }
        }
        #expect(StemsModelStripSlot.movement(compact: false, reduceMotion: true) == nil)
        for reduced in [false, true] {
            #expect(StemsModelStripSlot.movement(compact: true, reduceMotion: reduced) == nil)
        }
    }

    @Test("The window strip stays within its slot and does not travel with Reduce Motion",
          arguments: [false, true])
    func windowSlides(reduceMotion: Bool) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        let shown = await UnseenSurface(.window, rig, stems: rig.status, reduceMotion: reduceMotion)
        defer { shown.close() }
        let before = shown.render()
        let height = StemsModelStripSlot.height(compact: false)
        let top = before.size.height - height
        let margin = CGRect(x: 3, y: top, width: 1, height: height)
        let empty = before.part(margin)
        var places: Set<CGFloat> = []
        func checkFrames() async throws {
            let end = ContinuousClock.now + Self.longest
            repeat {
                let picture = shown.render()
                #expect(picture.isSame(as: before, above: top), "something else moved with it")
                if let strip = shown.strip { places.insert(strip.frame.minY) }
                if reduceMotion {
                    let rows = picture.part(margin)
                    if let edge = rows.indices.first(where: { rows[$0] != empty[$0] }) {
                        #expect(edge == 0, "the strip moved with Reduce Motion")
                    }
                }
                try await Task.sleep(for: .milliseconds(5))
            } while ContinuousClock.now < end
        }
        try await rig.failSetup(.offline)
        try await checkFrames()
        let atRest = try #require(shown.strip?.frame.minY)
        #expect(shown.render().part(margin) != empty)
        // At rest first, however slowly it came in.
        shown.hosting._renderForTest(interval: 1)
        let going = steppedEdges(shown, in: margin, without: empty) { rig.turnOff() }.compactMap { $0 }
        #expect(going == going.sorted(), "down through \(going)")
        #expect((Set(going).count > 4) == (!reduceMotion && Self.macAllowsSlides), "down through \(going)")
        try await checkFrames()
        let travel = reduceMotion ? 0 : height
        #expect(places.allSatisfy { (atRest...(atRest + travel)).contains($0) }, "text at \(places.sorted())")
        #expect(shown.strip == nil)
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
        func checkFrames() async {
            for (y, now) in await frames({ (shown.strip?.frame, shown.hosting.fittingSize.height) }) {
                if let y { places.insert(y.minY - now) }
                heights.insert(now)
            }
        }
        try await rig.failSetup(.offline)
        await checkFrames()
        rig.turnOff()
        await checkFrames()
        #expect(places.count == 1, "seen at \(places.sorted())")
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
            await waitUntil("the least time and the download") {
                rig.stripClock.sleeperCount == 1 && rig.downloader.started == started + 1
            }
            let downloading = shown.render()
            let old = failed.ink(inLowest: height, notIn: downloading), new = downloading.ink(inLowest: height, notIn: failed)
            #expect(failed.shows(old) && downloading.shows(new) && !downloading.shows(old) && !failed.shows(new))
            both += pictures.filter { $0.shows(old) && $0.shows(new) }.count
            inBetween += pictures.filter { !$0.isSame(as: failed) && !$0.isSame(as: downloading) }.count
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

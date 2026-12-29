//
//  StemsSettingsSectionTests.swift
//  HomeRecTests
//
//  What Settings shows and says about stems, and what its buttons do, on the
//  view itself. What each action does to the model and the queue is in
//  `StemsStatusWiringTests`; how it looks is in `StemsSettingsSectionSnapshots`.
//

import AppKit
import Combine
import Observation
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsSettingsSectionTests {
    typealias Scene = StemsSettingsRig.Scene

    // MARK: - What is on show

    private static let on = "button On (Microphone recordings and recordings under 10 seconds aren't split.)"
    private static let onSelected = on.replacing("On (", with: "On selected (")

    /// The group's value, then everything under its heading in reading order,
    /// which is also the order the Tab key goes in.
    private static func expected(_ scene: Scene) -> [String]? {
        func failed(_ problem: String) -> [String] {
            [problem, "button Off", onSelected, "text \(problem)", "button Try again (Downloads the model again)"]
        }
        return switch scene {
        case .hidden: nil
        case .off: ["Off", "button Off selected", on]
        case .consent: [
            "Off. Download available, 84.3 megabytes", "button Off selected", on,
            "text Splits each new recording into vocals, drums, bass and other, on this Mac.",
            "text MIT license",
            "button Read the terms (Opens in your browser)", "button Download 84.3 megabytes",
        ]
        case .waitingForRecording: [
            "Downloads after this recording", "button Off", onSelected, "text Downloads after this recording",
            "button Cancel download",
        ]
        case .downloading: [
            "Downloading, 30 percent", "button Off", onSelected, "text Downloading, 30 percent", "button Cancel download",
        ]
        case .settingUp: ["Setting up", "button Off", onSelected, "text Setting up"]
        case .on: ["On", "button Off", onSelected]
        case .downloadFailed: failed("Download failed")
        case .noConnection: failed("No internet connection")
        case .notEnoughSpace: failed("Not enough disk space")
        case .notKnownYet: ["", "button Off dimmed", on.replacing("On (", with: "On dimmed (")]
        }
    }

    @Test("Every state: what is lit, what is offered, and what VoiceOver says", arguments: Scene.allCases)
    func everyState(scene: Scene) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        let stems = shown.stems()
        #expect(stems.map { [$0.value] + $0.children.dropFirst().map(\.summary) } == Self.expected(scene))
        #expect(stems == nil || stems?.children.first?.label == "stems")
        #expect(shown.group("Recording format") != nil)
        // Where there are stems, the recorder's own Save to menu has this.
        #expect((shown.group("Save location") != nil) == (scene == .hidden))
    }

    @Test("Without stems, Settings holds format and save location")
    func withoutStems() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig, stems: false)
        #expect(shown.read().children.map(\.label) == ["Recording format", "Save location"])
    }

    @Test("A Mac that can't split stems has the Settings of an app without them")
    func hiddenIsAsWithoutStems() async throws {
        let rig = try await StemsSettingsRig.showing(.hidden)
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig), without = HostedSettings(rig, stems: false)
        #expect(shown.read().children.map(\.label) == ["Recording format", "Save location"])
        #expect(shown.read().descendants.map(\.summary) == without.read().descendants.map(\.summary))
        #expect(shown.size == without.size)
    }

    @Test("The gear's hint names what the popover holds")
    func gearHint() async throws {
        func hint(_ stems: StemsStatusModel?, _ rig: StemsSettingsRig) -> String? {
            let shown = HostedSettings(AnyView(SettingsPopover(stems: stems).environmentObject(rig.recorder)))
            return shown.read().descendants.first { $0.label == "Settings" }?.hint
        }
        for (scene, expected) in [(Scene.off, "Recording format and stems"),
                                  (.hidden, "Recording format and save location")] {
            let rig = try await StemsSettingsRig.showing(scene)
            defer { rig.cleanUp() }
            #expect(hint(rig.status, rig) == expected)
            #expect(hint(nil, rig) == "Recording format and save location")
        }
    }

    // MARK: - The buttons

    @Test("On asks, the terms open, Off declines, Download starts and the ✕ stops")
    func buttons() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        try shown.press("On")
        try shown.press("Read the terms")
        #expect(rig.openedURLs == [StemsSettingsRig.entry.licence.url])
        #expect(!rig.isOn)
        try shown.press("Off")
        #expect(shown.stems()?.value == "Off")

        try shown.press("On")
        try shown.press("Download 84.3 megabytes")
        // In the same turn: what was agreed to is on, whatever the network does.
        #expect(shown.stems()?.value == "Downloading, 0 percent")
        #expect(rig.isOn)
        await waitUntil("the download") { rig.downloader.started == 1 }
        try shown.press("Cancel download")
        #expect(shown.stems()?.value == "Off")
        #expect(!rig.isOn)
    }

    @Test("While a download waits for a recording, Off and the ✕ both end the wait", arguments: ["Off", "Cancel download"])
    func waitingCanBeEnded(button: String) async throws {
        let rig = try await StemsSettingsRig.showing(.consent)
        defer { rig.cleanUp() }
        rig.isFileClosed.send(false)
        let shown = HostedSettings(rig)
        try shown.press("Download 84.3 megabytes")
        #expect(shown.stems()?.value == "Downloads after this recording")
        #expect(rig.isOn)
        await settle()
        try shown.press(button)
        #expect(shown.stems()?.value == "Off")
        #expect(!rig.isOn && rig.models.state == .notInstalled)
        rig.isFileClosed.send(true)
        await settle()
        #expect(rig.downloader.started == 0)
    }

    @Test("Try again downloads again")
    func tryAgain() async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        try shown.press("Try again")
        #expect(shown.stems()?.value == "Downloading, 0 percent")
        await waitUntil("the second download") { rig.downloader.started == 2 }
    }

    // MARK: - Closing

    /// The browser that shows the terms comes forward, which closes Settings.
    @Test("Consent is still there after the terms were read, once, and closes with Settings otherwise")
    func consentOutlivesReadingTheTerms() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        var isAsking: Bool { if case .consent = rig.status.settings(in: .settings) { true } else { false } }

        rig.status.chooseOn(in: .settings)
        rig.status.placeDidClose(.settings)
        #expect(!isAsking)

        rig.status.chooseOn(in: .settings)
        rig.status.openTerms()
        rig.status.placeDidClose(.settings)
        #expect(isAsking)
        #expect(!rig.isOn && rig.downloader.started == 0)
        rig.status.placeDidClose(.settings)
        #expect(!isAsking, "the user came back and closed it")

        // Declined after reading: the next consent closes like any other.
        rig.status.chooseOn(in: .settings)
        rig.status.openTerms()
        rig.status.chooseOff(in: .settings)
        rig.status.chooseOn(in: .settings)
        rig.status.placeDidClose(.settings)
        #expect(!isAsking)
    }

    private struct Presenter: View {
        let isShown: Bool
        let isOpen: Bool
        let closed: () -> Void
        var body: some View {
            if isShown { Color.clear.frame(width: 10, height: 10).onPopoverClose(isPresented: isOpen, perform: closed) }
        }
    }

    /// The signals SwiftUI gives, without a popover: that they are the ones a
    /// real popover gives, and that consent closes then, is in
    /// `StemsSettingsSectionPopoverTests`.
    @Test("A popover's close is heard once, however it closes")
    func closeIsHeardOnce() {
        var closes = 0
        func present(isShown: Bool = true, isOpen: Bool) -> AnyView {
            AnyView(Presenter(isShown: isShown, isOpen: isOpen) { closes += 1 })
        }
        let shown = HostedSettings(present(isOpen: false))
        shown.show(present(isOpen: true))
        #expect(closes == 0)
        shown.show(present(isOpen: false))
        #expect(closes == 1, "the gear, a click outside or Escape")
        shown.show(present(isShown: false, isOpen: false))
        #expect(closes == 1, "it was closed already")

        shown.show(present(isOpen: true))
        shown.show(present(isShown: false, isOpen: true))
        #expect(closes == 2, "a take began")
    }

    // MARK: - Layout

    @Test("The popover grows and shrinks with the section, and the chips stay put")
    func growsDownwards() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        let off = shown.size
        /// Also as they are while the popover is still on its way.
        func chips() throws -> [CGRect] {
            let now = try #require(shown.stems()).children.prefix(3).map(shown.position)
            for height in [off.height, off.height + 60] {
                #expect(try #require(shown.stems(height: height)).children.prefix(3).map(shown.position) == now)
            }
            return now
        }
        let start = try chips()

        rig.status.chooseOn(in: .settings)
        #expect(try chips() == start)
        #expect(shown.size.width == off.width)
        #expect(shown.size.height > off.height + 100)

        await rig.startDownload(reaching: 0.34)
        #expect(try chips() == start)
        #expect(shown.size == CGSize(width: off.width, height: off.height + 28))

        rig.status.chooseOff(in: .settings)
        #expect(try chips() == start)
        #expect(shown.size == off)
    }

    /// Nothing is cut off, and nothing is too small to click.
    @Test("Everything fits inside the popover, and every target is at least 28 pt high", arguments: Scene.allCases)
    func everythingFits(scene: Scene) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        #expect(shown.size.width == 250)
        let inside = CGRect(origin: .zero, size: shown.size).insetBy(dx: GlassSpacing.m, dy: GlassSpacing.xl)
        for element in shown.stems()?.children ?? [] {
            let frame = shown.position(of: element)
            #expect(inside.contains(frame), "\(element.summary) at \(frame)")
            if element.isButton { #expect(min(frame.width, frame.height) >= 28, "\(element.summary) at \(frame)") }
        }
    }

    /// The longest status, and the one with the least room beside its ✕. Cut
    /// off, it would have a frame that fits all the same.
    @Test("The words of a download that waits are whole beside the ✕, in both places", arguments: StemsPlace.allCases)
    func waitingWordsAreWhole(place: StemsPlace) async throws {
        let words = "Downloads after this recording"
        let rig = try await StemsSettingsRig.showing(.waitingForRecording)
        defer { rig.cleanUp() }
        let shown = place == .settings ? HostedSettings(rig)
            : HostedSettings(AnyView(StemsWindowController.section(rig.status, notNow: {}).homeRecTheme()))
        #expect(shown.size.width == 250)
        let whole = NSHostingView(rootView: Text(words).glassText(.meta).fixedSize().homeRecTheme()).fittingSize.width
        let text = try #require(shown.stems()?.children.first { $0.label == words || $0.value == words })
        #expect(text.frame.width >= whole - 0.5, "\(text.frame.width) of \(whole)")
    }

    /// A model's own sentence may be longer than the design's.
    @Test("Long terms wrap: whole, no wider, and also before the popover has grown")
    func longTermsWrap() async throws {
        let terms = "Uses a model with a long name by a maker with a longer one. "
            + "Free for any use, commercial use included, as long as the maker is named wherever the result is shared."
        let rig = try await StemsSettingsRig(offering: StemsSettingsRig.entry(terms: terms))
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        let before = shown.size
        let whole = NSHostingView(rootView: Text(terms).glassText(.captionSmall).frame(width: 214)
            .fixedSize(horizontal: false, vertical: true)).fittingSize.height
        rig.status.chooseOn(in: .settings)
        for height in [before.height, nil] {
            let text = try #require(shown.stems(height: height)?.children.first { $0.value == terms })
            #expect(abs(shown.position(of: text).height - whole) < 1)
        }
        #expect(shown.size.width == before.width)
    }

    // MARK: - Redrawing

    /// A body is only run here for what it reads: views further in are not.
    @Test("A percent of the download redraws the section, not the popover around it")
    func percentRedrawsOnlyTheSection() async throws {
        let rig = try await StemsSettingsRig.showing(.downloading)
        defer { rig.cleanUp() }
        var redrawn: Set<String> = []
        func watch(_ name: String, _ body: () -> Void) {
            withObservationTracking(body) { MainActor.assumeIsolated { _ = redrawn.insert(name) } }
        }
        watch("button") { _ = SettingsPopover(stems: rig.status).body }
        watch("popover") { _ = SettingsPopoverContent(stems: rig.status).body }
        watch("choice") { _ = StemsOrSaveLocationSection(stems: rig.status).body }
        watch("section") { _ = StemsSettingsSection(stems: rig.status, place: .settings).body }
        rig.downloader.reach(0.35, of: StemsSettingsRig.entry)
        #expect(rig.status.settings.text == "downloading 35%")
        #expect(redrawn == ["choice", "section"])
    }
}

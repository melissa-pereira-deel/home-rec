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

    /// The panel in one of its places, at the size it asks for.
    private func panel(_ status: StemsStatusModel, _ rig: StemsSettingsRig, in place: StemsPlace) -> HostedSettings {
        place == .settings
            ? HostedSettings(AnyView(SettingsPopoverContent(stems: status).homeRecTheme().environmentObject(rig.recorder)))
            : HostedSettings(AnyView(StemsWindowController.section(status, notNow: {}).homeRecTheme()))
    }

    // MARK: - What is on show

    private static let label = "Split new recordings into stems"
    private static let adds = "text Adds 4 files: vocals, drums, bass, other."
    private static let recordingsNotSplit = "Microphone recordings and recordings under 10 seconds aren't split."

    /// The label or the switch, then what is under it, in reading order, which
    /// is also the order the Tab key goes in.
    private static func expected(_ scene: Scene) -> [String]? {
        func on(_ rest: String..., tooltip: String = recordingsNotSplit) -> [String] {
            ["switch \(label) on (\(tooltip))"] + rest
        }
        let tryAgain = "button Try again (Downloads the model again)"
        let stops = "Turning this off stops the download."
        return switch scene {
        case .hidden: nil
        case .notKnownYet: ["text \(label)", adds]
        case .off: ["text \(label)", adds, "button Set up…"]
        case .offModelHere: ["switch \(label) off (\(recordingsNotSplit))", adds]
        case .consent: [
            "text \(label)", adds, "text Microphone recordings aren't split.",
            "text Model by [maker]", "text Runs on this Mac. Learned from [training data].",
            "button MIT license, stated by the publisher (Opens in your browser)",
            "button Agree and download 48 megabytes", "button Not now",
        ]
        case .waitingForRecording: on("text Downloads after this recording", tooltip: stops)
        case .downloading: on("text Downloading, 30 percent", tooltip: stops)
        case .settingUp: on("text Setting up")
        case .on: on("text Installed Model by [its maker]", "button Terms (Opens in your browser)")
        case .onOldReceipt: on(adds)
        case .downloadFailed: on("text Model didn't download", tryAgain)
        case .notWorking: on("text Model not working", tryAgain)
        case .noConnection: on("text No internet connection", tryAgain)
        case .notEnoughSpace:
            on("text Not enough disk space", "text Stems need 224 MB free, plus room for your next recording.", tryAgain)
        case .downloadNotAvailable: on("text Model not available", "text Check for an update to Home Rec.")
        }
    }

    @Test("Every state: what is on, what is offered, and what VoiceOver says", arguments: Scene.allCases)
    func everyState(scene: Scene) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        #expect((shown.stems() == nil) == (scene == .hidden))
        #expect(shown.spoken == Self.expected(scene) ?? [])
        #expect(shown.group("Recording format") != nil)
        // Where there are stems, the recorder's own Save to menu has this.
        #expect((shown.group("Save location") != nil) == (scene == .hidden))
    }

    /// What is spoken is not what is drawn, and only the first is in the
    /// elements above.
    nonisolated static let drawnWords: [(Scene, String, String?)] = [
        (.waitingForRecording, "Downloads after this recording", nil), (.downloading, "Downloading 34%", nil),
        (.settingUp, "Setting up…", nil), (.downloadFailed, "Model didn't download", nil),
        (.notWorking, "Model not working", nil), (.noConnection, "No connection", nil),
        (.notEnoughSpace, "Not enough space", "Stems need 224\u{a0}MB free, plus room for your next recording."),
        (.downloadNotAvailable, "Model not available", "Check for an update to Home Rec."),
    ]

    @Test("The status on show is in the approved words, pixel for pixel", arguments: drawnWords, StemsPlace.allCases)
    func drawnStatus(_ row: (Scene, String, String?), place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(row.0)
        defer { rig.cleanUp() }
        func draw(_ view: some View) async -> [Data] {
            let shown = await UnseenSurface(view.padding(GlassSpacing.xl).background(Color(glassHex: 0x26282E)).homeRecTheme())
            defer { shown.close() }
            // The second is 2 points under the first, as in the terms, and may
            // be two lines long.
            return shown.render().part(CGRect(x: GlassSpacing.xl, y: GlassSpacing.xl + 28, width: 244,
                                              height: row.2 == nil ? 14 : row.0 == .notEnoughSpace ? 44 : 30))
        }
        func line(_ words: String, _ second: String?) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(width: 244, height: 28)
                Text(words).monospacedDigit()
                    .glassText(.captionSmall, color: rig.status.settings.isFailure ? .textPrimary : .textSecondary)
                if let second {
                    Text(second).monospacedDigit().glassText(.captionSmall, color: .textSecondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 2)
                }
            }
            .frame(width: 244, alignment: .leading)
        }
        let drawn = await draw(StemsSettingsSection(stems: rig.status, place: place))
        #expect(await draw(line(row.1, row.2)) == drawn)
        let others = [(row.1 + ".", row.2)] + (row.2.map { [(row.1, $0 + ".")] } ?? [])
        for other in others {
            #expect(await draw(line(other.0, other.1)) != drawn, "the comparison can't tell words apart")
        }
    }

    @Test("The terms step has the entry's own facts, in order, in the place that asks; the other shows the state",
          arguments: StemsPlace.allCases)
    func termsStep(place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        rig.status.chooseOn(in: place)
        for shownIn in StemsPlace.allCases {
            #expect(panel(rig.status, rig, in: shownIn).spoken == Self.expected(shownIn == place ? .consent : .off))
        }

        // From the entry, and from nowhere else.
        let other = ModelEntry(
            id: "other", version: "2.0.0", contract: ModelContract.cacSTFTHTDemucsV1, displayName: "Another Model",
            url: URL(string: "https://example.com/other.aar")!, archiveBytes: 1_200_000_000,
            archiveSHA256: ModelFixtures.sha("b"), installedBytes: 2_000_000_000,
            licence: ModelLicence(statement: "Other license", url: URL(string: "https://example.com/other")!, termsHash: "t"),
            publisher: "Someone Else", trainingData: "other songs")
        let another = try await StemsSettingsRig(offering: other)
        defer { another.cleanUp() }
        another.status.chooseOn(in: place)
        #expect(panel(another.status, another, in: place).spoken.dropFirst(3) == [
            "text Another Model by Someone Else", "text Runs on this Mac. Learned from other songs.",
            "button Other license, stated by the publisher (Opens in your browser)",
            "button Agree and download 1.2 gigabytes", "button Not now",
        ])
    }

    /// Not a tooltip: that is found only by who rests the pointer there.
    @Test("A file that is gone has no Try again, and a line of its own says what helps, once",
          arguments: StemsPlace.allCases)
    func missingFileOffersNoRetry(place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(.downloadNotAvailable)
        defer { rig.cleanUp() }
        let shown = panel(rig.status, rig, in: place).panel()
        #expect(!shown.contains { $0.isButton })
        #expect(shown.first { $0.isSwitch }?.isOn == true)
        #expect(shown.dropFirst().map(\.summary)
                == ["text Model not available", "text Check for an update to Home Rec."])
        #expect(!shown.contains { $0.hint.contains("update") })
        #expect(rig.status.tryDownloadAgain(in: place) == nil)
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

    @Test("Set up… asks, Not now declines, the link opens the terms, Download starts, and the switch stops it")
    func buttons() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        try shown.press("Set up…")
        try shown.press("MIT license, stated by the publisher")
        #expect(rig.openedURLs == [StemsSettingsRig.entry.licence.url])
        try shown.press("Not now")
        #expect(shown.spoken == Self.expected(.off))
        #expect(rig.preferenceWrites.isEmpty)

        try shown.press("Set up…")
        try shown.press(StemsSettingsRig.download)
        // In the same turn: what was agreed to is on, whatever the network does.
        #expect(shown.spoken.last == "text Downloading, 0 percent")
        #expect(rig.isOn)
        await waitUntil("the download") { rig.downloader.started == 1 }
        try shown.pressSwitch()
        #expect(shown.spoken == Self.expected(.off))
        #expect(!rig.isOn)
    }

    @Test("With a model here the switch turns Stems on and off at once, and Terms opens the installed model's")
    func switchWithAModel() async throws {
        let rig = try await StemsSettingsRig.showing(.offModelHere)
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        try shown.pressSwitch()
        #expect(rig.isOn && shown.spoken == Self.expected(.on))
        try shown.press("Terms")
        #expect(rig.openedURLs == [URL(string: "https://example.com/installed-terms")])
        try shown.pressSwitch()
        #expect(!rig.isOn && shown.spoken == Self.expected(.offModelHere))
    }

    @Test("While a download waits for a recording, the switch ends the wait")
    func waitingCanBeEnded() async throws {
        let rig = try await StemsSettingsRig.showing(.consent)
        defer { rig.cleanUp() }
        rig.isFileClosed.send(false)
        let shown = HostedSettings(rig)
        try shown.press(StemsSettingsRig.download)
        #expect(shown.spoken == Self.expected(.waitingForRecording))
        #expect(rig.isOn)
        await settle()
        try shown.pressSwitch()
        #expect(shown.spoken == Self.expected(.off))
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
        #expect(shown.spoken.last == "text Downloading, 0 percent")
        await waitUntil("the second download") { rig.downloader.started == 2 }
    }

    /// The system's switch takes clicks only on the 16 points it draws, from 6
    /// to 22; what is behind it has the rest of the row.
    @Test("The switch takes clicks on all of its 28 points, and is on again when Off asks first",
          arguments: StemsPlace.allCases, [1.0, 5, 7, 14, 21, 23, 27])
    func switchTakesAllItsHeight(place: StemsPlace, down: CGFloat) async throws {
        let rig = try await StemsSettingsRig.showing(.offModelHere)
        defer { rig.cleanUp() }
        let shown = await UnseenSurface(StemsSettingsSection(stems: rig.status, place: place)
            .padding(GlassSpacing.xl).homeRecTheme())
        defer { shown.close() }
        let frame = try #require(shown.toggle).frame
        let row = CGRect(x: frame.minX, y: GlassSpacing.xl, width: frame.width, height: 28)
        #expect(row.insetBy(dx: 0, dy: -0.6).contains(frame))
        let place = CGPoint(x: row.midX, y: row.minY + down)
        let isOnSwitch = (6...22).contains(down)
        func click() async {
            #expect(shown.isSwitchClicked(at: place) == isOnSwitch)
            if isOnSwitch { await shown.pressSwitch() } else { await shown.click(at: place) }
        }
        await click()
        #expect(rig.isOn && shown.toggle?.isOn == true)

        try await rig.finishTakes()
        await shown.update()
        await click()
        #expect(rig.status.step?.kind == .offQuestion)
        #expect(rig.isOn && shown.toggle?.isOn == true, "off before the answer")
    }

    // MARK: - The look

    /// The buttons that stand alone, and the one beside Keep on.
    nonisolated static let quiet: [(Scene, String)] = [
        (.off, "Set up…"), (.noConnection, "Try again"), (.consent, "Not now"), (.on, "Turn off"),
    ]

    @Test("Only the answer that is advised has a light fill, and every label can be read", arguments: quiet)
    func onlyTheAnswerIsLight(_ button: (Scene, String)) async throws {
        let rig = try await StemsSettingsRig.showing(button.0)
        defer { rig.cleanUp() }
        if button.0 == .on {
            try await rig.finishTakes(2)
            rig.status.chooseOff(in: .settings)
        }
        let shown = await UnseenSurface(StemsSettingsSection(stems: rig.status, place: .settings)
            .padding(GlassSpacing.xl).background(Color(glassHex: 0x26282E)).homeRecTheme())
        defer { shown.close() }
        let drawn = shown.render(), ground = drawn.luminance(at: CGPoint(x: 4, y: 4))
        func measure(_ label: String) throws -> (fill: Double, ink: Double) {
            let frame = try #require(shown.element(label)).frame
            // Between the end of the capsule and the first letter.
            let fill = drawn.luminance(at: CGPoint(x: frame.minX + 8, y: frame.midY))
            return (contrast(fill, ground), drawn.strongestContrast(with: fill, in: frame.insetBy(dx: 12, dy: 7)))
        }
        let quiet = try measure(button.1)
        #expect(quiet.fill < 1.6, "\(button.1) is \(quiet.fill):1 on the panel")
        #expect(quiet.ink >= 4.5, "\(button.1) reads at \(quiet.ink):1")
        switch button.0 {
        case .off, .noConnection:
            #expect(quiet.fill > 1.1, "alone, it needs a plate to look like a button")
        default:
            let answer = try measure(button.0 == .on ? "Keep on" : StemsSettingsRig.download)
            #expect(answer.fill > 10 && answer.ink >= 4.5, "\(answer)")
        }
    }

    // MARK: - Closing

    /// The browser that shows the terms comes forward, which closes Settings.
    @Test("Consent is still there after the terms were read, once, and closes with Settings otherwise")
    func consentOutlivesReadingTheTerms() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        var isAsking: Bool { rig.status.entryAskedAbout(in: .settings) != nil }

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

    /// The rows with the label's ink, from its tallest letter to its lowest. Its
    /// element is no help: where there is a switch, that speaks for it.
    private func drawnLabel(_ rig: StemsSettingsRig, in place: StemsPlace) async throws -> ClosedRange<CGFloat> {
        let view = place == .settings
            ? AnyView(SettingsPopoverContent(stems: rig.status).environmentObject(rig.recorder))
            : StemsWindowController.section(rig.status, notNow: {})
        let shown = await UnseenSurface(view.background(Color(glassHex: 0x26282E)).homeRecTheme())
        defer { shown.close() }
        // Under the formats, and left of the switch.
        let top = place == .settings ? try #require(shown.element("M4A")).frame.maxY : 0
        let area = CGRect(x: GlassSpacing.xl, y: top, width: 170, height: 60)
        return try #require(shown.render().firstInk(in: area))
    }

    /// The label's row and the line under it, from the top of Settings or of
    /// the window. Not of the panel's group, whose frame begins at whatever is
    /// first in it.
    private func top(_ shown: HostedSettings, height: CGFloat? = nil) throws -> (label: CGFloat, line: CGFloat) {
        let panel = shown.panel(height: height)
        // Where there is a switch it is as high as the row; the label isn't.
        let first = try #require(panel.first), line = try #require(panel.dropFirst().first)
        return (shown.position(of: first).midY, shown.position(of: line).minY)
    }

    private nonisolated static let shownScenes = Scene.allCases.filter { $0 != .hidden }

    @Test("The label and the line under it are in the same place in every state, and Settings is 280 wide",
          arguments: StemsPlace.allCases)
    func linesStayPut(place: StemsPlace) async throws {
        var tops: [String: [CGFloat]] = [:]
        func measure(_ name: String, _ rig: StemsSettingsRig) async throws {
            let shown = panel(rig.status, rig, in: place)
            let found = try top(shown)
            let label = try await drawnLabel(rig, in: place)
            tops[name] = [label.lowerBound, label.upperBound] + [found.label, found.line].map { ($0 * 2).rounded() / 2 }
            #expect(shown.size.width == 280, "\(name)")
        }
        for scene in Self.shownScenes {
            let rig = try await StemsSettingsRig.showing(scene)
            defer { rig.cleanUp() }
            // The one scene that asks does it in Settings.
            if scene == .consent { rig.status.chooseOn(in: place) }
            try await measure(scene.rawValue, rig)
            guard scene == .on else { continue }
            try await rig.finishTakes(2)
            rig.status.chooseOff(in: place)
            try await measure("off question", rig)
        }
        #expect(tops.count == Self.shownScenes.count + 1)
        #expect(Set(tops.values).count == 1, "\(tops)")
    }

    @Test("Without stems Settings is 250 wide, and the gear says what it said", arguments: [true, false])
    func settingsKeepsItsWidth(isHidden: Bool) async throws {
        let rig = try await StemsSettingsRig.showing(.hidden)
        defer { rig.cleanUp() }
        #expect(HostedSettings(rig, stems: isHidden).size.width == 250)
        let gear = HostedSettings(AnyView(SettingsPopover(stems: isHidden ? rig.status : nil).environmentObject(rig.recorder)))
        #expect(gear.read().descendants.first { $0.label == "Settings" }?.hint == "Recording format and save location")
    }

    @Test("The popover grows and shrinks with the panel, whose top stays put meanwhile")
    func growsDownwards() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        let off = shown.size
        /// Also as they are while the popover is still on its way.
        func place() throws -> [CGFloat] {
            func measure(_ height: CGFloat?) throws -> [CGFloat] {
                let found = try top(shown, height: height)
                return [found.label, found.line].map { ($0 * 2).rounded() / 2 }
            }
            let now = try measure(nil)
            for height in [off.height, off.height + 60] { #expect(try measure(height) == now) }
            return now
        }
        let start = try place()

        rig.status.chooseOn(in: .settings)
        #expect(try place() == start)
        #expect(shown.size.width == off.width)
        #expect(shown.size.height > off.height + 60)

        await rig.startDownload(reaching: 0.34)
        #expect(try place() == start)
        // Without Set up… and the 10 points above it.
        #expect(shown.size == CGSize(width: off.width, height: off.height - 38))

        rig.status.chooseOff(in: .settings)
        #expect(try place() == start)
        #expect(shown.size == off)
    }

    /// Not a tooltip, as for the missing file: how much space to make is what
    /// the user has to know before pressing Try again.
    @Test("The space that is needed is on show under the failure, before Try again, and spoken once",
          arguments: StemsPlace.allCases)
    func neededSpaceIsOnShow(place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(.notEnoughSpace)
        defer { rig.cleanUp() }
        let shown = panel(rig.status, rig, in: place)
        let elements = shown.panel()
        #expect(elements.dropFirst().map { $0.summary.replacing("\u{a0}", with: " ") } == [
            "text Not enough disk space", "text Stems need 224 MB free, plus room for your next recording.",
            "button Try again (Downloads the model again)",
        ])
        #expect(!elements.contains { $0.hint.contains("free") })
        let frames = elements.dropFirst().map(shown.position)
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.maxY <= $1.minY }, "\(frames)")
    }

    @Test("The line that says what helps is under the failure: 16 points more, and nothing above it moves",
          arguments: StemsPlace.allCases)
    func adviceGrowsDownwards(place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(.downloading)
        defer { rig.cleanUp() }
        let shown = place == .settings ? HostedSettings(rig) : panel(rig.status, rig, in: place)
        let before = shown.size
        func tops(_ height: CGFloat? = nil) throws -> [CGFloat] {
            let found = try top(shown, height: height)
            return [found.label, found.line].map { ($0 * 2).rounded() / 2 }
        }
        let start = try tops()

        rig.downloader.end(.failure(.withdrawn))
        await waitUntil("the failure") { rig.status.settings.isFailure }
        // Also while the popover is still on its way. The window is never on its
        // way: it gets its height with its content.
        for height in place == .settings ? [before.height, nil] : [nil] {
            let now = try tops(height)
            #expect(now == start, "\(String(describing: height))")
        }
        #expect(shown.size == CGSize(width: before.width, height: before.height + 16))
        let lines = shown.panel().dropFirst().map(shown.position)
        let failure = try #require(lines.first), advice = try #require(lines.dropFirst().first)
        #expect(advice.minX == failure.minX && abs(advice.minY - failure.maxY - 2) <= 0.5, "\(lines)")
    }

    /// Nothing is cut off, and nothing is too small to click.
    @Test("Everything fits inside the panel, and every target is at least 28 pt high",
          arguments: shownScenes, StemsPlace.allCases)
    func everythingFits(scene: Scene, place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        if scene == .consent { rig.status.chooseOn(in: place) }
        let shown = panel(rig.status, rig, in: place)
        // What can be clicked may reach a little into the space around.
        let inside = CGRect(origin: .zero, size: shown.size).insetBy(dx: GlassSpacing.xl - 1, dy: 0)
        for element in shown.panel() {
            let frame = shown.position(of: element)
            #expect(inside.contains(frame), "\(element.summary) at \(frame)")
            if element.isButton { #expect(min(frame.width, frame.height) >= 28, "\(element.summary) at \(frame)") }
        }
    }

    /// Cut off, or wrapped, it would have a frame that fits all the same.
    @Test("The words of a download that waits are whole, on one line, with room to spare", arguments: StemsPlace.allCases)
    func waitingWordsAreWhole(place: StemsPlace) async throws {
        let words = "Downloads after this recording"
        let rig = try await StemsSettingsRig.showing(.waitingForRecording)
        defer { rig.cleanUp() }
        let shown = panel(rig.status, rig, in: place)
        let whole = NSHostingView(rootView: Text(words).glassText(.captionSmall).fixedSize().homeRecTheme()).fittingSize
        let text = try #require(shown.panel().first { $0.label == words || $0.value == words })
        #expect(text.frame.width >= whole.width - 0.5 && text.frame.height <= whole.height + 0.5)
        #expect(whole.width <= StemsSettingsSection.width - 40, "\(whole.width) wide")
    }

    /// Both belong in one row. Not now goes under Download only
    /// where they don't fit, and neither is ever cut off.
    @Test("Download and Not now fit in one row, also with a size in gigabytes; with a longer one Not now is under it",
          arguments: [(Int64(48_000_000), true), (1_200_000_000, true), (999_900_000, false)])
    func answersFit(bytes: Int64, areInOneRow: Bool) async throws {
        let rig = try await StemsSettingsRig(offering: StemsSettingsRig.entry(bytes: bytes))
        defer { rig.cleanUp() }
        rig.status.chooseOn(in: .settings)
        let shown = HostedSettings(rig)
        let answers = shown.panel().suffix(2).map(shown.position)
        let download = try #require(answers.first), notNow = try #require(answers.last)
        #expect((download.minY == notNow.minY) == areInOneRow, "\(answers)")
        #expect(areInOneRow ? notNow.minX > download.maxX : notNow.minY >= download.maxY)
        for frame in answers {
            #expect(frame.minX >= GlassSpacing.xl - 0.5 && frame.maxX <= 280 - GlassSpacing.xl + 0.5, "\(answers)")
        }
        let whole = NSHostingView(rootView: GlassPillButton(StemsCopy.download(bytes: bytes), size: .mini) {}.homeRecTheme())
        #expect(download.width >= whole.fittingSize.width - 0.5)
    }

    /// A publisher may name a licence in more words than the design's.
    @Test("A long licence and a long name wrap: whole, no wider, and also before the popover has grown")
    func longTermsWrap() async throws {
        let license = "Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International"
        let rig = try await StemsSettingsRig(offering: StemsSettingsRig.entry(terms: license))
        defer { rig.cleanUp() }
        let shown = HostedSettings(rig)
        let before = shown.size
        let words = "\(license), stated by the publisher"
        let whole = NSHostingView(rootView: Text(words).underline().glassText(.captionSmall).frame(width: 244)
            .fixedSize(horizontal: false, vertical: true).homeRecTheme()).fittingSize.height
        rig.status.chooseOn(in: .settings)
        for height in [before.height, nil] {
            let link = try #require(shown.panel(height: height).first { $0.label == words })
            #expect(shown.position(of: link).height >= whole - 1)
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
        #expect(rig.status.settings.text == "Downloading 35%")
        #expect(redrawn == ["choice", "section"])
    }
}

/// WCAG's contrast of two luminances.
private func contrast(_ one: Double, _ other: Double) -> Double {
    (max(one, other) + 0.05) / (min(one, other) + 0.05)
}

private extension RenderedSurface {
    /// The first unbroken run of rows, in points, with something light in them.
    func firstInk(in area: CGRect) -> ClosedRange<CGFloat>? {
        let ground = luminance(at: area.origin)
        func hasInk(_ y: CGFloat) -> Bool { strongestContrast(with: ground, in: CGRect(x: area.minX, y: y, width: area.width, height: 0.5)) > 3 }
        let rows = Array(stride(from: area.minY.rounded(.up), to: area.maxY, by: 0.5))
        guard let first = rows.firstIndex(where: hasInk) else { return nil }
        let last = rows[first...].firstIndex { !hasInk($0) } ?? rows.endIndex
        return rows[first]...rows[last - 1]
    }

    /// WCAG's relative luminance of the pixel at a point.
    func luminance(at place: CGPoint) -> Double {
        guard let data = rep.bitmapData else { return 0 }
        let pixel = data + Int(place.y * 2) * rep.bytesPerRow + Int(place.x * 2) * rep.samplesPerPixel
        func linear(_ channel: UInt8) -> Double {
            let value = Double(channel) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(pixel[0]) + 0.7152 * linear(pixel[1]) + 0.0722 * linear(pixel[2])
    }

    /// Of any pixel in the area, which is the middle of a letter's stroke.
    func strongestContrast(with luminance: Double, in area: CGRect) -> Double {
        var strongest = 1.0
        for y in stride(from: area.minY, to: area.maxY, by: 0.5) {
            for x in stride(from: area.minX, to: area.maxX, by: 0.5) {
                strongest = max(strongest, contrast(self.luminance(at: CGPoint(x: x, y: y)), luminance))
            }
        }
        return strongest
    }
}

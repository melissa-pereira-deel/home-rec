//
//  StemsAnnouncementTests.swift
//  HomeRecTests
//
//  What VoiceOver says about Stems by itself, with every window closed: that it
//  is said once, and what is never said. The words here go into a list. Nothing
//  in the suite makes this Mac speak.
//

import Accessibility
import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsAnnouncementTests {

    private typealias Moment = StemsAnnouncement.Moment

    private static let entry = StemsSettingsRig.entry
    private static let twoWait = "2 recordings aren't split yet. If you turn this off, they can't be split later."
    private static let termsWait = "The stems terms are waiting in Settings, in the Home Rec window."

    private static func other(than place: StemsPlace) -> StemsPlace { place == .settings ? .window : .settings }

    /// Presses Download in `place`, and closes both places.
    private func agree(_ rig: StemsSettingsRig, in place: StemsPlace = .settings) async {
        let before = rig.downloader.started
        rig.status.chooseOn(in: place)
        rig.status.confirmDownload()
        for place in StemsPlace.allCases { rig.status.placeDidClose(place) }
        await waitUntil("the download") { rig.downloader.started == before + 1 }
    }

    private func fail(_ rig: StemsSettingsRig, with error: ModelDownloadError = .offline) async {
        rig.downloader.end(.failure(error))
        await waitUntil("the failure") { rig.status.settings.isFailure }
        await settle()
    }

    // MARK: - What is news

    nonisolated static let ends: [(StemsSettingsStatus, StemsAnnouncement?)] = [
        (.on(.ready), .setupFinished),
        (.on(.failed(.download)), .setupFailed(.download)),
        (.on(.failed(.notWorking)), .setupFailed(.notWorking)),
        (.on(.failed(.noConnection)), .setupFailed(.noConnection)),
        (.on(.failed(.notEnoughSpace(requiredBytes: 1))), .setupFailed(.notEnoughSpace(requiredBytes: 1))),
        (.on(.failed(.downloadNotAvailable)), .setupFailed(.downloadNotAvailable)),
        (.on(.waitingForRecording), nil), (.on(.downloading(StemsPercent(fraction: 0.5))), nil), (.on(.settingUp), nil),
        (.notKnownYet, nil), (.off, nil), (.hidden, nil),
    ]

    @Test("The end of a setup is news only if the user began one, whatever was on show before it", arguments: ends)
    func endOfASetup(status: StemsSettingsStatus, news: StemsAnnouncement?) {
        for (before, _) in Self.ends {
            let old = Moment(settings: before, awaitsSetup: true)
            #expect(StemsAnnouncement.due(from: old, to: Moment(settings: status, awaitsSetup: true)) == [news].compactMap { $0 })
            // While a recording's file is open.
            let held = Moment(settings: status, awaitsSetup: true, isSetupNewsHeld: true)
            #expect(StemsAnnouncement.due(from: old, to: held).isEmpty)
            #expect(held.isSetupStillToTell == (news != nil || Moment(settings: status, awaitsSetup: true).isSetupStillToTell))
            // As after a launch, or a warm-up.
            #expect(StemsAnnouncement.due(from: Moment(settings: before), to: Moment(settings: status)).isEmpty)
        }
        let isGoingOn: Set<String> = ["waiting", "downloading", "settingUp", "notKnownYet"]
        let name = switch status {
        case .on(.waitingForRecording): "waiting"
        case .on(.downloading): "downloading"
        case .on(.settingUp): "settingUp"
        case .notKnownYet: "notKnownYet"
        default: "over"
        }
        #expect(Moment(settings: status, awaitsSetup: true).isSetupStillToTell == isGoingOn.contains(name))
        #expect(!Moment(settings: status, isSetupNewsHeld: true).isSetupStillToTell)
    }

    @Test("The Off question is news each time Off asks it, in the same place or the other, and not when its number changes")
    func askedQuestion() {
        func moment(_ step: StemsStep?, asked times: Int, _ count: Int = 2, held: Bool = false) -> Moment {
            Moment(settings: .on(.ready), isSetupNewsHeld: held, step: step, unfinishedCount: count, timesOffAsked: times)
        }
        let inSettings = StemsStep(place: .settings, kind: .offQuestion), inWindow = StemsStep(place: .window, kind: .offQuestion)
        let terms = StemsStep(place: .settings, kind: .terms(Self.entry))
        for asked in [inSettings, inWindow] {
            for before in [nil, terms, inSettings, inWindow] {
                #expect(StemsAnnouncement.due(from: moment(before, asked: 1), to: moment(asked, asked: 2)) == [.offQuestion(count: 2)])
            }
            #expect(StemsAnnouncement.due(from: moment(nil, asked: 0), to: moment(asked, asked: 1, held: true)) == [.offQuestion(count: 2)])
            #expect(StemsAnnouncement.due(from: moment(asked, asked: 1), to: moment(asked, asked: 1, 1)).isEmpty)
            #expect(StemsAnnouncement.due(from: moment(asked, asked: 1), to: moment(nil, asked: 1)).isEmpty)
        }
        // Over before it could be shown: the last recording was just finished.
        #expect(StemsAnnouncement.due(from: moment(nil, asked: 0), to: moment(nil, asked: 1)).isEmpty)
        #expect(StemsAnnouncement.due(from: moment(nil, asked: 0), to: moment(terms, asked: 0)).isEmpty)
    }

    @Test("Terms that wait are news each time the browser closes Settings over them, and only Settings")
    func waitingTerms() {
        func moment(_ step: StemsStep?, hidden times: Int) -> Moment {
            Moment(settings: .off, isSetupNewsHeld: true, step: step, timesTermsHidden: times)
        }
        let terms = StemsStep(place: .settings, kind: .terms(Self.entry))
        for times in 0...1 {
            #expect(StemsAnnouncement.due(from: moment(terms, hidden: times), to: moment(terms, hidden: times + 1)) == [.termsWaitInSettings])
        }
        #expect(StemsAnnouncement.due(from: moment(terms, hidden: 1), to: moment(terms, hidden: 1)).isEmpty)
        for step in [nil, StemsStep(place: .window, kind: .terms(Self.entry)), StemsStep(place: .settings, kind: .offQuestion)] {
            #expect(!StemsAnnouncement.due(from: moment(terms, hidden: 0), to: moment(step, hidden: 1)).contains(.termsWaitInSettings))
        }
    }

    // MARK: - The end of a setup

    struct Failure: Sendable, CustomTestStringConvertible {
        let error: ModelDownloadError
        let words: String
        var testDescription: String { words }
    }

    nonisolated static let failures = [
        Failure(error: .other(.timeout), words: "Stems model didn't download."),
        Failure(error: .offline, words: "Stems model didn't download. No internet connection."),
        Failure(error: .noSpace(requiredBytes: 224_000_000), words: "Stems model didn't download. Not enough space."),
        Failure(error: .withdrawn, words: "Stems model isn't available. Check for an update to Home Rec."),
    ]

    @Test("With everything closed, a failed setup is said once, with its reason, whichever place asked for it",
          arguments: failures, StemsPlace.allCases)
    func withEverythingClosed(failure: Failure, place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        await agree(rig, in: place)
        #expect(rig.announced.isEmpty)
        await fail(rig, with: failure.error)
        #expect(rig.announced == [failure.words])

        // Told again, looked at again, and shown in both places.
        for _ in 0..<3 { rig.status.refresh() }
        await rig.models.refresh()
        let shown = [HostedSettings(rig),
                     HostedSettings(AnyView(StemsSettingsSection(stems: rig.status, place: .window).homeRecTheme()))]
        for surface in shown { #expect(!surface.spoken.isEmpty) }
        for place in StemsPlace.allCases { rig.status.placeDidClose(place) }
        await settle()
        #expect(rig.announced == [failure.words])
    }

    @Test("Each try is told apart: once each, with Off and On in between and without")
    func oncePerAttempt() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        await agree(rig)
        await fail(rig)
        #expect(rig.announced.count == 1)

        rig.status.tryDownloadAgain(in: .window)
        #expect(rig.status.settings.isDownloading)
        await waitUntil("the second download") { rig.downloader.started == 2 }
        #expect(rig.announced.count == 1)
        await fail(rig)
        #expect(rig.announced.count == 2)

        // Off and On again bring nothing back.
        rig.status.chooseOff(in: .settings)
        rig.status.chooseOn(in: .settings)
        #expect(rig.status.entryAskedAbout(in: .settings) == Self.entry)
        await settle()
        #expect(rig.announced.count == 2)
        rig.status.confirmDownload()
        await waitUntil("the third download") { rig.downloader.started == 3 }
        await fail(rig)
        #expect(rig.announced == Array(repeating: "Stems model didn't download. No internet connection.", count: 3))
    }

    @Test("Off says nothing, and neither does the download it stops", arguments: [
        StemsSettingsRig.Scene.waitingForRecording, .downloading, .settingUp,
    ])
    func offIsQuiet(scene: StemsSettingsRig.Scene) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        rig.status.chooseOff(in: .window)
        #expect(rig.status.settings == .off)
        rig.downloader.end(.failure(.offline))
        rig.mayInstall.send(true)
        rig.isFileClosed.send(true)
        await settle()
        #expect(rig.announced.isEmpty)

        // Agreed to again, that is a setup of its own.
        let before = rig.downloader.started
        await agree(rig)
        #expect(rig.downloader.started == before + 1)
        await fail(rig)
        #expect(rig.announced == ["Stems model didn't download. No internet connection."])
    }

    @Test("A launch over an earlier failure says nothing, and neither do the terms that Try again asks")
    func launchIsQuiet() async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        #expect(rig.announced.count == 1)
        let status = rig.statusOfTheNextLaunch()
        status.refresh()
        #expect(status.settings == .on(.failed(.noConnection)))
        await status.tryDownloadAgain(in: .window)?.value
        #expect(status.entryAskedAbout(in: .window) == Self.entry)
        status.dismissStep(in: .window)
        status.chooseOff(in: .settings)
        await settle()
        #expect(rig.announced.count == 1)
    }

    // MARK: - Through the app's own wiring

    /// It fails while it is set up: what arrives is no model.
    @Test("From the terms in the browser to a failure in the setting up: each is said once")
    func throughTheApp() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        rig.holdDownloadsHalfway()
        await rig.launch()
        rig.status.chooseOn(in: .settings)
        rig.status.openTerms()
        #expect(rig.openedURLs.count == 1)
        rig.status.placeDidClose(.settings)
        rig.isAppActive = false
        await settle()
        #expect(rig.announced == [Self.termsWait])
        rig.isAppActive = true
        rig.agreeToTheDownload()
        rig.status.placeDidClose(.settings)
        await waitUntil("the transfer") { rig.offer?.server.pauses == 1 }
        #expect(rig.announced.count == 1)
        rig.offer?.server.release()
        await waitUntil("the failure") { rig.status.settings == .on(.failed(.download)) }
        rig.activate()
        await settle()
        #expect(rig.announced == [Self.termsWait, "Stems model didn't download."])
    }

    @Test("Quitting during the download says nothing, and neither does the next launch")
    func quittingIsQuiet() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        rig.holdDownloadsHalfway()
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the transfer") { rig.offer?.server.pauses == 1 }
        await rig.startNextLaunch()
        await rig.launch()
        await waitUntil("Off") { rig.status.settings == .off }
        await settle()
        #expect(rig.announced.isEmpty)
    }

    // MARK: - The question, and the terms

    @Test("The Off question is said when it appears, and that the terms wait when the browser closes Settings")
    func questionAndWaitingTerms() async throws {
        for place in StemsPlace.allCases {
            let rig = try await StemsSettingsRig.showing(.on)
            defer { rig.cleanUp() }
            try await rig.finishTakes(1)
            // One more in this very turn: the number on show is a turn behind.
            rig.queue.takeDidFinalize(rig.harness.take(at: try rig.harness.makeTakeFile(), duration: 12))
            rig.status.chooseOff(in: place)
            #expect(rig.announced == [Self.twoWait])

            // Off again, where it asks and in the other place: the user asks.
            rig.status.chooseOff(in: place)
            #expect(rig.announced == [Self.twoWait, Self.twoWait])
            rig.status.chooseOff(in: Self.other(than: place))
            #expect(rig.announced == Array(repeating: Self.twoWait, count: 3))
            // Another number, and read again: nobody asked.
            await settle()
            rig.status.refresh()
            try await rig.finish(rig.queue.jobs[0], with: .done(folder: rig.harness.saveDirectory))
            #expect(rig.status.unfinishedCount == 1 && rig.status.isAskingOff(in: Self.other(than: place)))
            #expect(rig.announced.count == 3)

            // Kept on, it can be asked again. That is news, and Off isn't.
            rig.status.dismissStep(in: Self.other(than: place))
            rig.status.chooseOff(in: place)
            let one = "1 recording isn't split yet. If you turn this off, it can't be split later."
            #expect(rig.announced.dropFirst(3) == [one])
            rig.status.placeDidClose(place)
            rig.status.chooseOff(in: place)
            rig.status.confirmOff()
            await settle()
            #expect(rig.status.settings == .off)
            #expect(rig.announced.dropFirst(3) == [one, one])
        }

        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        rig.status.chooseOn(in: .settings)
        for time in 1...2 {
            rig.isAppActive = true
            rig.status.openTerms()
            await settle()
            #expect(rig.announced.count == time - 1, "said before Settings closed")
            // AppKit may close it before it calls the app inactive.
            rig.status.placeDidClose(.settings)
            rig.isAppActive = false
            await settle()
            rig.status.refresh()
            #expect(rig.announced == Array(repeating: Self.termsWait, count: time))
        }
        #expect(rig.status.entryAskedAbout(in: .settings) == Self.entry)
        // Answered, and asked again in a Settings that is on screen.
        rig.status.dismissStep(in: .settings)
        rig.status.chooseOn(in: .settings)
        await settle()
        #expect(rig.announced.count == 2)
    }

    /// Nothing the status follows changes as the terms take its place.
    @Test("An Off question that Try again's terms replaced is news when it is asked again")
    func questionAfterTryAgain() async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        try await rig.finishTakes(2)
        let status = rig.statusOfTheNextLaunch()
        status.refresh()
        let before = rig.announced.count
        status.chooseOff(in: .settings)
        #expect(rig.announced.count == before + 1)
        await status.tryDownloadAgain(in: .window)?.value
        #expect(status.entryAskedAbout(in: .window) == Self.entry)
        status.chooseOff(in: .settings)
        #expect(rig.announced.suffix(2) == [Self.twoWait, Self.twoWait] && rig.announced.count == before + 2)
    }

    enum Quiet: CaseIterable, Sendable { case closedByTheUser, notRead, window, movedMeanwhile, answeredMeanwhile, offAddress }

    @Test("Nothing is said of the terms if the user closed Settings, or if they don't wait there", arguments: Quiet.allCases)
    func termsThatDontWait(_ quiet: Quiet) async throws {
        let url = try #require(URL(string: quiet == .offAddress ? "http://example.com/terms" : "https://example.com/terms"))
        let rig = try await StemsSettingsRig(offering: StemsSettingsRig.entry(at: url))
        defer { rig.cleanUp() }
        let place: StemsPlace = quiet == .window ? .window : .settings
        rig.status.chooseOn(in: place)
        if quiet != .notRead { rig.status.openTerms() }
        rig.isAppActive = quiet == .closedByTheUser
        rig.status.placeDidClose(.settings)
        switch quiet {
        case .closedByTheUser, .notRead, .window, .offAddress: break
        case .movedMeanwhile: rig.status.chooseOn(in: .window)
        case .answeredMeanwhile: rig.status.confirmDownload()
        }
        await settle()
        // The browser comes forward later, over a Settings that is closed.
        rig.isAppActive = false
        rig.status.refresh()
        await settle()
        #expect(rig.announced.isEmpty)
    }

    /// The panel gives Keep on the keyboard, and VoiceOver reads what has it. If
    /// the button carried the question too, it would be heard twice.
    @Test("Off… in the menu: said once for each click, before the window shows it, and no control in it repeats it")
    func questionFromTheMenu() async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        try await rig.finishTakes(2)
        var announcedBefore: [String]?
        let window = StemsWindowController(
            stems: rig.status, place: { StemsWindowPlace(icon: nil, displays: [], pointer: .zero) }, bringForward: { _ in })
        defer { window.close() }
        func choose() {
            rig.status.menuRowChosen(.off) {
                if announcedBefore == nil { announcedBefore = rig.announced }
                window.show()
            }
        }
        choose()
        #expect(window.isOpen)
        #expect(announcedBefore == [Self.twoWait])
        let panel = HostedSettings(AnyView(StemsSettingsSection(stems: rig.status, place: .window).homeRecTheme()))
        let buttons = panel.spoken.filter { !$0.hasPrefix("text ") }
        #expect(buttons.contains("button Keep on"))
        #expect(!buttons.contains { $0.contains("split yet") || $0.contains("If you turn this off") })
        await settle()
        #expect(rig.announced == [Self.twoWait])
        // Again, over the window that asks already: heard again, not only
        // "Stems, Keep on".
        choose()
        await settle()
        #expect(rig.announced == [Self.twoWait, Self.twoWait])
    }

    // MARK: - Never said

    @Test("Progress is spoken in steps of ten where it is on show, and never announced")
    func progressIsQuiet() async throws {
        let rig = try await StemsSettingsRig.showing(.waitingForRecording)
        defer { rig.cleanUp() }
        rig.mayInstall.send(false)
        rig.isFileClosed.send(true)
        await waitUntil("the download") { rig.downloader.started == 1 }
        var spoken: [String] = []
        for percent in 0...100 {
            rig.downloader.reach(Double(percent) / 100, of: Self.entry)
            let value = try #require(rig.status.settings.spokenValue)
            if spoken.last != value { spoken.append(value) }
        }
        #expect(spoken == (0..<10).map { "Downloading, \($0 * 10) percent" })
        try rig.finishDownload()
        await waitUntil("the setting up") { rig.status.settings == .on(.settingUp) }
        await settle()
        #expect(rig.announced.isEmpty)
    }

    /// What the app's own way out hands to macOS. The last step, macOS's own, is
    /// for a person with VoiceOver on: nothing here may make a sound.
    private func posted(in context: LaunchContext = .app, by body: () -> Void) -> [AttributedString] {
        let door = Door()
        StemsAnnouncement.Voice.$current.withValue(.init(context: context, post: { door.posted.append($0) })) { body() }
        return door.posted
    }

    @MainActor
    private final class Door { var posted: [AttributedString] = [] }

    @Test("What the app announces with reaches VoiceOver's door, not to be cut short, and a test host says nothing")
    func sayingIt() {
        let said = posted { StemsEnvironment().announce("Words.") }
        #expect(said.map { String($0.characters) } == ["Words."])
        #expect(said.first?.accessibilitySpeechAnnouncementPriority == .high)
        #expect(posted(in: .testHost) { StemsEnvironment().announce("Words.") }.isEmpty)
        #expect(StemsAnnouncement.Voice.current.context == .testHost, "this process could speak")
    }

    /// `NSApp` can't be active here, so its one method is replaced and put back
    /// before anything else on the main actor can run.
    @Test("Whether Home Rec is in front is what AppKit says", arguments: [true, false])
    func isInFront(answer: Bool) throws {
        let method = try #require(class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isActive)))
        let replacement: @convention(block) (AnyObject) -> Bool = { _ in answer }
        let implementation = imp_implementationWithBlock(replacement)
        let original = method_setImplementation(method, implementation)
        defer {
            method_setImplementation(method, original)
            imp_removeBlock(implementation)
        }
        #expect(StemsEnvironment().isAppActive() == answer)
    }
}

// MARK: - With a model

@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct StemsFinishedSetupAnnouncementTests {

    private static let finished = "Stems setup is finished."

    /// Closed, all of it, since Download was pressed.
    private func rigWithAFinishedSetup() async throws -> StemsAppRig {
        let rig = try StemsAppRig()
        rig.offer = DownloadHarness(payload: try Data(contentsOf: StemFixtures.url(of: "standin-gains.aar")))
        await rig.launch()
        rig.agreeToTheDownload()
        rig.status.placeDidClose(.settings)
        await waitUntil("the model", timeout: ModelInstallRig.coreMLTimeout) { rig.status.settings == .on(.ready) }
        await settle()
        return rig
    }

    @Test("With everything closed, a finished setup is said once: not again for Off and On, or the next launch")
    func withEverythingClosed() async throws {
        let rig = try await rigWithAFinishedSetup()
        defer { Task { await rig.tearDown() } }
        #expect(rig.announced == [Self.finished])

        rig.status.refresh()
        rig.activate()
        rig.status.chooseOff(in: .window)
        #expect(rig.status.settings == .off)
        rig.status.chooseOn(in: .window)
        #expect(rig.status.settings == .on(.ready))
        await settle()
        #expect(rig.announced == [Self.finished])

        await rig.startNextLaunch()
        await rig.launch()
        await waitUntil("On") { rig.status.settings == .on(.ready) }
        await settle()
        #expect(rig.announced == [Self.finished])
    }

    @Test("A model that warms up after a macOS update says nothing, whether it works or not", arguments: [true, false])
    func warmUpIsQuiet(works: Bool) async throws {
        let rig = try await rigWithAFinishedSetup()
        defer { Task { await rig.tearDown() } }
        await rig.startNextLaunch()
        rig.spy.set {
            $0.osBuild = "26B200"
            if !works {
                $0.beforeLoad = { _ in throw SeparationError.modelUnavailable }
                $0.beforeCompile = { throw SeparationError.modelUnavailable }
            }
        }
        await rig.launch()
        #expect(rig.status.settings == .on(.settingUp))
        await rig.passLaunchDelay()
        await waitUntil("the end of the warm-up", timeout: ModelInstallRig.coreMLTimeout) {
            rig.status.settings == .on(works ? .ready : .failed(.notWorking))
        }
        await settle()
        #expect(rig.announced == [Self.finished])
    }
}

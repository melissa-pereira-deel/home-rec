//
//  StemsStepTests.swift
//  HomeRecTests
//
//  The one question the stems controls can ask, and the place it is asked in:
//  Settings, or the small window. How it opens, moves and ends, and that no
//  way of ending it is an answer.
//
//  The window has no view of its own here. What it will do is what it tells
//  the model: where it asks, and that it closed.
//

import Foundation
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsStepTests {

    private static let entry = StemsSettingsRig.entry

    private static func other(than place: StemsPlace) -> StemsPlace { place == .settings ? .window : .settings }

    /// A failed download with Stems on, in a launch in which nothing was agreed
    /// to yet: Try again has to read the disk, and then to ask.
    private func rigWithAnOldFailure() async throws -> (StemsSettingsRig, StemsStatusModel) {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        return (rig, rig.statusOfTheNextLaunch())
    }

    // MARK: - One step, in one place

    @Test("One place asks at a time, and the other shows the state under the question")
    func oneStepMovesBetweenPlaces() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        #expect(rig.status.step == nil)

        rig.status.chooseOn(in: .settings)
        #expect(rig.status.step == StemsStep(place: .settings, kind: .terms(Self.entry)))
        #expect(rig.status.entryAskedAbout(in: .settings) == Self.entry)
        #expect(rig.status.entryAskedAbout(in: .window) == nil)
        #expect(rig.status.settings == .off, "the state under the question")

        rig.status.chooseOn(in: .window)
        #expect(rig.status.step == StemsStep(place: .window, kind: .terms(Self.entry)))
        #expect(rig.status.entryAskedAbout(in: .settings) == nil)
        #expect(rig.status.entryAskedAbout(in: .window) == Self.entry)

        // Only its own place ends it.
        rig.status.placeDidClose(.settings)
        rig.status.dismissStep(in: .settings)
        #expect(rig.status.step?.place == .window)
        rig.status.placeDidClose(.window)
        #expect(rig.status.step == nil)

        // With nothing asked, every place shows the same.
        await rig.startDownload(reaching: 0.34)
        for place in StemsPlace.allCases { #expect(rig.status.entryAskedAbout(in: place) == nil) }
        #expect(rig.status.settings.isDownloading)
    }

    @Test("The same panel in both places: only the one that asks has the terms and Download")
    func panelInBothPlaces() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        let settings = HostedSettings(rig)
        let window = HostedSettings(AnyView(StemsSettingsSection(stems: rig.status, place: .window).homeRecTheme()))

        let download = "button \(StemsSettingsRig.download)"
        try window.press("Set up…")
        #expect(window.spoken.contains(download))
        #expect(settings.spoken.last == "button Set up…")

        try settings.press("Set up…")
        #expect(settings.spoken.contains(download))
        #expect(window.spoken.last == "button Set up…")
        #expect(!rig.isOn && rig.downloader.started == 0)

        try settings.press(StemsSettingsRig.download)
        for shown in [settings, window] { #expect(shown.spoken.last == "text Downloading, 0 percent") }
    }

    // MARK: - Reading the terms

    /// The browser that shows the terms comes forward, which closes Settings
    /// and no window.
    @Test("The terms stay open through one close of Settings, and through none of the window")
    func termsSurviveOneClose() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        rig.status.chooseOn(in: .settings)
        rig.status.openTerms()
        // Neither the other place closing nor On again is that close.
        rig.status.placeDidClose(.window)
        rig.status.chooseOn(in: .settings)
        rig.status.placeDidClose(.settings)
        #expect(rig.status.entryAskedAbout(in: .settings) == Self.entry, "the browser took the question away")
        rig.status.placeDidClose(.settings)
        #expect(rig.status.step == nil, "the user came back and closed it")

        rig.status.chooseOn(in: .window)
        rig.status.openTerms()
        // The browser closes Settings, if it was open behind the window.
        rig.status.placeDidClose(.settings)
        #expect(rig.status.step?.place == .window)
        rig.status.placeDidClose(.window)
        #expect(rig.status.step == nil, "a window that closes was closed by the user")

        // Read, and then asked elsewhere: that is another question.
        rig.status.chooseOn(in: .settings)
        rig.status.openTerms()
        rig.status.chooseOn(in: .window)
        rig.status.chooseOn(in: .settings)
        rig.status.placeDidClose(.settings)
        #expect(rig.status.step == nil)
        #expect(rig.openedURLs.count == 3)
    }

    @Test("Settings can close during the call that opens the browser")
    func browserClosesSettingsSynchronously() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        rig.onOpenURL = { [weak rig] in rig?.status.placeDidClose(.settings) }
        rig.status.chooseOn(in: .settings)
        rig.status.openTerms()
        #expect(rig.openedURLs == [Self.entry.licence.url])
        #expect(rig.status.entryAskedAbout(in: .settings) == Self.entry)
        rig.status.placeDidClose(.settings)
        #expect(rig.status.step == nil)
        #expect(!rig.isOn && rig.downloader.started == 0)
    }

    @Test("Only a web address with https is opened", arguments: [
        ("https://example.com/terms", true), ("HTTPS://example.com/terms", true),
        ("https:terms", false), ("https:///terms", false),
        ("http://example.com/terms", false), ("file:///etc/hosts", false), ("terms.html", false),
    ])
    func onlyHttpsOpens(address: String, opens: Bool) async throws {
        let url = try #require(URL(string: address))
        let entry = StemsSettingsRig.entry(at: url)
        #expect(ModelCatalog(entries: [entry]).problems().isEmpty == opens)
        let rig = try await StemsSettingsRig(offering: entry)
        defer { rig.cleanUp() }
        rig.status.chooseOn(in: .settings)
        rig.status.openTerms()
        #expect(rig.openedURLs == (opens ? [url] : []))
        // With no browser in front, the next close is the user's.
        rig.status.placeDidClose(.settings)
        #expect((rig.status.step != nil) == opens)

        // And of the model in use, from its receipt.
        let installed = try await StemsSettingsRig(
            installed: StemsSettingsRig.receipt(name: "Model", publisher: "Maker", termsURL: url))
        defer { installed.cleanUp() }
        installed.status.chooseOn(in: .settings)
        #expect(installed.status.installedModel?.termsURL == (opens ? url : nil))
        installed.status.openInstalledTerms()
        #expect(installed.openedURLs == (opens ? [url] : []))
    }

    // MARK: - Ending

    enum Ending: CaseIterable, Sendable { case notNow, close }

    /// Escape is one or the other: it closes Settings and the window.
    @Test("Not now and closing are no answer: nothing is stored, on or off", arguments: StemsPlace.allCases, Ending.allCases)
    func endingWritesNothing(place: StemsPlace, ending: Ending) async throws {
        func end(_ status: StemsStatusModel) {
            switch ending {
            case .notNow: status.dismissStep(in: place)
            case .close: status.placeDidClose(place)
            }
        }
        let off = try await StemsSettingsRig()
        defer { off.cleanUp() }
        off.status.chooseOn(in: place)
        #expect(off.status.step?.place == place)
        end(off.status)
        #expect(off.status.step == nil)
        #expect(off.status.settings == .off)
        #expect(off.preferenceWrites.isEmpty)
        off.status.confirmDownload()
        off.status.openTerms()
        #expect(off.models.state == .notInstalled && off.openedURLs.isEmpty, "a question that is gone was answered")

        // Over a failure, with Stems on: it stays on.
        let (on, status) = try await rigWithAnOldFailure()
        defer { on.cleanUp() }
        let writes = on.preferenceWrites
        await status.tryDownloadAgain(in: place)?.value
        #expect(status.entryAskedAbout(in: place) == Self.entry)
        end(status)
        #expect(status.settings == .on(.failed(.noConnection)))
        #expect(on.isOn && on.preferenceWrites == writes)
    }

    @Test("Once a model is here the terms are gone, for good, and nothing was turned on", arguments: StemsPlace.allCases)
    func stepEndsWithItsReason(place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        rig.status.chooseOn(in: place)
        try rig.store.install(StemsSettingsRig.receipt)
        await rig.models.refresh()
        #expect(rig.models.isModelInstalled)
        #expect(rig.status.step == nil)
        #expect(rig.status.settings == .off)

        try FileManager.default.removeItem(at: rig.store.root)
        await rig.models.refresh()
        #expect(rig.models.state == .notInstalled)
        #expect(rig.status.step == nil, "the question came back by itself")
        #expect(rig.preferenceWrites.isEmpty)
    }

    @Test("Once no recording is left to lose, the Off question is gone, for good, and Stems is still on",
          arguments: StemsPlace.allCases)
    func offQuestionEndsWithItsJobs(place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        let writes = rig.preferenceWrites
        let jobs = try await rig.finishTakes(2)
        rig.status.chooseOff(in: place)
        #expect(rig.status.step == StemsStep(place: place, kind: .offQuestion))
        #expect(rig.status.unfinishedCount == 2)

        try await rig.finish(jobs[0], with: .done(folder: rig.harness.saveDirectory))
        #expect(rig.status.unfinishedCount == 1)
        #expect(rig.status.step?.kind == .offQuestion)
        try await rig.finish(jobs[1], with: .done(folder: rig.harness.saveDirectory))
        #expect(rig.status.unfinishedCount == 0)
        #expect(rig.status.step == nil)
        #expect(rig.status.settings == .on(.ready))

        try await rig.finishTakes()
        #expect(rig.status.step == nil, "the question came back by itself")
        #expect(rig.isOn && rig.preferenceWrites == writes)
    }

    @Test("The model decides about the terms, and the waiting recordings about the Off question", arguments: [
        (nil, false), (.unavailable, false), (.notInstalled, true), (.waitingForRecording, false), (.downloading(received: 0, total: 1), false),
        (.preparing, false), (.installed(version: "1"), false), (.failed(.other), true),
    ] as [(ModelInstallState?, Bool)])
    func reasonToAsk(model: ModelInstallState?, asksForTheTerms: Bool) {
        for jobs in [0, 1] {
            #expect(StemsStep.Kind.terms(Self.entry).hasReason(with: model, unfinishedJobs: jobs) == asksForTheTerms)
            #expect(StemsStep.Kind.offQuestion.hasReason(with: model, unfinishedJobs: jobs) == (jobs > 0))
        }
    }

    // MARK: - Try again, before the disk has answered

    @Test("The terms open where Try again was pressed, unless that place closed meanwhile", arguments: StemsPlace.allCases)
    func tryAgainRemembersItsPlace(place: StemsPlace) async throws {
        let (rig, status) = try await rigWithAnOldFailure()
        defer { rig.cleanUp() }
        let closed = try #require(status.tryDownloadAgain(in: place))
        #expect(status.step == nil, "asked before the disk was read")
        status.placeDidClose(place)
        await closed.value
        #expect(status.step == nil, "a closed place would show it, unasked for, the next time")

        let open = try #require(status.tryDownloadAgain(in: place))
        status.placeDidClose(Self.other(than: place))
        await open.value
        #expect(status.step == StemsStep(place: place, kind: .terms(Self.entry)))
        #expect(rig.downloader.started == 1, "downloaded without asking")
    }

    @Test("Pressed in both places before the answer, the last one asks, once", arguments: StemsPlace.allCases)
    func tryAgainInBothPlaces(first: StemsPlace) async throws {
        let (rig, status) = try await rigWithAnOldFailure()
        defer { rig.cleanUp() }
        let last = Self.other(than: first)
        var answers = [status.tryDownloadAgain(in: first), status.tryDownloadAgain(in: last)]
        status.placeDidClose(first)
        await answers[0]?.value
        #expect(status.step?.place == last)
        // The other answer is still on its way, or has come: either way it is
        // no second question.
        status.dismissStep(in: last)
        await answers[1]?.value
        #expect(status.step == nil)

        // The last one closing leaves nothing, and doesn't give it back.
        answers = [status.tryDownloadAgain(in: first), status.tryDownloadAgain(in: last)]
        status.placeDidClose(last)
        for answer in answers { await answer?.value }
        #expect(status.step == nil)
    }

    @Test("Try again in the other place takes an open question there, once the disk was read")
    func tryAgainMovesAnOpenQuestion() async throws {
        let (rig, status) = try await rigWithAnOldFailure()
        defer { rig.cleanUp() }
        await status.tryDownloadAgain(in: .settings)?.value
        #expect(status.tryDownloadAgain(in: .settings) == nil, "it is being asked already")
        let answer = try #require(status.tryDownloadAgain(in: .window))
        #expect(status.step?.place == .settings)
        await answer.value
        #expect(status.step?.place == .window)
    }

    @Test("Try again that finds a model on the disk asks nothing and downloads nothing: Stems is on",
          arguments: StemsPlace.allCases)
    func tryAgainFindsAModel(place: StemsPlace) async throws {
        let (rig, status) = try await rigWithAnOldFailure()
        defer { rig.cleanUp() }
        let writes = rig.preferenceWrites
        try rig.store.install(StemsSettingsRig.receipt)
        let answer = try #require(status.tryDownloadAgain(in: place))
        await answer.value
        #expect(rig.models.isModelInstalled)
        #expect(status.step == nil)
        #expect(status.settings == .on(.ready))
        #expect(rig.isOn && rig.preferenceWrites == writes)
        #expect(rig.downloader.started == 1, "the model is here, and was downloaded again")
    }

    enum Settled: CaseIterable, Sendable { case asked, modelFound, off, closed }

    /// What a press hands over may hold on to a window or a menu.
    @Test("Try again lets go of what it was to do once that is done, or won't be", arguments: Settled.allCases)
    func tryAgainLetsGo(settled: Settled) async throws {
        final class Held: Sendable {}
        let (rig, status) = try await rigWithAnOldFailure()
        defer { rig.cleanUp() }
        if settled == .modelFound { try rig.store.install(StemsSettingsRig.receipt) }
        weak var held: Held?
        func press() -> Task<Void, Never>? {
            let new = Held()
            held = new
            return status.tryDownloadAgain(in: .window) { withExtendedLifetime(new) {} }
        }
        let answer = try #require(press())
        #expect(held != nil, "let go of before the answer")
        switch settled {
        case .asked, .modelFound: await answer.value
        case .off: status.chooseOff(in: .settings)
        case .closed: status.placeDidClose(.window)
        }
        #expect(held == nil)
        #expect((status.step != nil) == (settled == .asked))
        await answer.value
    }

    @Test("Off, or Download in the other place, settles it before the answer")
    func tryAgainOvertaken() async throws {
        let (rig, status) = try await rigWithAnOldFailure()
        defer { rig.cleanUp() }
        await status.tryDownloadAgain(in: .settings)?.value
        var answer = try #require(status.tryDownloadAgain(in: .window))
        status.confirmDownload()
        await answer.value
        #expect(status.step == nil && status.settings.isDownloading)
        await waitUntil("the download") { rig.downloader.started == 2 }
        rig.downloader.end(.failure(.offline))
        await waitUntil("the failure") { status.settings.offersTryAgain }
        #expect(status.step == nil)

        let next = rig.statusOfTheNextLaunch()
        answer = try #require(next.tryDownloadAgain(in: .window))
        next.chooseOff(in: .settings)
        await answer.value
        #expect(next.step == nil && next.settings == .off && !rig.isOn)
    }
}

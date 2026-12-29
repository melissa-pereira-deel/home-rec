//
//  StemsModelStripTests.swift
//  HomeRecTests
//
//  What the strip about a model that can't be used says, and when there is
//  one. How it looks and what it leaves alone is in `StemsModelStripViewTests`.
//

import Combine
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsModelStripTests {
    typealias Strip = StemsModelStrip

    // MARK: - The words

    struct Row: Sendable, CustomTestStringConvertible {
        let strip: Strip
        let what: String
        var why: String?
        /// As `what` and `why`, where nothing else is said.
        var label: String?
        var value: String?
        var tooltip: String?
        var action: Strip.Action?
        /// False where its button can't be offered.
        var hasButton = true
        var testDescription: String { [what, why ?? ""].joined(separator: " ") }
    }

    nonisolated static let rows = [
        Row(strip: .failed(.download), what: "Stems model didn't download.", action: .tryAgain),
        Row(strip: .failed(.notWorking), what: "Stems model isn't working.", action: .tryAgain),
        Row(strip: .failed(.noConnection), what: "Stems model didn't download.", why: "No internet connection.",
            action: .tryAgain),
        Row(strip: .failed(.notEnoughSpace(requiredBytes: 224_000_000)), what: "Stems model didn't download.",
            why: "Not enough space.", tooltip: "Stems need 224 MB free, plus room for your next recording.",
            action: .tryAgain),
        Row(strip: .failed(.downloadNotAvailable), what: "Stems model isn't available.", action: .checkForUpdates),
        Row(strip: .failed(.downloadNotAvailable), what: "Stems model isn't available.",
            why: "Check for an update to Home Rec.", action: .checkForUpdates, hasButton: false),
        Row(strip: .downloading(StemsPercent(fraction: 0.349)), what: "Downloading stems model… 34%",
            label: "Downloading stems model", value: "30 percent"),
        Row(strip: .settingUp, what: "Setting up stems model…", label: "Setting up stems model"),
    ]

    @Test("Each state has the approved words and button", arguments: rows)
    func words(_ row: Row) {
        #expect(row.strip.what == row.what)
        let beside = row.hasButton ? row.action : nil
        #expect(row.strip.why(beside: beside) == row.why)
        #expect(row.strip.spokenLabel(beside: beside) == row.label ?? [row.what, row.why].compactMap { $0 }.joined(separator: " "))
        #expect(row.strip.spokenValue == row.value)
        #expect(row.strip.tooltip?.replacing("\u{a0}", with: " ") == row.tooltip)
        #expect(row.strip.action == row.action)
    }

    /// VoiceOver says it by itself as it happens. It must be the same news.
    @Test("What is announced begins with what the strip says", arguments: [
        StemsModelProblem.download, .noConnection, .notEnoughSpace(requiredBytes: 1), .downloadNotAvailable, .notWorking,
    ])
    func announced(_ problem: StemsModelProblem) {
        let strip = Strip.failed(problem), announced = StemsAnnouncement.setupFailed(problem).words
        #expect(!strip.what.isEmpty && announced.hasPrefix(strip.spokenLabel(beside: strip.action)))
        // With no button to say the rest, it is all in the words.
        #expect(announced == strip.spokenLabel(beside: nil))
    }

    // MARK: - When there is one

    private nonisolated static let half = StemsPercent(fraction: 0.5), none = StemsPercent(fraction: 0)

    @Test("Only a failure brings it, and it stays until the model is ready, Stems is off or nothing of it may show", arguments: [
        // The state, what there is without a strip before it, and with one.
        (.hidden, nil, nil), (.off, nil, nil), (.on(.ready), nil, nil),
        (.on(.failed(.noConnection)), .failed(.noConnection), .failed(.noConnection)),
        (.on(.downloading(half)), nil, .downloading(half)),
        (.on(.settingUp), nil, .settingUp),
        // It starts as soon as the recording is saved, and until then nobody
        // sees the strip.
        (.on(.waitingForRecording), nil, .downloading(none)),
        // Says nothing about the model, so it changes nothing.
        (.notKnownYet, nil, .failed(.download)),
    ] as [(StemsSettingsStatus, Strip?, Strip?)])
    func appears(_ settings: StemsSettingsStatus, first: Strip?, afterAFailure: Strip?) {
        #expect(Strip(after: nil, settings: settings, holdsFailureBack: false) == first)
        #expect(Strip(after: .failed(.download), settings: settings, holdsFailureBack: false) == afterAFailure)
    }

    @Test("A failure that is held back leaves what was there, and holds nothing else back")
    func holdingBack() {
        func next(_ shown: Strip?, _ settings: StemsSettingsStatus) -> Strip? {
            Strip(after: shown, settings: settings, holdsFailureBack: true)
        }
        #expect(next(.downloading(Self.half), .on(.failed(.noConnection))) == .downloading(Self.half))
        #expect(next(.settingUp, .on(.failed(.download))) == .settingUp)
        // It failed before anyone was told that it had begun.
        #expect(next(.failed(.download), .on(.failed(.noConnection))) == .downloading(Self.none))
        #expect(next(.downloading(Self.half), .on(.settingUp)) == .settingUp)
        for settings in [StemsSettingsStatus.on(.ready), .off, .hidden] {
            #expect(next(.downloading(Self.half), settings) == nil)
        }
    }

    // MARK: - Over a real model

    @Test("A first download has no strip, whatever it is doing",
          arguments: [StemsSettingsRig.Scene.off, .consent, .downloading, .settingUp, .on, .waitingForRecording, .hidden, .notKnownYet])
    func firstDownload(_ scene: StemsSettingsRig.Scene) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        #expect(rig.status.strip == nil)
    }

    @Test("After a failure it follows the next try to its end, and Off takes it away", arguments: StemsPlace.allCases)
    func followsTheNextTry(_ place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        #expect(rig.status.strip == .failed(.noConnection))

        rig.status.tryDownloadAgain(in: place)
        #expect(rig.status.strip == .downloading(Self.none))
        await waitUntil("the second download") { rig.downloader.started == 2 }
        rig.downloader.reach(0.34, of: StemsSettingsRig.entry)
        #expect(rig.status.strip == .downloading(StemsPercent(fraction: 0.34)))
        rig.mayInstall.send(false)
        try rig.finishDownload()
        await waitUntil("the setting up") { rig.status.strip == .settingUp }

        rig.status.chooseOff(in: place)
        #expect(rig.status.strip == nil)
        // Agreed to once more: the failure is history.
        await rig.startDownload(reaching: 0.5)
        #expect(rig.status.settings.isDownloading && rig.status.strip == nil)
    }

    @Test("Without an answer to the terms the failure stays, and agreeing to them is a next try")
    func throughTheTerms() async throws {
        let rig = try await StemsSettingsRig.showing(.downloadFailed)
        defer { rig.cleanUp() }
        // It doesn't know what was agreed to, like the next launch.
        let status = rig.statusOfTheNextLaunch()
        var shown = 0
        status.showWindow = { shown += 1 }
        #expect(status.strip == .failed(.download))

        status.runStripAction()
        await waitUntil("the question") { shown == 1 }
        #expect(status.entryAskedAbout(in: .window) != nil && status.strip == .failed(.download))
        status.dismissStep(in: .window)
        #expect(status.strip == .failed(.download) && rig.downloader.started == 1)

        status.runStripAction()
        await waitUntil("the question again") { shown == 2 }
        status.confirmDownload()
        #expect(status.strip == .downloading(Self.none))
    }

    enum TryAgain: CaseIterable, Sendable { case strip, settings, window, menu }

    /// Its split failed because the model wouldn't load, and it has no Try again
    /// of its own.
    @Test("Try again, wherever it is, puts the shown recording that failed with its model back in the queue",
          arguments: TryAgain.allCases)
    func putsTheRecordingBack(_ press: TryAgain) async throws {
        let rig = try await StemsStatusLineRig()
        defer { rig.cleanUp() }
        try await rig.showTake(waitingFor: .failedWithItsModel)
        let take = try #require(rig.take)
        #expect(rig.queue.status(for: take) == .failed(.engine) && rig.status.recording == .nothing)
        switch press {
        case .strip: rig.status.runStripAction()
        case .settings: rig.status.tryDownloadAgain(in: .settings)
        case .window: rig.status.tryDownloadAgain(in: .window)
        case .menu: rig.status.menuRowChosen(.tryAgain) { Issue.record("there was nothing to ask") }
        }
        #expect(rig.queue.status(for: take) == .queued)
        #expect(rig.status.recording == .nothing && rig.status.strip == .downloading(Self.none))
        await waitUntil("the second download") { rig.downloader.started == 2 }
    }

    // MARK: - The least time

    @Test("A next try that fails at once is seen for 0.6 seconds, and only the strip waits for that")
    func seenLongEnough() async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        #expect(rig.stripClock.sleepsBegun == 0, "the first failure waited for something")
        let announced = rig.announced.count

        rig.status.runStripAction()
        await waitUntil("the second download") { rig.downloader.started == 2 && rig.stripClock.sleeperCount == 1 }
        rig.downloader.end(.failure(.offline))
        await waitUntil("the failure") { rig.status.settings == .on(.failed(.noConnection)) }
        #expect(rig.announced.count == announced + 1, "the announcement waited")
        #expect(rig.status.strip == .downloading(Self.none))

        rig.stripClock.advance(by: 0.59)
        await settle()
        #expect(rig.status.strip == .downloading(Self.none))
        rig.stripClock.advance(by: 0.02)
        await waitUntil("the strip") { rig.status.strip == .failed(.noConnection) }
    }

    @Test("A next try that takes longer than that fails on the strip at once")
    func failsLater() async throws {
        let rig = try await StemsSettingsRig.showing(.downloadFailed)
        defer { rig.cleanUp() }
        rig.status.runStripAction()
        await waitUntil("the second download") { rig.downloader.started == 2 && rig.stripClock.sleeperCount == 1 }
        rig.stripClock.advance(by: 0.61)
        await settle()
        #expect(rig.status.strip == .downloading(Self.none))
        rig.downloader.end(.failure(.withdrawn))
        await waitUntil("the failure") { rig.status.settings.isFailure }
        #expect(rig.status.strip == .failed(.downloadNotAvailable))
    }

    @Test("Each try has its own time, and Off waits for none of it")
    func triedAgainWithinTheTime() async throws {
        let rig = try await StemsSettingsRig.showing(.noConnection)
        defer { rig.cleanUp() }
        rig.status.runStripAction()
        await waitUntil("the second download") { rig.downloader.started == 2 && rig.stripClock.sleeperCount == 1 }
        rig.downloader.end(.failure(.offline))
        await waitUntil("the failure") { rig.status.settings.isFailure }
        rig.stripClock.advance(by: 0.5)

        // The panel has shown the failure all along, with its own Try again.
        rig.status.tryDownloadAgain(in: .settings)
        await waitUntil("the third download") { rig.downloader.started == 3 && rig.stripClock.sleepsBegun == 2 }
        rig.downloader.end(.failure(.offline))
        await waitUntil("the failure") { rig.status.settings.isFailure }
        rig.stripClock.advance(by: 0.5)
        await settle()
        #expect(rig.status.strip == .downloading(Self.none), "the time of the try before ended this one's")

        rig.status.chooseOff(in: .settings)
        #expect(rig.status.strip == nil)
        await waitUntil("the wait to be over") { rig.stripClock.sleeperCount == 0 }
        #expect(rig.status.strip == nil)
    }

    // MARK: - Check for updates

    @Test("Check for updates is offered only while the updater can be asked, and asks it once")
    func updateCheck() async throws {
        let rig = try await StemsSettingsRig.showing(.downloadNotAvailable)
        defer { rig.cleanUp() }
        #expect(rig.status.stripAction == nil, "there is no updater to ask")
        var checks = 0
        rig.status.canCheckForUpdates = { true }
        rig.status.checkForUpdates = { checks += 1 }
        #expect(rig.status.stripAction == .checkForUpdates)
        rig.status.runStripAction()
        #expect(checks == 1 && rig.downloader.started == 1)
        rig.status.canCheckForUpdates = { false }
        #expect(rig.status.stripAction == nil)
        rig.status.runStripAction()
        #expect(checks == 1)
    }

    /// A button that did nothing where the menu's row is greyed would be worse
    /// than none. The strip is hidden during a recording, and the row is greyed.
    @Test("It can be asked exactly where the menu's row is live", arguments: [
        InstallLocation.applications, .developerBuild, .readOnlyVolume, .translocated,
        .elsewhere(URL(fileURLWithPath: "/Users/me/Downloads/Home Rec.app")),
    ], [true, false])
    func updateCheckAsInTheMenu(_ install: InstallLocation, isUsable: Bool) async throws {
        let rig = try await StemsStatusLineRig(install: install)
        defer { rig.cleanUp() }
        var isLive: Bool {
            let menu = MenuBarController.context(for: rig.recorder, apps: nil, updaterIsUsable: isUsable, stems: rig.status)
            let row = OverflowMenu.actions(menu).first { $0.id == "checkForUpdates" }
            let asked = rig.audioSource.availableInputDevicesCallCount
            let canCheck = OverflowMenu.isUpdateRowLive(
                MenuBarController.updateContext(for: rig.recorder, updaterIsUsable: isUsable))
            #expect(rig.audioSource.availableInputDevicesCallCount == asked, "it asked for the microphones")
            #expect(row?.isEnabled == canCheck)
            return canCheck
        }
        let isLiveAtRest = isUsable && !install.blocksUpdates
        #expect(isLive == isLiveAtRest)
        if !install.blocksRecording {
            await rig.recorder.startRecording()
            #expect(rig.recorder.isRecording && !isLive)
            await rig.recorder.stopRecording()
            #expect(isLive == isLiveAtRest)
        }
    }

    @Test("Try again needs no updater")
    func tryAgainWithoutAnUpdater() async throws {
        let rig = try await StemsSettingsRig.showing(.downloadFailed)
        defer { rig.cleanUp() }
        rig.status.checkForUpdates = { Issue.record("that wasn't asked") }
        #expect(rig.status.stripAction == .tryAgain)
        rig.status.runStripAction()
        #expect(rig.status.strip == .downloading(Self.none) && rig.status.stripAction == nil)
    }
}

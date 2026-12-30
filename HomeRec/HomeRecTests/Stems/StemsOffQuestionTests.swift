//
//  StemsOffQuestionTests.swift
//  HomeRecTests
//
//  Off, when it costs something: recordings that wait for their stems lose them
//  for good, so it asks first, and says how many. What the number counts, what
//  each answer does, and that the question is always on show where it is asked.
//

import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsOffQuestionTests {

    private static func other(than place: StemsPlace) -> StemsPlace { place == .settings ? .window : .settings }

    private static func question(in place: StemsPlace) -> StemsStep { StemsStep(place: place, kind: .offQuestion) }

    // MARK: - Nothing to lose

    @Test("With no recording waiting, Off asks nothing and stops whatever was under way",
          arguments: [StemsSettingsRig.Scene.on, .waitingForRecording, .downloading, .settingUp, .noConnection], StemsPlace.allCases)
    func nothingWaiting(scene: StemsSettingsRig.Scene, place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        let before = rig.models.state
        rig.status.chooseOff(in: place)
        #expect(rig.status.step == nil)
        #expect(rig.status.settings == .off && !rig.isOn)
        // The model stays, and so does a failure, which is nothing under way.
        #expect(rig.models.state == ([.on, .noConnection].contains(scene) ? before : .notInstalled))
    }

    @Test("Finished stems are nothing to lose: Off asks nothing, and they can still be found")
    func finishedStemsDontCount() async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        let job = try await rig.finishTakes()[0]
        try await rig.finish(job, with: .done(folder: rig.harness.saveDirectory))
        #expect(rig.status.unfinishedCount == 0)
        rig.status.chooseOff(in: .settings)
        #expect(rig.status.step == nil && !rig.isOn)
        #expect(rig.queue.jobs.map(\.isDone) == [true])
    }

    // MARK: - The number

    /// Running, waiting and failed. Only the newest recording's failure is
    /// kept, so it is the last of them.
    @Test("The number counts every recording that Off takes the stems of, and no other")
    func countIsWhatIsLost() async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        let jobs = try await rig.finishTakes(3)
        try await rig.finish(jobs[2], with: .failed(.engine))
        _ = try #require(rig.queue.beginAttempt(jobID: jobs[0].id))
        await settle()

        rig.status.chooseOff(in: .settings)
        #expect(rig.status.unfinishedCount == 3)
        rig.status.confirmOff()
        #expect(rig.queue.jobs.isEmpty)
        #expect(rig.status.unfinishedCount == 0)

        // A failure alone is asked about too: Try again would be gone.
        rig.status.chooseOn(in: .settings)
        try await rig.finish(try await rig.finishTakes()[0], with: .failed(.engine))
        rig.status.chooseOff(in: .settings)
        #expect(rig.status.step == Self.question(in: .settings))
        #expect(rig.status.unfinishedCount == 1)
        rig.status.confirmOff()

        // Finished stems are kept, and not counted beside one that waits.
        rig.status.chooseOn(in: .settings)
        let two = try await rig.finishTakes(2)
        try await rig.finish(two[1], with: .done(folder: rig.harness.saveDirectory))
        #expect(rig.queue.jobs.count == 2)
        #expect(Array(rig.queue.unfinishedJobs.map(\.id)) == [two[0].id])
        rig.status.chooseOff(in: .settings)
        #expect(rig.status.unfinishedCount == 1)
        rig.status.confirmOff()
        #expect(rig.queue.jobs.map(\.id) == [two[1].id])
        #expect(rig.queue.unfinishedJobs.isEmpty)
    }

    @Test("The recording in progress isn't counted until it stops, and then the number follows")
    func openRecordingIsNotCounted() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        rig.holdDownloadsHalfway()
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the transfer") { rig.offer?.server.pauses == 1 }
        // The one being recorded alone is no reason to ask.
        try await rig.recordTake {
            rig.status.chooseOff(in: .window)
            #expect(rig.status.step == nil && rig.status.settings == .off)
        }
        rig.agreeToTheDownload()
        try await rig.recordTake()
        try await rig.recordTake {
            rig.status.chooseOff(in: .window)
            #expect(rig.status.step == Self.question(in: .window))
            #expect(rig.status.unfinishedCount == 1)
        }
        await waitUntil("the number to follow") { rig.status.unfinishedCount == 2 }
        #expect(rig.status.step == Self.question(in: .window))
        #expect(rig.storedPreference == true)
        rig.status.confirmOff()
        #expect(rig.queue.jobs.isEmpty && rig.storedPreference == false)
        #expect(rig.models.state == .notInstalled)
    }

    /// The number on show follows a turn later, and Off can come before it.
    @Test("Off in the very moment a recording stops asks about it")
    func aRecordingThatJustStopped() async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        rig.queue.takeDidFinalize(rig.harness.take(at: try rig.harness.makeTakeFile(), duration: 12))
        rig.status.chooseOff(in: .settings)
        #expect(rig.status.step == Self.question(in: .settings))
        #expect(rig.status.unfinishedCount == 1)
        #expect(rig.isOn && rig.queue.jobs.count == 1)
        await rig.queue.waitUntilSettled()
    }

    // MARK: - The answers

    enum Answer: CaseIterable, Sendable { case keepOn, close, turnOff }

    @Test("Keep on and closing change nothing; Turn off stops the work and keeps the model",
          arguments: Answer.allCases, StemsPlace.allCases)
    func answers(answer: Answer, place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        let runner = SpyStemJobRunner()
        rig.queue.runner = runner
        let jobs = try await rig.finishTakes(2)
        let attempt = try #require(rig.queue.beginAttempt(jobID: jobs[0].id))
        let writes = rig.preferenceWrites

        rig.status.chooseOff(in: place)
        #expect(rig.status.step == Self.question(in: place))
        #expect(rig.isOn && rig.preferenceWrites == writes && rig.queue.jobs.count == 2)
        #expect(rig.status.isAskingOff(in: place) && rig.status.settings == .on(.ready), "it is on until the answer")

        switch answer {
        case .keepOn: rig.status.dismissStep(in: place)
        case .close: rig.status.placeDidClose(place)
        case .turnOff: rig.status.confirmOff()
        }
        #expect(rig.status.step == nil)
        #expect(rig.models.isModelInstalled)
        if answer == .turnOff {
            #expect(!rig.isOn && rig.preferenceWrites == writes + [false])
            #expect(rig.queue.jobs.isEmpty && runner.cancelled == [attempt])
            #expect(rig.status.settings == .off)
        } else {
            #expect(rig.isOn && rig.preferenceWrites == writes)
            #expect(rig.queue.jobs.count == 2 && rig.queue.currentAttempt == attempt && runner.cancelled.isEmpty)
            // An answer to a question that is gone.
            rig.status.confirmOff()
            #expect(rig.isOn && rig.queue.jobs.count == 2)
        }
    }

    @Test("Turn off cancels a download, one that waits for a recording included, and the setting up",
          arguments: [StemsSettingsRig.Scene.waitingForRecording, .downloading, .settingUp])
    func turnOffCancelsTheSetup(scene: StemsSettingsRig.Scene) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        let before = rig.models.state
        try await rig.finishTakes()
        rig.status.chooseOff(in: .settings)
        #expect(rig.models.state == before && rig.isOn)
        rig.status.confirmOff()
        #expect(rig.models.state == .notInstalled && !rig.isOn && rig.queue.jobs.isEmpty)
        let started = rig.downloader.started
        rig.isFileClosed.send(true)
        await settle()
        #expect(rig.downloader.started == started && rig.models.state == .notInstalled)
    }

    // MARK: - One question, in one place

    @Test("Off again moves the question; where Off is in force already, it ends no question asked elsewhere",
          arguments: StemsPlace.allCases)
    func offInTheOtherPlace(place: StemsPlace) async throws {
        let other = Self.other(than: place)
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        try await rig.finishTakes()
        rig.status.chooseOff(in: place)
        rig.status.chooseOff(in: other)
        #expect(rig.status.step == Self.question(in: other))
        rig.status.placeDidClose(place)
        #expect(rig.status.step == Self.question(in: other))

        let off = try await StemsSettingsRig()
        defer { off.cleanUp() }
        off.status.chooseOn(in: place)
        off.status.chooseOff(in: other)
        #expect(off.status.step?.place == place, "a click in one place ended the other's question")
        #expect(off.preferenceWrites.isEmpty)
        off.status.chooseOff(in: place)
        #expect(off.status.step == nil && off.status.settings == .off)
    }

    /// Nothing is lost by it: Stems is still on.
    @Test("The last question asked wins: terms that a download needs replace the Off question, and the other way round",
          arguments: StemsPlace.allCases)
    func lastQuestionWins(place: StemsPlace) async throws {
        let other = Self.other(than: place)
        let rig = try await StemsSettingsRig.showing(.downloading)
        defer { rig.cleanUp() }
        try await rig.finishTakes()
        rig.downloader.end(.failure(.offline))
        await waitUntil("the failure") { rig.status.settings.offersTryAgain }
        // Nothing agreed to yet, so that Try again has to ask.
        let status = rig.statusOfTheNextLaunch()
        let writes = rig.preferenceWrites

        status.chooseOff(in: place)
        #expect(status.step == Self.question(in: place))
        await status.tryDownloadAgain(in: other)?.value
        #expect(status.step == StemsStep(place: other, kind: .terms(StemsSettingsRig.entry)))
        #expect(rig.isOn && rig.preferenceWrites == writes && rig.queue.jobs.count == 1)

        status.chooseOff(in: place)
        #expect(status.step == Self.question(in: place))
        status.dismissStep(in: place)

        // Asked for before the Off question, and answered after it.
        let answer = try #require(status.tryDownloadAgain(in: other))
        status.chooseOff(in: place)
        await answer.value
        #expect(status.step == Self.question(in: place))
        #expect(rig.downloader.started == 1)
    }

    @Test("A download that starts while the Off question is open leaves it open", arguments: StemsPlace.allCases)
    func aDownloadIsNoAnswer(place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(.downloading)
        defer { rig.cleanUp() }
        try await rig.finishTakes()
        rig.downloader.end(.failure(.offline))
        await waitUntil("the failure") { rig.status.settings.offersTryAgain }
        rig.status.chooseOff(in: place)
        rig.status.tryDownloadAgain(in: Self.other(than: place))
        #expect(rig.status.settings.isDownloading, "agreed to in this launch, it starts at once")
        #expect(rig.status.step == Self.question(in: place))
        #expect(rig.isOn)
    }

    // MARK: - What can't be told yet

    /// With no job on disk either: the queue has to tell of a read that found
    /// nothing, or Settings would stay at "not known yet".
    @Test("While On and the queue unread, neither Off nor On does anything; once it is read, both do",
          arguments: StemsPlace.allCases, [2, 0])
    func nothingBeforeTheQueueIsRead(place: StemsPlace, waiting: Int) async throws {
        let rig = try await StemsSettingsRig.showing(.on)
        defer { rig.cleanUp() }
        try await rig.finishTakes(waiting)
        await rig.queue.waitUntilSettled()
        let queue = rig.harness.makeQueue()
        let status = rig.makeStatus(over: queue)
        let writes = rig.preferenceWrites
        #expect(status.settings == .notKnownYet)
        status.chooseOff(in: place)
        status.chooseOn(in: place)
        #expect(status.step == nil && status.settings == .notKnownYet)
        #expect(rig.isOn && rig.preferenceWrites == writes)

        await queue.load()
        await settle()
        #expect(status.settings == .on(.ready))
        status.chooseOff(in: place)
        #expect(status.unfinishedCount == waiting)
        #expect(status.step == (waiting > 0 ? Self.question(in: place) : nil))
        #expect(rig.isOn == (waiting > 0))
    }

    // MARK: - On show

    private func panel(_ rig: StemsSettingsRig, in place: StemsPlace) -> HostedSettings {
        place == .settings ? HostedSettings(rig)
            : HostedSettings(AnyView(StemsSettingsSection(stems: rig.status, place: place).homeRecTheme()))
    }

    @Test("The place that asks shows both sentences and both buttons, Keep on first; the other shows the state",
          arguments: [StemsSettingsRig.Scene.on, .waitingForRecording, .downloading, .settingUp, .noConnection], StemsPlace.allCases)
    func panelAsks(scene: StemsSettingsRig.Scene, place: StemsPlace) async throws {
        let rig = try await StemsSettingsRig.showing(scene)
        defer { rig.cleanUp() }
        try await rig.finishTakes(2)
        let asking = panel(rig, in: place), other = panel(rig, in: Self.other(than: place))
        let before = other.spoken
        try asking.pressSwitch()
        // Under the switch.
        func detail(_ shown: HostedSettings) -> [String] { Array(shown.spoken.dropFirst()) }
        #expect(detail(asking) == [
            "text 2 recordings aren't split yet.", "text If you turn this off, they can't be split later.",
            "button Keep on", "button Turn off (2 recordings won't be split, now or later.)",
        ])
        #expect(asking.panel().first?.isOn == true, "off before the answer")
        #expect(other.spoken == before)
        for element in asking.panel() where element.isButton {
            #expect(min(element.frame.width, element.frame.height) >= 28, "\(element.summary)")
        }

        // The number follows while it is on show.
        rig.queue.cancel(mix: try #require(rig.queue.jobs.first).takeURL)
        await settle()
        #expect(detail(asking) == [
            "text 1 recording isn't split yet.", "text If you turn this off, it can't be split later.",
            "button Keep on", "button Turn off (1 recording won't be split, now or later.)",
        ])

        try asking.press("Keep on")
        #expect(rig.isOn && asking.spoken == before)
        try asking.pressSwitch()
        try asking.press("Turn off")
        #expect(!rig.isOn && rig.queue.jobs.isEmpty)
        for shown in [asking, other] {
            #expect(shown.spoken.dropFirst().first == "text Adds 4 files: vocals, drums, bass, other.")
            #expect(shown.panel().contains { $0.isOn == true } == false)
        }
    }

    @Test("Off during a download asks as well, stops nothing before the answer, and keeps the popover's width")
    func asksDuringADownload() async throws {
        let rig = try await StemsSettingsRig.showing(.downloading)
        defer { rig.cleanUp() }
        try await rig.finishTakes()
        let shown = HostedSettings(rig)
        let width = shown.size.width
        try shown.pressSwitch()
        #expect(rig.status.step == Self.question(in: .settings))
        #expect(rig.isOn && rig.status.settings.isDownloading, "the download was stopped before the answer")
        #expect(shown.panel().contains { $0.label == "Turn off" })
        #expect(shown.size.width == width)
    }
}

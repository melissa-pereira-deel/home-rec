//
//  StemsStatusWiringTests.swift
//  HomeRecTests
//
//  The Settings section over a whole launch: what each click does to the
//  preference, the model and the queue, and what is shown the moment it is
//  made. And how the two surfaces get the one model they share.
//

import Foundation
import SwiftUI
import os
import Testing
@testable import HomeRec

@MainActor
extension StemsAppRig {
    var status: StemsStatusModel { components.status }
    /// What is stored, nil when nothing ever was.
    var storedPreference: Bool? { defaults.object(forKey: StemsFeature.enabledPreferenceKey) as? Bool }

    /// Offers a model that downloads and is then no model: enough for every
    /// state but the installed one, and without Core ML.
    static func offeringADownload(isOn: Bool? = nil) throws -> StemsAppRig {
        let rig = try StemsAppRig()
        rig.offer = DownloadHarness()
        if let isOn { rig.defaults.set(isOn, forKey: StemsFeature.enabledPreferenceKey) }
        return rig
    }

    /// Stops every download half-way, until `offer.server.release()`.
    func holdDownloadsHalfway() {
        guard let offer else { return }
        let payload = offer.payload
        offer.server.setHandler { _, _ in
            var reply = StubReply.ok(payload)
            reply.pauseAfter = payload.count / 2
            return reply
        }
    }

    /// How a download can fail with the server's answer.
    enum DownloadFailure: String, CaseIterable, Sendable {
        case noConnection, notAvailable

        var problem: StemsModelProblem {
            switch self {
            case .noConnection: .noConnection
            case .notAvailable: .downloadNotAvailable
            }
        }
    }

    /// Fails every download from now on.
    func failDownloads(_ failure: DownloadFailure) {
        offer?.server.setHandler { _, _ in
            var reply = StubReply()
            switch failure {
            case .noConnection: reply.failure = .notConnectedToInternet
            case .notAvailable: reply.status = 404
            }
            return reply
        }
    }

    /// Clicks On and Download.
    func agreeToTheDownload() {
        status.chooseOn(in: .settings)
        status.confirmDownload()
    }
}

@MainActor
@Suite(.serialized)
struct StemsStatusWiringTests {

    // MARK: - Before anything is known

    @Test("On a Mac that can't split stems there is no section and no line, whatever was stored")
    func unsupportedMac() async throws {
        let rig = try StemsAppRig.offeringADownload(isOn: true)
        defer { Task { await rig.tearDown() } }
        rig.hardware = StemsAppRig.intel
        let answer = DispatchSemaphore(value: 0)
        rig.hardwareGate = answer
        rig.compose()
        rig.delegate.connectStems(to: rig.recorder)
        #expect(rig.status.settings == .hidden, "shown before this Mac has said what it is")
        answer.signal()
        await waitUntil("the answer") { rig.components.capability != nil }
        #expect(rig.status.settings == .hidden)
        #expect(rig.status.recording == .nothing)
        rig.status.chooseOn(in: .settings)
        #expect(rig.status.settings == .hidden)
    }

    @Test("While another copy has the stems folder, Settings says neither On nor Off and offers nothing")
    func anotherCopyIsRunning() async throws {
        let rig = try StemsAppRig.offeringADownload(isOn: true)
        defer { Task { await rig.tearDown() } }
        let other = try await OtherCopy(holdingLockIn: rig.queueFile.deletingLastPathComponent())
        rig.compose()
        rig.delegate.connectStems(to: rig.recorder)
        await waitUntil("the launch to get to the other copy") { rig.components.capability != nil }
        await settle()
        #expect(rig.status.settings == .notKnownYet)
        rig.status.chooseOn(in: .settings)
        rig.status.confirmDownload()
        #expect(rig.status.settings == .notKnownYet)
        #expect(rig.storedPreference == true, "waiting for the other copy changed the user's choice")

        other.crash()
        await waitUntil("the store to be read") { rig.status.settings == .off }
    }

    // MARK: - Turning Stems on

    @Test("On asks first, in both places: nothing is stored, requested or turned on until Download",
          arguments: StemsPlace.allCases)
    func onAsksFirst(place: StemsPlace) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        await rig.launch()
        #expect(rig.status.settings == .off)

        rig.status.chooseOn(in: place)
        #expect(rig.status.step == StemsStep(place: place, kind: .terms(offer.entry)))
        #expect(rig.status.entryAskedAbout(in: place) == offer.entry)
        #expect(rig.status.settings == .off)
        await settle()
        #expect(rig.storedPreference == nil)
        #expect(rig.models.state == .notInstalled)
        #expect(!rig.queue.isEnabled)
        #expect(offer.server.requests.isEmpty)

        rig.status.openTerms()
        #expect(rig.openedURLs == [offer.entry.licence.url])

        // Closing is no answer. Settings' first close is the browser's.
        rig.status.placeDidClose(place)
        #expect((rig.status.step != nil) == (place == .settings))
        rig.status.placeDidClose(place)
        #expect(rig.status.step == nil)
        rig.status.confirmDownload()
        rig.status.openTerms()
        #expect(rig.models.state == .notInstalled)
        #expect(rig.openedURLs.count == 1)
        #expect(rig.storedPreference == nil)

        rig.status.chooseOn(in: place)
        rig.status.chooseOff(in: place)
        #expect(rig.status.step == nil && rig.status.settings == .off)
        #expect(offer.server.requests.isEmpty)
        #expect(offer.store.acknowledgment(for: offer.entry.id) == nil)

        rig.status.chooseOn(in: place)
        rig.status.confirmDownload()
        #expect(rig.storedPreference == true)
        await waitUntil("the request") { offer.server.requests.count == 1 }
    }

    @Test("Download lights On at once, and On stays lit through setting up, the failure and the next try")
    func onFromDownloadToFailure() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        rig.holdDownloadsHalfway()
        await rig.launch()

        rig.agreeToTheDownload()
        #expect(rig.status.settings == .on(.downloading(StemsPercent(fraction: 0))))
        #expect(rig.storedPreference == true)
        #expect(rig.queue.isEnabled)
        #expect(rig.models.wantsModel)
        await waitUntil("the transfer to stop half-way") { offer.server.pauses == 1 }
        await waitUntil("some progress") { rig.status.settings.text.map { $0 != "Downloading 0%" } ?? false }
        #expect(rig.status.settings.isOn == true)
        // Settings closing takes a question away, and no download.
        rig.status.placeDidClose(.settings)
        #expect(rig.status.settings.isDownloading)

        // Held in setting up by a take, as it would be by a user's.
        await rig.recorder.startRecording()
        offer.server.release()
        await waitUntil("the setting up") { rig.status.settings == .on(.settingUp) }
        #expect(!rig.status.settings.isDownloading)
        await rig.recorder.stopRecording()
        await waitUntil("the delay after the take") { rig.clock.sleeperCount >= 1 }
        rig.clock.advance(by: 10)
        await waitUntil("the failure") { rig.status.settings == .on(.failed(.download)) }
        #expect(rig.storedPreference == true)

        // Agreed to already, a moment ago.
        rig.status.tryDownloadAgain(in: .settings)
        #expect(rig.status.settings.isDownloading)
        await waitUntil("the second request") { offer.server.requests.count == 2 }
    }

    @Test("With no network the download says so, and On stays lit")
    func offline() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        rig.offer?.server.setHandler { _, _ in
            var reply = StubReply()
            reply.failure = .notConnectedToInternet
            return reply
        }
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the failure") { rig.status.settings == .on(.failed(.noConnection)) }
    }

    /// On show from before this launch, and it may be the store and not the
    /// model that failed. Which terms the user once agreed to isn't known here.
    @Test("Try again on a failure from before reads the disk, and asks where it was pressed before it downloads anything",
          arguments: StemsPlace.allCases)
    func tryAgainAsksForWhatWasNotAgreedTo(place: StemsPlace) async throws {
        let rig = try StemsAppRig.offeringADownload(isOn: true)
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        try FileManager.default.createDirectory(at: rig.modelsFolder, withIntermediateDirectories: true)
        let folder = rig.modelsFolder.path
        func setReadable(_ isReadable: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o755 : 0], ofItemAtPath: folder)
        }
        try setReadable(false)
        defer { try? setReadable(true) }
        await rig.launch()
        #expect(rig.status.settings == .on(.failed(.notWorking)))
        #expect(rig.storedPreference == true, "a store that can't be read is not a missing model")

        rig.status.tryDownloadAgain(in: place)
        #expect(rig.status.step == nil, "asked before the disk was read")
        await waitUntil("the question") { rig.status.step != nil }
        #expect(rig.status.step == StemsStep(place: place, kind: .terms(offer.entry)))
        #expect(offer.server.requests.isEmpty)
        rig.status.placeDidClose(place)
        #expect(rig.status.step == nil && rig.status.settings == .on(.failed(.notWorking)))

        // Closed before the store was read: no question waits for next time.
        var reading = try #require(rig.status.tryDownloadAgain(in: place))
        rig.status.placeDidClose(place)
        await reading.value
        #expect(rig.status.step == nil && rig.status.settings == .on(.failed(.notWorking)))

        // Nothing is wrong with the store after all, and there is no model in
        // it: Stems is off, and a download is what was asked for.
        try setReadable(true)
        reading = try #require(rig.status.tryDownloadAgain(in: place))
        await reading.value
        #expect(rig.models.state == .notInstalled)
        #expect(rig.status.settings == .off && rig.storedPreference == false)
        #expect(rig.status.step == StemsStep(place: place, kind: .terms(offer.entry)))
        #expect(offer.server.requests.isEmpty)

        // Agreed to in a recording: it waits for that to end.
        await rig.recorder.startRecording()
        rig.status.confirmDownload()
        #expect(rig.status.step == nil && rig.status.settings == .on(.waitingForRecording))
        await settle()
        #expect(offer.server.requests.isEmpty)
        await rig.recorder.stopRecording()
        await waitUntil("the request") { offer.server.requests.count == 1 }
    }

    /// Plugging the Mac in would start nothing: there is no model yet.
    @Test("On battery, a recording made during the download has no line: there is no model yet")
    func onBatteryDuringSetup() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        rig.holdDownloadsHalfway()
        await rig.launch()
        await waitUntil("the conditions to be watched") { rig.monitor.openStreamCount > 0 }
        rig.monitor.send(StemsAppRig.onBattery)
        rig.agreeToTheDownload()
        try await rig.recordTake()
        await waitUntil("the pause") { rig.queue.pauseReasons == [.battery] }
        await settle()
        #expect(rig.queue.unfinishedJobs.count == 1 && rig.status.recording == .nothing)
    }

    /// The archive that arrives is no model, so this fails while it is set up.
    @Test("After a failure Stems stays on, recordings from before and after it wait, and nothing starts by itself")
    func afterAFailure() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        rig.holdDownloadsHalfway()
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the transfer") { offer.server.pauses == 1 }
        let before = try await rig.recordTake()
        #expect(rig.queue.jobs.map(\.takePath) == [before.path])
        await settle()
        #expect(rig.status.recording == .nothing)

        await rig.passDelaysAfterTake()
        offer.server.release()
        await waitUntil("the failure") { rig.status.settings == .on(.failed(.download)) }
        #expect(rig.storedPreference == true)
        #expect(rig.status.recording == .nothing)

        let after = try await rig.recordTake()
        await settle()
        #expect(rig.queue.jobs.map(\.takePath) == [before.path, after.path])
        #expect(rig.status.recording == .nothing)
        #expect(offer.server.requests.count == 1, "it started again by itself")
        #expect(rig.files.mainThreadCallCount == 0)

        rig.status.tryDownloadAgain(in: .settings)
        let next = try await rig.recordTake()
        #expect(rig.queue.jobs.map(\.takePath) == [before.path, after.path, next.path])
    }

    @Test("A recording made after a failed setup is split once Try again has worked, for one new request",
          .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
    func recordedAfterAFailure() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        let offer = DownloadHarness(payload: try Data(contentsOf: StemFixtures.url(of: "standin-gains.aar")))
        rig.offer = offer
        rig.failDownloads(.noConnection)
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the failure") { rig.status.settings == .on(.failed(.noConnection)) }
        let requests = offer.server.requests.count

        let take = try await rig.recordTake()
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        await rig.passDelaysAfterTake()
        await settle()
        #expect(offer.server.requests.count == requests && rig.stemsFolders.isEmpty)

        offer.server.setHandler { [payload = offer.payload] _, _ in .ok(payload) }
        rig.status.showWindow = { Issue.record("there was nothing to ask") }
        #expect(rig.status.recording == .nothing)
        rig.status.runStripAction()
        #expect(rig.status.recording == .nothing && rig.queue.unfinishedJobs.count == 1)
        await waitUntil("the stems", timeout: StemsAppRig.splitTimeout) { rig.status.savedFolder != nil }
        #expect(rig.names(in: rig.stemsFolder(of: take))?.count == 4)
        #expect(offer.server.requests.count == requests + 1)
        #expect(rig.status.settings == .on(.ready) && rig.status.strip == nil)
    }

    @Test("A recording made after a failed setup is forgotten when Home Rec quits: Stems is off, the file as it was",
          arguments: StemsAppRig.DownloadFailure.allCases)
    func quittingAfterAFailure(_ failure: StemsAppRig.DownloadFailure) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        rig.failDownloads(failure)
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the failure") { rig.status.settings == .on(.failed(failure.problem)) }
        let take = try await rig.recordTake()
        let bytes = try Data(contentsOf: take)
        await rig.queue.waitUntilSettled()
        #expect(try rig.readQueueFile().jobs.map(\.takePath) == [take.path])
        let requests = rig.offer?.server.requests.count

        await rig.startNextLaunch()
        await rig.launch()
        await waitUntil("Off") { rig.status.settings == .off }
        await rig.queue.waitUntilSettled()
        #expect(rig.storedPreference == false)
        #expect(rig.queue.jobs.isEmpty && rig.status.recording == .nothing)
        #expect(try rig.readQueueFile().jobs.isEmpty)
        #expect(try Data(contentsOf: take) == bytes)
        #expect(rig.names(in: rig.saveDirectory) == [take.lastPathComponent])

        rig.status.chooseOn(in: .settings)
        #expect(rig.status.step != nil, "the terms are asked again")
        #expect(rig.offer?.server.requests.count == requests)
    }

    /// The strip has no room for the terms, so they are asked where the menu
    /// asks them.
    @Test("Try again on the strip, on a failure from before, asks for the terms in the window before any request")
    func tryAgainOnTheStripAsks() async throws {
        let rig = try StemsAppRig.offeringADownload(isOn: true)
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        rig.holdDownloadsHalfway()
        try FileManager.default.createDirectory(at: rig.modelsFolder, withIntermediateDirectories: true)
        let folder = rig.modelsFolder.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        await rig.launch()
        var shown = 0
        rig.status.showWindow = { shown += 1 }
        let take = try await rig.recordTake()
        await waitUntil("the strip") { rig.status.strip != nil }

        rig.status.runStripAction()
        #expect(rig.status.step == nil && shown == 0, "asked before the disk was read")
        await waitUntil("the question") { shown > 0 }
        #expect(rig.status.step == StemsStep(place: .window, kind: .terms(offer.entry)))
        #expect(shown == 1 && offer.server.requests.isEmpty)
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        rig.status.confirmDownload()
        await waitUntil("the transfer") { offer.server.pauses == 1 }
        #expect(offer.server.requests.count == 1)
        #expect(rig.status.recording == .nothing)
    }

    // MARK: - Turning it off

    @Test("Off stops the download, in both places", arguments: StemsPlace.allCases)
    func cancellingTheDownload(place: StemsPlace) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        rig.holdDownloadsHalfway()
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the transfer") { rig.offer?.server.pauses == 1 }

        rig.status.chooseOff(in: place)
        #expect(rig.status.settings == .off)
        #expect(rig.models.state == .notInstalled)
        #expect(rig.storedPreference == false)
        #expect(!rig.queue.isEnabled && !rig.models.wantsModel)
        await settle()
        #expect(rig.status.settings == .off)
    }

    @Test("Off stops the setting up")
    func offStopsTheSettingUp() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        rig.holdDownloadsHalfway()
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the transfer") { rig.offer?.server.pauses == 1 }
        // Holds the setting up back.
        await rig.recorder.startRecording()
        rig.offer?.server.release()
        await waitUntil("the setting up") { rig.status.settings == .on(.settingUp) }
        rig.status.chooseOff(in: .settings)
        #expect(rig.status.settings == .off)
        #expect(rig.storedPreference == false)
        #expect(rig.models.state == .notInstalled)
        await rig.recorder.stopRecording()
    }

    // MARK: - The model going away

    @Test("Stems stored as On with no model is Off, in Settings and in what is stored")
    func onOverAMissingModel() async throws {
        let rig = try StemsAppRig.offeringADownload(isOn: true)
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        await waitUntil("the preference to be taken back") { rig.storedPreference == false }
        #expect(rig.status.settings == .off)
        #expect(!rig.models.wantsModel)
        #expect(!rig.queue.isEnabled)
    }

    /// The declined model is on disk until Core ML lets go of it. Found there,
    /// it would be deleted a moment later, and Stems turned off with it.
    @Test("Off during the setting up, then a download with no network: On and the waiting recording stay when the app comes forward",
          .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
    func failureAfterADeclinedSetup() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        let offer = DownloadHarness(payload: try Data(contentsOf: StemFixtures.url(of: "standin-gains.aar")))
        rig.offer = offer
        let load = HoldPoint()
        defer { load.open() }
        rig.spy.set { $0.beforeLoad = { _ in await load.pass() } }
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the warm-up", timeout: ModelInstallRig.coreMLTimeout) { load.arrivals == 1 }
        rig.status.chooseOff(in: .settings)
        #expect(rig.models.state == .notInstalled && rig.storedPreference == false)

        offer.server.setHandler { _, _ in
            var reply = StubReply()
            reply.failure = .notConnectedToInternet
            return reply
        }
        let take = try await rig.recordTake { rig.agreeToTheDownload() }
        await waitUntil("the failure") { rig.status.settings == .on(.failed(.noConnection)) }
        await settle()
        func expectNothingLost(_ when: String) {
            #expect(rig.status.settings == .on(.failed(.noConnection)), "\(when)")
            #expect(rig.storedPreference == true, "\(when)")
            #expect(rig.queue.isEnabled && rig.queue.jobs.map(\.takePath) == [take.path], "\(when)")
        }
        expectNothingLost("at the failure")

        rig.activate()
        await settle()
        expectNothingLost("with the app forward again")
        load.open()
        await waitUntil("the declined model to go", timeout: ModelInstallRig.coreMLTimeout) {
            rig.names(in: rig.modelsFolder) == [ModelStore.acknowledgmentsName]
        }
        await settle()
        expectNothingLost("once the declined model is gone")
    }

    // MARK: - The two surfaces

    @Test("Both surfaces get the same model, whichever of the two launches comes first")
    func surfacesShareOneModel() async throws {
        for composesFirst in [true, false] {
            let rig = try StemsAppRig()
            defer { Task { await rig.tearDown() } }
            var shown: [StemsStatusModel] = []
            if composesFirst { rig.compose() }
            rig.delegate.connectStems(to: rig.recorder) { shown.append($0) }
            #expect(shown.isEmpty == !composesFirst)
            if !composesFirst { rig.compose() }
            #expect(shown.count == 1)
            // The window appearing again.
            rig.delegate.connectStems(to: rig.recorder) { shown.append($0) }
            #expect(shown.count == 2)
            #expect(shown.allSatisfy { $0 === rig.components.status })
        }
    }

    @Test("With the feature off, no surface is given anything")
    func darkSurfacesGetNothing() throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        rig.compose(isEnabled: false)
        rig.delegate.connectStems(to: rig.recorder) { _ in Issue.record("a surface was given stems") }
        #expect(rig.delegate.stemsComponents == nil)
    }

    @Test("Nothing keeps the components alive but their owner")
    func noCycle() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        weak let components = rig.components
        weak let status = rig.components.status
        rig.forgetLaunch()
        await waitUntil("the components to go") { components == nil && status == nil }
    }
}

// MARK: - With a model

#if DEBUG
@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct StemsStatusModelWiringTests {

    /// Through the clicks a user makes, up to a model that is ready.
    private func rigWithStemsOn() async throws -> StemsAppRig {
        let rig = try StemsAppRig()
        rig.offer = DownloadHarness(payload: try Data(contentsOf: StemFixtures.url(of: "standin-gains.aar")))
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the model", timeout: ModelInstallRig.coreMLTimeout) { rig.status.settings == .on(.ready) }
        return rig
    }

    @Test("From Download to finished stems: the line, the folder and one announcement")
    func fromDownloadToStems() async throws {
        let rig = try await rigWithStemsOn()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        await settle()
        #expect(rig.queue.unfinishedJobs.count == 1 && rig.status.recording == .nothing, "it waits, and nothing on screen says so")
        await rig.passDelaysAfterTake()
        await rig.waitForOutcome(.done)
        await waitUntil("the end of the line") { rig.status.savedFolder != nil }
        #expect(rig.status.savedFolder?.path == rig.stemsFolder(of: take).path)
        #expect(rig.status.endCount == 1)
        #expect(rig.status.claimEndAnnouncement() == "Stems saved")

        // The next take's row says nothing of this one's, from its first moment.
        await rig.record(try await rig.writeTake(seconds: 2), seconds: 2)
        #expect(rig.status.recording == .nothing)
    }

    /// The rename fails on an external drive, and the runner waits a moment to
    /// see whether the drive has gone. With Record pressed in that moment the
    /// split ends as failed while the recording starts, and what VoiceOver says
    /// then is in it.
    @Test("A split that fails as the next recording starts is not announced, then or later", arguments: [true, false])
    func failsAsARecordingStarts(isRecordPressed: Bool) async throws {
        let rig = try await rigWithStemsOn()
        defer { Task { await rig.tearDown() } }
        rig.files.setExternal()
        let listener = StemsEndListener(rig.status, isOnScreen: true)
        defer { listener.window.close() }
        let next = try await rig.writeTake()
        let take = try await rig.recordTake()
        let drive = rig.saveDirectory.path
        rig.performer.afterPerform.withLock {
            $0 = { try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: drive) }
        }
        await rig.passDelaysAfterTake()
        await waitUntil("the look at whether the drive has gone", timeout: StemsAppRig.splitTimeout) {
            rig.performer.works.count == 1 && rig.clock.nextDeadline == rig.clock.now + 2
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: drive)
        #expect(rig.status.endCount == 0)

        let fail = {
            rig.clock.advance(by: 2)
            await waitUntil("the failure") { rig.queue.status(for: take) == .failed(.writeFailed) }
            await settle()
        }
        if isRecordPressed {
            rig.controller.onStart = {
                #expect(rig.recorder.state == .starting)
                await fail()
                #expect(rig.status.line == .failed, "the last recording is still the one on show")
            }
            await rig.record(next)
        } else {
            await fail()
        }
        await settle()
        #expect(rig.status.endCount == 1)
        #expect(listener.heard == (isRecordPressed ? [] : ["Stems failed"]))
    }

    /// The jobs in `queue.json` are lost by Off as much as the ones made since.
    @Test("Until the queue has read its jobs, Off and On do nothing; right after, Off asks with the right number")
    func notKnownUntilTheQueueIsRead() async throws {
        let rig = try await rigWithStemsOn()
        defer { Task { await rig.tearDown() } }
        try await rig.recordTake()
        try await rig.recordTake()
        await rig.startNextLaunch()
        rig.compose()
        // The file itself: its reads wait their turn behind its writes.
        rig.queue.holdWrites()
        rig.delegate.connectStems(to: rig.recorder)
        await waitUntil("the store to be read") { rig.models.isStateKnown }
        await settle()
        #expect(rig.status.settings == .notKnownYet)
        for place in StemsPlace.allCases {
            rig.status.chooseOff(in: place)
            rig.status.chooseOn(in: place)
        }
        #expect(rig.status.step == nil)
        #expect(rig.storedPreference == true && rig.queue.isEnabled)

        rig.queue.releaseWrites()
        await waitUntil("the queue") { rig.status.settings.isOn == true }
        rig.status.chooseOff(in: .window)
        #expect(rig.status.step == StemsStep(place: .window, kind: .offQuestion))
        #expect(rig.status.unfinishedCount == 2)
        rig.status.confirmOff()
        #expect(rig.status.settings == .off && rig.queue.jobs.isEmpty)
    }

    /// A hung share, or a request for access to the folder that nobody answers.
    @Test("While the launch waits for the recordings or their folder, Off asks with the right number, and works",
          arguments: StemJobQueueTests.HungLook.allCases)
    func offWhileTheLaunchHangs(_ look: StemJobQueueTests.HungLook) async throws {
        let rig = try await rigWithStemsOn()
        defer { Task { await rig.tearDown() } }
        try await rig.recordTake()
        try await rig.recordTake()
        await rig.startNextLaunch()
        look.hold(rig.files)
        rig.compose()
        rig.delegate.connectStems(to: rig.recorder)
        await waitUntil("Settings to know") { rig.status.settings.isOn == true }
        #expect(!rig.queue.isLoaded)
        func report() -> [String] { rig.diagnostics.map { StemsDiagnostics.lines(for: $0()) } ?? [] }
        #expect(report().contains("Queue: 2 jobs"))
        #expect(report().contains("On hold: checking the waiting recordings"))
        rig.status.chooseOff(in: .settings)
        #expect(rig.status.step == StemsStep(place: .settings, kind: .offQuestion))
        #expect(rig.status.unfinishedCount == 2)
        rig.status.confirmOff()
        #expect(rig.status.settings == .off && rig.storedPreference == false)
        #expect(rig.queue.jobs.isEmpty)

        rig.files.release()
        await waitUntil("the answers") { rig.queue.isLoaded }
        #expect(report().contains("On hold: no"))
        await rig.queue.waitUntilSettled()
        #expect(rig.queue.jobs.isEmpty && rig.status.unfinishedCount == 0)
        #expect(try rig.readQueueFile().jobs.isEmpty)
        #expect(rig.models.isModelInstalled)
        #expect(rig.files.mainThreadCallCount == 0)
    }

    @Test("Off drops the jobs and keeps the model; On again asks nothing and brings no job back")
    func offAndOnAgain() async throws {
        let rig = try await rigWithStemsOn()
        defer { Task { await rig.tearDown() } }
        try await rig.recordTake()
        await waitUntil("the job") { rig.status.unfinishedCount == 1 }

        rig.status.chooseOff(in: .settings)
        #expect(rig.storedPreference == true && rig.queue.jobs.count == 1, "turned off without asking")
        rig.status.confirmOff()
        #expect(rig.status.settings == .off)
        #expect(rig.queue.jobs.isEmpty)
        #expect(rig.queue.lastOutcome?.reason == "off")
        #expect(rig.models.state == .installed(version: "1.0.0"))
        await settle()
        #expect(rig.status.recording == .nothing)

        rig.status.chooseOn(in: .settings)
        #expect(rig.status.settings == .on(.ready))
        #expect(rig.storedPreference == true)
        #expect(rig.queue.isEnabled && rig.queue.jobs.isEmpty)
        #expect(rig.offer?.server.requests.count == 1)

        // Written by something else that follows the rule for it.
        rig.defaults.set(false, forKey: StemsFeature.enabledPreferenceKey)
        rig.components.stemsPreferenceDidChange()
        #expect(rig.status.settings == .off)
    }

    @Test("A model deleted by hand turns Stems off, and one put back doesn't turn it on")
    func deletedByHand() async throws {
        let rig = try await rigWithStemsOn()
        defer { Task { await rig.tearDown() } }
        try await rig.recordTake()
        let aside = rig.root.appending(path: "aside", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: rig.modelsFolder, to: aside)
        rig.activate()
        await waitUntil("the model to be missed") { rig.models.state == .notInstalled }
        #expect(rig.status.settings == .off)
        #expect(rig.storedPreference == false)
        #expect(rig.queue.jobs.isEmpty && !rig.queue.isEnabled)
        #expect(rig.queue.lastOutcome?.reason == "model")

        try FileManager.default.moveItem(at: aside, to: rig.modelsFolder)
        rig.activate()
        await waitUntil("the model to be found") { rig.models.isModelInstalled }
        #expect(rig.status.settings == .off)
        #expect(!rig.queue.isEnabled)
        rig.status.chooseOn(in: .settings)
        #expect(rig.status.settings == .on(.ready))
    }

    @Test("A model that stops loading during a split: the recording waits, and one Try again on the strip makes the stems")
    func modelStopsLoading() async throws {
        let rig = try await rigWithStemsOn()
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        rig.status.showWindow = { Issue.record("there was nothing to ask") }
        rig.spy.set {
            $0.beforeLoad = { _ in throw SeparationError.modelUnavailable }
            $0.beforeCompile = { throw SeparationError.modelUnavailable }
        }
        let take = try await rig.recordTake()
        await rig.passDelaysAfterTake()
        await waitUntil("the split to fail", timeout: StemsAppRig.splitTimeout) {
            rig.queue.status(for: take) == .failed(.engine)
        }
        await settle()
        #expect(rig.status.settings == .on(.failed(.notWorking)))
        #expect(rig.status.recording == .nothing && rig.status.strip == .failed(.notWorking))

        rig.spy.set {
            $0.beforeLoad = nil
            $0.beforeCompile = nil
        }
        rig.status.runStripAction()
        await waitUntil("the stems", timeout: StemsAppRig.splitTimeout) { rig.status.savedFolder != nil }
        #expect(rig.names(in: rig.stemsFolder(of: take))?.count == 4)
        #expect(offer.server.requests.count == 2)
    }

    /// How Stems is taken back once people have a model: an update that offers
    /// none and withdraws theirs, with the feature still in it.
    @Test("An update that withdraws the model removes it, turns Stems off and leaves nothing of it but the finished files")
    func withdrawn() async throws {
        let rig = try await rigWithStemsOn()
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        let split = try await rig.recordTake()
        await rig.passDelaysAfterTake()
        await rig.waitForOutcome(.done)
        #expect(rig.names(in: rig.stemsFolder(of: split))?.count == 4)
        let waiting = try await rig.recordTake()
        await rig.queue.waitUntilSettled()
        #expect(try rig.readQueueFile().jobs.map(\.takePath) == [waiting.path])
        #expect(rig.names(in: rig.modelsFolder)?.contains(offer.entry.id) == true)
        let files = try rig.savedFiles()
        #expect(files.count == 6)
        let announced = rig.announced

        await rig.startNextLaunch()
        rig.catalog = ModelCatalog(entries: [], revokedModelIDs: [offer.entry.id])
        // A second launch finds nothing left to do.
        for launch in 1...2 {
            if launch == 2 { await rig.startNextLaunch() }
            await rig.launch()
            await rig.queue.waitUntilSettled()
            await waitUntil("the preference") { rig.storedPreference == false }
            await settle()

            #expect(rig.names(in: rig.modelsFolder) == [ModelStore.acknowledgmentsName])
            #expect(rig.models.state == .unavailable && !rig.models.isModelInstalled)
            #expect(!rig.queue.isEnabled && rig.queue.jobs.isEmpty)
            #expect(try rig.readQueueFile().jobs.isEmpty)

            #expect(rig.status.settings == .hidden && rig.status.recording == .nothing)
            #expect(rig.status.menuSnapshot == nil)
            let menu = OverflowMenu.entries(OverflowContext(stems: rig.status.menuSnapshot))
            #expect(MenuOutline.everything(menu) == MenuOutline.everything(OverflowMenu.entries(OverflowContext())))
            let settings = HostedSettings(AnyView(
                SettingsPopoverContent(stems: rig.status).homeRecTheme().environmentObject(rig.recorder)))
            #expect(settings.stems() == nil)
            let window = StemsWindowController(stems: rig.status, place: { .now(icon: nil) }, bringForward: { _ in
                Issue.record("a window was to be shown")
            })
            window.show()
            #expect(!window.isOpen && window.window == nil)

            #expect(try rig.savedFiles() == files)
        }
        // From now on a recording is only a recording.
        await rig.record(try await rig.writeTake())
        #expect(rig.queue.jobs.isEmpty && rig.status.recording == .nothing)
        #expect(try rig.savedFiles().filter { files[$0.key] != nil } == files)
        #expect(rig.stemsFolders.count == 1)
        #expect(offer.server.requests.count == 1)
        #expect(rig.announced == announced)
    }

    /// The wrong way back, and why: with the feature off nothing of Stems runs at
    /// launch, the clean-up included. The model stays on people's Macs, and
    /// Stems is On again by itself in the next update that has the feature.
    @Test("An update with the feature off leaves the withdrawn model where it is, and Stems turned on")
    func switchedOffInstead() async throws {
        let rig = try await rigWithStemsOn()
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        await rig.startNextLaunch()
        rig.catalog = ModelCatalog(entries: [], revokedModelIDs: [offer.entry.id])
        rig.compose(isEnabled: false)
        rig.delegate.connectStems(to: rig.recorder)
        await settle()
        #expect(rig.delegate.stemsComponents == nil)
        #expect(rig.names(in: rig.modelsFolder)?.contains(offer.entry.id) == true)
        #expect(rig.storedPreference == true)
    }

    @Test("In a developer session On is lit with nothing stored, and Off turns it off")
    func developerSession() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try await rig.launch(installing: "gains")
        #expect(rig.status.settings == .on(.ready))
        #expect(rig.storedPreference == nil)
        rig.status.chooseOff(in: .settings)
        #expect(rig.status.settings == .off)
        #expect(!rig.queue.isEnabled)
        rig.status.chooseOn(in: .settings)
        #expect(rig.status.settings == .on(.ready))
        #expect(rig.queue.isEnabled)
    }
}
#endif

//
//  StemsHeldAnnouncementTests.swift
//  HomeRecTests
//
//  A setup that ends while something is recorded: VoiceOver's voice would be in
//  the user's file, so nobody hears of it before that file is closed, and then
//  only if it is still so.
//
//  Through the app's own wiring, with a real recorder and no Core ML: the
//  compile is held until the recording is open and then fails. A setup that
//  "finishes" fails as well, over a model that was put in the store meanwhile:
//  the manager reads the store after a failure, and finds it.
//

import Combine
import Foundation
import os
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsHeldAnnouncementTests {

    enum Ending: CaseIterable, Sendable {
        case failed, finished

        var words: String { self == .failed ? "Stems model isn't working." : "Stems setup is finished." }
        var settings: StemsSettingsStatus { self == .failed ? .on(.failed(.notWorking)) : .on(.ready) }
    }

    /// A setup that waits at its compile, with everything closed.
    @MainActor
    private final class Setup {
        let app: StemsAppRig
        private let compile = HoldPoint()

        init(lastRecordingFiles: SavedFileCheck? = nil) async throws {
            app = try StemsAppRig(lastRecordingFiles: lastRecordingFiles)
            app.offer = DownloadHarness(payload: try Data(contentsOf: StemFixtures.url(of: "standin-gains.aar")))
            app.spy.set { [compile] in
                $0.beforeCompile = {
                    await compile.pass()
                    throw SeparationError.modelUnavailable
                }
            }
            app.controller.fileURL = try await app.writeTake(seconds: 2)
            await app.launch()
            app.agreeToTheDownload()
            app.status.placeDidClose(.settings)
            await waitUntil("the compile") { compile.arrivals == 1 }
        }

        func end(as ending: Ending) async throws {
            if ending == .finished {
                let entry = try #require(app.offer).entry
                var receipt = ModelFixtures.receipt(for: entry)
                receipt.contractMetadata = StemsSettingsRig.receipt.contractMetadata
                receipt.warmedOnOSBuild = app.spy.environment.osBuild()
                try app.offer?.temp.install(receipt, using: ModelStore(root: app.modelsFolder))
            }
            compile.open()
            await waitUntil("the end of the setup") { app.status.settings == ending.settings }
            await settle()
        }

        func startRecording() async {
            await app.recorder.startRecording()
            #expect(app.recorder.state == .recording)
        }

        func tearDown() {
            compile.open()
            Task { [app] in await app.tearDown() }
        }
    }

    @Test("Without a recording it is said at once, whichever way it ended", arguments: Ending.allCases)
    func withNoRecording(ending: Ending) async throws {
        let setup = try await Setup()
        defer { setup.tearDown() }
        #expect(setup.app.announced.isEmpty)
        try await setup.end(as: ending)
        #expect(setup.app.announced == [ending.words])
    }

    @Test("While something is recorded nothing is said, and after Stop it is said once", arguments: Ending.allCases)
    func afterStop(ending: Ending) async throws {
        let setup = try await Setup()
        defer { setup.tearDown() }
        let app = setup.app
        await setup.startRecording()
        try await setup.end(as: ending)
        app.status.refresh()
        app.activate()
        await settle()
        #expect(app.announced.isEmpty, "VoiceOver is in the recording")

        await app.recorder.stopRecording()
        #expect(app.recorder.state == .idle && app.announced.isEmpty, "said inside the recorder's own turn")
        await waitUntil("the announcement") { !app.announced.isEmpty }
        await setup.startRecording()
        await app.recorder.stopRecording()
        await settle()
        #expect(app.announced == [ending.words])
    }

    /// In the app the queue changes as a recording ends as well, and that alone
    /// would have everything looked at again.
    @Test("The closed file is enough to have it told, a turn later")
    func onlyTheFileCloses() async throws {
        let rig = try await StemsSettingsRig()
        defer { rig.cleanUp() }
        await rig.startDownload(reaching: 0.5)
        rig.isFileClosed.send(false)
        rig.downloader.end(.failure(.offline))
        await waitUntil("the failure") { rig.status.settings.isFailure }
        await settle()
        #expect(rig.announced.isEmpty)
        rig.isFileClosed.send(true)
        #expect(rig.announced.isEmpty, "said inside the recorder's own turn")
        await settle()
        #expect(rig.announced == ["Stems model didn't download. No internet connection."])
    }

    /// The recorder hides the row of the recording before in the turn that the
    /// gate opens in, and that has the panel look at everything again.
    @Test("With the drive of the recording before gone, it is still told a turn later", arguments: Ending.allCases)
    func earlierRecordingGone(ending: Ending) async throws {
        let isGone = OSAllocatedUnfairLock(initialState: false)
        let setup = try await Setup(lastRecordingFiles: SavedFileCheck { _ in isGone.withLock { $0 } })
        defer { setup.tearDown() }
        let app = setup.app
        await setup.startRecording()
        await app.recorder.stopRecording()
        await settle()
        let earlier = try #require(app.recorder.lastRecordingURL)
        #expect(app.announced.isEmpty)

        let start = HoldPoint()
        app.controller.onStart = { await start.pass() }
        app.controller.startError = CocoaError(.fileNoSuchFile)
        let starting = Task { await app.recorder.startRecording() }
        await waitUntil("the start") { start.arrivals == 1 }
        try await setup.end(as: ending)
        try FileManager.default.removeItem(at: earlier)
        isGone.withLock { $0 = true }
        #expect(app.announced.isEmpty && app.recorder.lastRecordingURL == earlier)

        // Hears of the error after the row has gone, in the same turn.
        var announcedByThen: [String]?
        let error = app.recorder.$errorMessage.dropFirst().sink { _ in
            #expect(app.recorder.lastRecordingURL == nil)
            announcedByThen = app.announced
        }
        start.open()
        await starting.value
        error.cancel()
        #expect(announcedByThen == [], "said inside the recorder's own turn")
        await settle()
        #expect(app.announced == [ending.words])
    }

    @Test("A recording that fails is silent until its file is closed, and then it is said once", arguments: Ending.allCases)
    func failedRecording(ending: Ending) async throws {
        let setup = try await Setup()
        defer { setup.tearDown() }
        let app = setup.app
        let closing = HoldPoint()
        defer { closing.open() }
        app.controller.onFinalizeHold = { await closing.pass() }
        await setup.startRecording()
        try await setup.end(as: ending)
        app.controller.emitStreamError("the stream ended")
        await waitUntil("the closing of the file") { closing.arrivals == 1 }
        #expect(app.recorder.state == .error(.streamFailed("the stream ended")))
        app.status.refresh()
        app.activate()
        await settle()
        #expect(app.announced.isEmpty, "VoiceOver is in the recording")

        closing.open()
        await waitUntil("the announcement") { !app.announced.isEmpty }
        #expect(app.recorder.allowsProcessTermination)
        app.status.refresh()
        await settle()
        #expect(app.announced == [ending.words])
    }

    /// The transfer itself, which no gate holds once it has begun.
    @Test("A download that fails during a recording is told after it")
    func networkFailure() async throws {
        let app = try StemsAppRig.offeringADownload()
        defer { Task { await app.tearDown() } }
        let offer = try #require(app.offer)
        var other = offer.payload
        other[other.count - 1] ^= 1
        offer.server.setHandler { [other] _, _ in
            var reply = StubReply.ok(other)
            reply.pauseAfter = other.count / 2
            return reply
        }
        await app.launch()
        app.agreeToTheDownload()
        await waitUntil("the transfer") { offer.server.pauses == 1 }
        try await app.recordTake(seconds: 2) {
            offer.server.release()
            await waitUntil("the failure") { app.status.settings == .on(.failed(.download)) }
            await settle()
            #expect(app.announced.isEmpty, "VoiceOver is in the recording")
        }
        await waitUntil("the announcement") { !app.announced.isEmpty }
        await settle()
        #expect(app.announced == ["Stems model didn't download."])
    }

    @Test("Turned off before Stop, there is nothing left to tell", arguments: Ending.allCases)
    func offBeforeStop(ending: Ending) async throws {
        let setup = try await Setup()
        defer { setup.tearDown() }
        await setup.startRecording()
        try await setup.end(as: ending)
        setup.app.status.chooseOff(in: .window)
        #expect(setup.app.status.settings == .off)
        await setup.app.recorder.stopRecording()
        await settle()
        #expect(setup.app.announced.isEmpty)
        // On again with the model here is no setup.
        if ending == .finished {
            setup.app.status.chooseOn(in: .window)
            #expect(setup.app.status.settings == .on(.ready))
            await settle()
            #expect(setup.app.announced.isEmpty)
        }
    }

    @Test("Tried again before Stop, only how that ends is told")
    func tryAgainBeforeStop() async throws {
        let setup = try await Setup()
        defer { setup.tearDown() }
        let app = setup.app
        await setup.startRecording()
        try await setup.end(as: .failed)
        app.offer?.server.setHandler { _, _ in
            var reply = StubReply()
            reply.failure = .notConnectedToInternet
            reply.pauseAfter = 0
            return reply
        }
        app.status.tryDownloadAgain(in: .window)
        #expect(app.status.settings == .on(.waitingForRecording))
        await settle()
        await app.recorder.stopRecording()
        await waitUntil("the second failure") { app.status.settings == .on(.failed(.noConnection)) }
        await settle()
        #expect(app.announced == ["Stems model didn't download. No internet connection."])
    }

    enum Quit: CaseIterable, Sendable { case instead, rightAfterStop }

    @Test("Quit closes the recording and tells nothing, also right after Stop", arguments: Ending.allCases, Quit.allCases)
    func quitting(ending: Ending, quit: Quit) async throws {
        let setup = try await Setup()
        defer { setup.tearDown() }
        let recorder = setup.app.recorder
        await setup.startRecording()
        try await setup.end(as: ending)
        if quit == .rightAfterStop { await recorder.stopRecording() }
        await recorder.finishForTermination()
        #expect(recorder.isQuitting && recorder.allowsProcessTermination)
        await settle()
        setup.app.status.refresh()
        setup.app.quit()
        await settle()
        #expect(setup.app.announced.isEmpty)
    }

    @Test("Another recording started in the turn that the last one closed in: silence until that one has closed too",
          arguments: Ending.allCases)
    func backToBack(ending: Ending) async throws {
        let setup = try await Setup()
        defer { setup.tearDown() }
        let app = setup.app
        await setup.startRecording()
        try await setup.end(as: ending)
        for _ in 0..<2 {
            await app.recorder.stopRecording()
            await setup.startRecording()
            await settle()
            #expect(app.announced.isEmpty, "VoiceOver is in the recording")
        }
        await app.recorder.stopRecording()
        await waitUntil("the announcement") { !app.announced.isEmpty }
        await settle()
        #expect(app.announced == [ending.words])
    }

    @Test("What the user asked for just then is said during a recording too: the Off question, and where the terms are")
    func askedFor() async throws {
        let on = try await StemsSettingsRig.showing(.on)
        defer { on.cleanUp() }
        try await on.finishTakes(1)
        on.isFileClosed.send(false)
        on.status.chooseOff(in: .window)
        #expect(on.announced == ["1 recording isn't split yet. If you turn this off, it can't be split later."])

        let off = try await StemsSettingsRig()
        defer { off.cleanUp() }
        off.isFileClosed.send(false)
        off.status.chooseOn(in: .settings)
        off.status.openTerms()
        off.isAppActive = false
        off.status.placeDidClose(.settings)
        await settle()
        #expect(off.announced == ["The stems terms are waiting in Settings, in the Home Rec window."])
    }
}

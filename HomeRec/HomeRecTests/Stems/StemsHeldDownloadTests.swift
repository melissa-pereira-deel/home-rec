//
//  StemsHeldDownloadTests.swift
//  HomeRecTests
//
//  Download, pressed while a recording is open: Stems is on at once, and the
//  request waits until the recording's file is closed. What must never happen
//  is a request beside an open file that it was pressed next to, one while the
//  app is quitting, or two for one click; and the recording must not be able to
//  tell that anything waits for it.
//
//  Through the app's own wiring over a real recorder wherever the recorder is
//  what decides. The orders that have to fall inside one turn of the main actor
//  are over `StemsSettingsRig`, whose recorder is a switch.
//

import AppKit
import AVFoundation
import Combine
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsHeldDownloadTests {

    /// How a recording ends. Every one of them closes the file.
    enum Ending: CaseIterable, Sendable {
        case stop
        case stopThrows
        case writeFails
        case captureFails
        /// The failed recording's file could not be closed properly either.
        case failsAndClosesBadly
        case neverStarts
    }

    private struct Failure: Error {}

    /// Has `ending` begin in the recorder, with Download pressed before it, and
    /// returns while the file is still being closed: until `closing` is
    /// released.
    private func press(in rig: StemsAppRig, before ending: Ending, closing: Gate) async throws -> Task<Void, Never> {
        let (recorder, controller) = (rig.recorder, rig.controller)
        controller.fileURL = try await rig.writeTake(seconds: 2)
        controller.onStop = { await closing.wait() }
        controller.onFinalizeHold = { await closing.wait() }

        if ending == .neverStarts {
            controller.onStart = { await closing.wait() }
            controller.startError = Failure()
            let start = Task { await recorder.startRecording() }
            await waitUntil("the start") { closing.isWaiting }
            rig.agreeToTheDownload()
            return start
        }
        await recorder.startRecording()
        try #require(recorder.state == .recording)
        rig.agreeToTheDownload()
        let end: Task<Void, Never>
        switch ending {
        case .stop, .stopThrows, .neverStarts:
            if ending == .stopThrows { controller.stopError = Failure() }
            end = Task { await recorder.stopRecording() }
        case .writeFails, .captureFails, .failsAndClosesBadly:
            if ending == .failsAndClosesBadly { controller.finalizeError = Failure() }
            if ending == .captureFails { controller.emitStreamError("gone") } else { controller.emitWriteError() }
            end = Task {}
        }
        await waitUntil("the file to be closing") { closing.isWaiting }
        return end
    }

    private func isDownloading(_ rig: StemsAppRig) -> Bool {
        if case .downloading = rig.models.state { true } else { false }
    }

    // MARK: - When it starts

    @Test("Download in a recording asks the network for nothing until the file is closed, then once, however the recording ended",
          arguments: Ending.allCases)
    func startsWhenTheFileIsClosed(ending: Ending) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let server = try #require(rig.offer).server
        rig.holdDownloadsHalfway()
        await rig.launch()

        let closing = Gate()
        defer { closing.release() }
        let end = try await press(in: rig, before: ending, closing: closing)
        await settle()
        #expect(server.requests.isEmpty, "a request beside an open file")
        #expect(rig.models.state == .waitingForRecording)
        #expect(rig.status.settings == .on(.waitingForRecording))
        #expect(rig.storedPreference == true)

        closing.release()
        await end.value
        await waitUntil("the transfer") { server.pauses == 1 }
        #expect(!rig.recorder.isFinishingFailedTake)
        #expect(isDownloading(rig))
        await settle()
        #expect(server.requests.count == 1)
        #expect(rig.storedPreference == true)
    }

    /// Written with the recorder that the app has, to a drive of its own.
    @Test("A drive pulled out in the middle of a recording ends the wait too",
          .enabled("hdiutil cannot run here, so no test volume can be mounted") { await DiskImage.isAvailable() })
    func startsAfterADriveWasPulledOut() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let server = try #require(rig.offer).server
        try await DiskImage.withVolume(.hfsPlus) { disk in
            let app = RealRecorder(savingTo: disk.volume, remembering: rig.defaults)
            await connect(rig, to: app)
            await app.recorder.startRecording()
            try #require(app.recorder.state == .recording)
            app.play()
            rig.agreeToTheDownload()
            await settle()
            #expect(server.requests.isEmpty && rig.models.state == .waitingForRecording)

            try await disk.pullOut()
            await waitUntil("the recording to notice") {
                app.play(buffers: 1)
                return app.recorder.state != .recording
            }
            await waitUntil("the request") { server.requests.count == 1 }
            #expect(!app.recorder.isFinishingFailedTake)
            await settle()
            #expect(server.requests.count == 1, "a second request")
        }
    }

    @Test("A file that never closes holds the download for good, and Off still works")
    func aFileThatNeverCloses() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let server = try #require(rig.offer).server
        await rig.launch()
        let closing = Gate()
        defer { closing.release() }
        _ = try await press(in: rig, before: .writeFails, closing: closing)
        if case .error = rig.recorder.state {} else { Issue.record("the failure isn't on show") }
        await settle()
        #expect(server.requests.isEmpty && rig.models.state == .waitingForRecording)

        rig.status.chooseOff(in: .settings)
        #expect(rig.status.settings == .off && rig.storedPreference == false)
        #expect(rig.models.state == .notInstalled)
        closing.release()
        await waitUntil("the file to close") { !rig.recorder.isFinishingFailedTake }
        await settle()
        #expect(server.requests.isEmpty)
    }

    // MARK: - Once

    @Test("Record again while a failed recording still closes: the download waits for the second recording as well")
    func retryWhileTheFirstCloses() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let server = try #require(rig.offer).server
        await rig.launch()
        let closing = Gate()
        defer { closing.release() }
        _ = try await press(in: rig, before: .writeFails, closing: closing)
        let recorder = rig.recorder
        let second = Task { await recorder.startRecording() }
        await waitUntil("the second recording to wait for the first") { recorder.state == .starting }
        closing.release()
        await second.value
        #expect(recorder.state == .recording && !recorder.isFinishingFailedTake)
        await settle()
        #expect(server.requests.isEmpty && rig.models.state == .waitingForRecording)

        await recorder.stopRecording()
        await waitUntil("the request") { server.requests.count == 1 }
        await settle()
        #expect(server.requests.count == 1, "a second request")
    }

    @Test("Off and On again, as often as you like, is one request, or none if it ends with Off", arguments: [true, false])
    func offAndOnAgain(endsWithOn: Bool) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let server = try #require(rig.offer).server
        rig.holdDownloadsHalfway()
        await rig.launch()
        await rig.recorder.startRecording()
        for _ in 0..<3 {
            rig.agreeToTheDownload()
            #expect(rig.status.settings == .on(.waitingForRecording))
            // Once with the wait begun, and once in the same turn.
            await settle()
            rig.status.cancelDownload(in: .settings)
            #expect(rig.status.settings == .off && rig.storedPreference == false)
            rig.agreeToTheDownload()
            rig.status.chooseOff(in: .settings)
            #expect(rig.models.state == .notInstalled)
        }
        if endsWithOn { rig.agreeToTheDownload() }
        await rig.recorder.stopRecording()
        if endsWithOn { await waitUntil("the transfer") { server.pauses == 1 } }
        await settle()
        #expect(server.requests.count == (endsWithOn ? 1 : 0))
        #expect(rig.storedPreference == endsWithOn)
    }

    @Test("Try again in a recording waits like Download does")
    func tryAgainWaits() async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let server = try #require(rig.offer).server
        server.setHandler { _, _ in
            var reply = StubReply()
            reply.failure = .notConnectedToInternet
            return reply
        }
        await rig.launch()
        rig.agreeToTheDownload()
        await waitUntil("the failure") { rig.status.settings == .on(.failed(.noConnection)) }
        rig.holdDownloadsHalfway()

        await rig.recorder.startRecording()
        rig.status.tryDownloadAgain(in: .settings)
        #expect(rig.status.settings == .on(.waitingForRecording))
        #expect(rig.status.tryDownloadAgain(in: .settings) == nil, "there is nothing to try again")
        await settle()
        #expect(server.requests.count == 1)
        await rig.recorder.stopRecording()
        await waitUntil("the transfer") { server.pauses == 1 }
        await settle()
        #expect(server.requests.count == 2)
    }

    /// This test and the wait share the main actor, so the wait can't end
    /// between two statements here.
    @Test("A second recording that starts at once is waited for; one that starts after the download did stops nothing")
    func anotherRecordingAtOnce() async throws {
        let rig = try await StemsSettingsRig.showing(.waitingForRecording)
        defer { rig.cleanUp() }
        for _ in 0..<3 {
            rig.isFileClosed.send(true)
            rig.isFileClosed.send(false)
            await settle()
            #expect(rig.downloader.started == 0 && rig.models.state == .waitingForRecording)
        }

        rig.isFileClosed.send(true)
        await waitUntil("the download") { rig.status.settings == .on(.downloading(StemsPercent(fraction: 0))) }
        // In the turn in which it began.
        rig.isFileClosed.send(false)
        await waitUntil("the request") { rig.downloader.started == 1 }
        rig.downloader.reach(0.5, of: StemsSettingsRig.entry)
        #expect(rig.status.settings == .on(.downloading(StemsPercent(fraction: 0.5))))
        rig.isFileClosed.send(true)
        rig.isFileClosed.send(false)
        await settle()
        #expect(rig.downloader.started == 1)
        #expect(rig.status.settings == .on(.downloading(StemsPercent(fraction: 0.5))))
    }

    @Test("A download begun before the recording started isn't held by it, even in the same turn")
    func pressedJustBeforeARecording() async throws {
        let rig = try await StemsSettingsRig.showing(.consent)
        defer { rig.cleanUp() }
        rig.status.confirmDownload()
        rig.isFileClosed.send(false)
        await waitUntil("the request") { rig.downloader.started == 1 }
        await settle()
        #expect(rig.downloader.started == 1, "a second request")
        #expect(rig.status.settings == .on(.downloading(StemsPercent(fraction: 0))))
    }

    enum Turn: CaseIterable, Sendable { case off, offAndOn, quitBegins, appEnds }

    @Test("Off, On again and Quit in the very moment the file closes", arguments: Turn.allCases)
    func asTheFileCloses(turn: Turn) async throws {
        let rig = try await StemsSettingsRig.showing(.waitingForRecording)
        defer { rig.cleanUp() }
        rig.isFileClosed.send(true)
        switch turn {
        case .off, .offAndOn:
            rig.status.chooseOff(in: .settings)
            if turn == .offAndOn {
                rig.status.chooseOn(in: .settings)
                rig.status.confirmDownload()
            }
        case .quitBegins: rig.isQuitting = true
        case .appEnds: rig.center.post(name: NSApplication.willTerminateNotification, object: nil)
        }
        if turn == .offAndOn { await waitUntil("the request") { rig.downloader.started == 1 } }
        await settle()
        #expect(rig.downloader.started == (turn == .offAndOn ? 1 : 0))
        #expect(rig.isOn == (turn != .off))
    }

    @Test("Download pressed while the app is quitting starts nothing, whatever the recorder says")
    func pressedWhileQuitting() async throws {
        let rig = try await StemsSettingsRig.showing(.consent)
        defer { rig.cleanUp() }
        rig.isQuitting = true
        rig.status.confirmDownload()
        rig.isFileClosed.send(true)
        await settle()
        #expect(rig.downloader.started == 0 && rig.models.state == .waitingForRecording)
    }

    @Test("Off in the same turn as Download with no recording open starts no work")
    func offBeforeTheDownloadTaskStarts() async throws {
        let rig = try await StemsSettingsRig.showing(.consent)
        defer { rig.cleanUp() }
        rig.status.confirmDownload()
        #expect(rig.status.settings == .on(.downloading(StemsPercent(fraction: 0))))
        rig.status.chooseOff(in: .settings)
        // A refresh waits for the last task, even if it was cancelled.
        await rig.models.refresh()
        #expect(rig.models.state == .notInstalled)
        #expect(rig.downloader.started == 0)
        #expect(rig.store.store.acknowledgment(for: StemsSettingsRig.entry.id) == nil)
    }

    enum QuitSign: CaseIterable, Sendable {
        /// The recorder's: a recording was started since, and Quit has to close it.
        case recorderQuits
        /// AppKit's, and the only one when there is nothing to close.
        case appEnds
    }

    @Test("Download pressed with no recording open, just before the app quits, starts nothing", arguments: QuitSign.allCases)
    func pressedJustBeforeQuitting(sign: QuitSign) async throws {
        let rig = try await StemsSettingsRig.showing(.consent)
        defer { rig.cleanUp() }
        rig.status.confirmDownload()
        // It didn't wait, and the quit comes in the same turn.
        #expect(rig.status.settings == .on(.downloading(StemsPercent(fraction: 0))))
        switch sign {
        case .recorderQuits: rig.isQuitting = true
        case .appEnds: rig.center.post(name: NSApplication.willTerminateNotification, object: nil)
        }
        await settle()
        #expect(rig.downloader.started == 0)
    }

    // MARK: - The setting

    /// What holds the setting up back, and must not hold the download.
    enum Strain: CaseIterable, Sendable {
        case memory, heat

        var conditions: RuntimeConditions {
            switch self {
            case .memory: StemsAppRig.shortOfMemory
            case .heat: RuntimeConditions(thermalState: .serious, isLowPowerModeEnabled: false,
                                          powerSource: .ac, memoryPressure: .normal)
            }
        }

        var reason: StemsPauseReason {
            switch self {
            case .memory: .memoryPressure
            case .heat: .thermal
            }
        }
    }

    /// Nothing but the recording holds it: heat and memory hold the setting up,
    /// which comes later.
    @Test("On isn't taken back while the download waits, and a Mac that is hot or short of memory doesn't make it wait longer",
          arguments: Strain.allCases)
    func settingStaysOnWhileWaiting(strain: Strain) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let server = try #require(rig.offer).server
        rig.holdDownloadsHalfway()
        await rig.launch()
        await waitUntil("the conditions to be watched") { rig.monitor.openStreamCount > 0 }
        await rig.recorder.startRecording()
        rig.agreeToTheDownload()
        func expectOn(_ when: String) {
            #expect(rig.storedPreference == true, "\(when)")
            #expect(rig.queue.isEnabled && rig.models.wantsModel, "\(when)")
            #expect(rig.status.settings == .on(.waitingForRecording), "\(when)")
        }
        expectOn("at the click")
        await settle()
        expectOn("a moment later")
        rig.monitor.send(strain.conditions)
        await waitUntil("the strain to be known") {
            rig.components.machinePolicy?.pauseReasons == [strain.reason]
        }
        // The app coming forward has the store looked at again.
        rig.activate()
        await settle()
        expectOn("after a look at the store")
        rig.status.placeDidClose(.settings)
        expectOn("with Settings closed")

        await rig.recorder.stopRecording()
        await waitUntil("the transfer") { server.pauses == 1 }
        // Past the delay after the recording, so that only the strain is left to
        // hold the setting up back.
        rig.clock.advance(by: 60)
        await settle()
        #expect(!rig.models.mayStartWork, "nothing was held by the strain, so this shows nothing")
        #expect(rig.storedPreference == true && isDownloading(rig))
    }

    // MARK: - Quitting

    /// The recorder says that its file is closed in both cases, and it is what
    /// a waiting download listens for. In the second the app didn't wait: Quit
    /// gives a file five seconds.
    @Test("Quit in a recording asks the network for nothing; the next launch is Off and asks for the terms again",
          arguments: [true, false])
    func quittingStartsNothing(closesInTime: Bool) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        await rig.launch()
        let take = try await rig.writeTake()
        let bytes = try Data(contentsOf: take)
        rig.controller.fileURL = take
        let closing = Gate()
        defer { closing.release() }
        rig.controller.onStop = { await closing.wait() }
        await rig.recorder.startRecording()
        rig.agreeToTheDownload()
        await settle()

        let recorder = rig.recorder
        let drain = Task { await recorder.finishForTermination() }
        await waitUntil("the file to be closing") { closing.isWaiting }
        if !closesInTime { rig.quit() }
        closing.release()
        await drain.value
        #expect(recorder.isQuitting && recorder.allowsProcessTermination)
        await settle()
        #expect(offer.server.requests.isEmpty, "a request while quitting")
        #expect(rig.models.state == .waitingForRecording)

        await rig.startNextLaunch()
        await rig.launch()
        await waitUntil("On to be taken back") { rig.storedPreference == false }
        #expect(rig.status.settings == .off && !rig.queue.isEnabled)
        #expect(try Data(contentsOf: take) == bytes)
        rig.status.chooseOn(in: .settings)
        #expect(rig.status.step == StemsStep(place: .settings, kind: .terms(offer.entry)))
        await settle()
        #expect(offer.server.requests.isEmpty)
    }

    enum FileCloses: CaseIterable, Sendable { case justBeforeQuit, justAfterQuit, tooLate }

    /// Through what answers AppKit, and with Stop pressed first: Quit then only
    /// waits for a stop that isn't its own, and hears of the closed file no
    /// sooner than the download does.
    @Test("Quit while a recording is already stopping asks the network for nothing either", arguments: FileCloses.allCases)
    func quitWhileStopping(file: FileCloses) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let server = try #require(rig.offer).server
        await rig.launch()
        let closing = Gate()
        defer { closing.release() }
        let stop = try await press(in: rig, before: .stop, closing: closing)
        await settle()
        let recorder = rig.recorder
        try #require(recorder.state == .stopping && !recorder.isQuitting)

        var replies: [Bool] = []
        let quit = TerminationCoordinator(
            timeout: file == .tooLate ? .milliseconds(200) : TerminationCoordinator.defaultTimeout,
            isSafeToQuit: { AppSafetyGates.isSafeToQuit(recorder) },
            drain: { await recorder.finishForTermination() },
            reply: { replies.append($0) })
        if file == .justBeforeQuit { closing.release() }
        #expect(quit.shouldTerminate() == .terminateLater)
        if file == .justAfterQuit { closing.release() }
        await waitUntil("the answer to AppKit") { !replies.isEmpty }
        if file == .tooLate {
            #expect(recorder.state == .stopping)
            rig.quit()
            closing.release()
        }
        await stop.value
        await settle()
        #expect(recorder.isQuitting && recorder.allowsProcessTermination)
        // Before `willTerminate`, unless the file was too late for it.
        #expect(server.requests.isEmpty, "a request while quitting")
        #expect(rig.models.state == .waitingForRecording)

        if file != .tooLate { rig.quit() }
        await settle()
        #expect(server.requests.isEmpty)
        #expect(replies == [true])
    }

    enum Phase: CaseIterable, Sendable { case waiting, downloading, settingUp }

    /// Quitting stores nothing, so what a crash leaves is the same.
    @Test("Quit before the setup is finished: the next launch is Off with no jobs, and the recording is as it was",
          arguments: Phase.allCases)
    func quitBeforeSetupEnds(phase: Phase) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        rig.holdDownloadsHalfway()
        await rig.launch()
        let take = try await rig.writeTake()
        let bytes = try Data(contentsOf: take)
        rig.controller.fileURL = take

        if phase != .waiting {
            rig.agreeToTheDownload()
            await waitUntil("the transfer") { offer.server.pauses == 1 }
        }
        await rig.recorder.startRecording()
        switch phase {
        case .waiting:
            rig.agreeToTheDownload()
            #expect(rig.models.state == .waitingForRecording)
        case .downloading: #expect(isDownloading(rig))
        case .settingUp:
            offer.server.release()
            await waitUntil("the setting up") { rig.models.state == .preparing }
        }
        rig.durationClock.advance(by: 12)
        await rig.recorder.finishForTermination()
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        await rig.queue.waitUntilSettled()
        #expect(try rig.readQueueFile().jobs.count == 1)
        #expect(rig.storedPreference == true)
        let requests = offer.server.requests.count

        await rig.startNextLaunch()
        #expect(rig.storedPreference == true)
        await rig.launch()
        await waitUntil("On to be taken back") { rig.storedPreference == false }
        await rig.queue.waitUntilSettled()
        #expect(rig.status.settings == .off && !rig.queue.isEnabled)
        #expect(rig.queue.jobs.isEmpty)
        #expect(try rig.readQueueFile().jobs.isEmpty)
        #expect(try Data(contentsOf: take) == bytes)
        #expect(rig.stemsFolders.isEmpty && rig.temporaryFolders.isEmpty)
        await settle()
        #expect(offer.server.requests.count == requests, "it went on by itself")
        rig.status.chooseOn(in: .settings)
        #expect(rig.status.step == StemsStep(place: .settings, kind: .terms(offer.entry)))
    }

    // MARK: - The recording

    /// The app's recorder down to the disk. Only the audio is made up.
    @MainActor
    private final class RealRecorder {
        let recorder: RecorderViewModel
        let capture = MockAudioCapturing()
        private(set) var states: [RecordingState] = []
        private var subscription: AnyCancellable?

        init(savingTo folder: URL, remembering defaults: UserDefaults) {
            let location = MockSaveLocationProviding(directory: folder)
            let source = MockAudioSourceProviding()
            recorder = RecorderViewModel(
                controller: RecordingController(captureManager: capture, audioRecorder: AudioRecorder(),
                                                saveLocation: location, audioSource: source),
                permissions: MockPermissionProviding(.granted), clock: ManualClock(), saveLocation: location,
                audioSource: source, defaults: defaults, driveNotifications: NotificationCenter())
            subscription = recorder.$state.sink { [weak self] in self?.states.append($0) }
        }

        func play(buffers: Int = 40) {
            for buffer in 0..<buffers {
                capture.simulateAudioBuffer(SampleBufferFixtures.makePCMBuffer(
                    channels: 2, frames: 1_024, interleaved: false
                ) { channel, frame in Float(sin(Double(buffer * 1_024 + frame) * 0.03 * Double(channel + 1))) * 0.25 })
            }
        }

        /// One recording from Record to Stop, with something happening inside.
        ///
        /// - Parameter asItCloses: called in the turn in which the recorder says
        ///   that the file is closed, before anything else can run on the main
        ///   actor. Only what a subscriber did there itself is done by then.
        func record(_ format: AudioFormat, whileOpen: () async -> Void = {},
                    asItCloses: () -> Void = {}) async throws -> Data {
            recorder.setFormat(format)
            await recorder.startRecording()
            let url = try #require(recorder.lastRecordingURL)
            play()
            await whileOpen()
            play()
            await recorder.stopRecording()
            asItCloses()
            return try Data(contentsOf: url)
        }
    }

    /// Launches `rig`'s stems beside another recorder than its own.
    private func connect(_ rig: StemsAppRig, to app: RealRecorder) async {
        rig.compose()
        rig.delegate.connectStems(to: app.recorder)
        await waitUntil("the launch") { rig.queue.isLoaded && rig.models.isStateKnown }
    }

    /// Lossless formats only: an M4A has the time of its making in it.
    @Test("A recording with a download waiting for it is the one it would have been without Stems",
          arguments: [AudioFormat.wav, .flac])
    func recordingIsUntouched(format: AudioFormat) async throws {
        let rig = try StemsAppRig.offeringADownload()
        defer { Task { await rig.tearDown() } }
        let server = try #require(rig.offer).server
        let folder = rig.root.appending(path: "Without Stems", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let without = RealRecorder(savingTo: folder, remembering: rig.defaults)
        let plain = try await without.record(format)

        let with = RealRecorder(savingTo: rig.saveDirectory, remembering: rig.defaults)
        await connect(rig, to: with)
        var closings = 0
        let closed = with.recorder.allowsProcessTerminationPublisher.dropFirst().filter { $0 }.sink { _ in closings += 1 }
        defer { closed.cancel() }
        let held = try await with.record(format) {
            rig.agreeToTheDownload()
            #expect(rig.models.state == .waitingForRecording)
            await settle()
            #expect(closings == 0)
        } asItCloses: {
            #expect(closings == 1, "the closed file wasn't announced yet, so this shows nothing")
            #expect(rig.models.state == .waitingForRecording, "work inside the recorder's own turn")
            #expect(server.requests.isEmpty)
        }
        #expect(plain.count > 10_000, "nothing was recorded, so this compares nothing")
        #expect(held == plain)
        #expect(with.states == without.states)
        #expect(with.states == [.idle, .starting, .recording, .stopping, .idle])
        for count in [\MockAudioCapturing.stopCount, \.startCount, \.setupCount, \.cleanupCount] {
            #expect(with.capture[keyPath: count] == without.capture[keyPath: count])
        }
        await waitUntil("the request") { server.requests.count == 1 }
        await settle()
        #expect(server.requests.count == 1, "a second request")
    }
}

//
//  TakeFinalizedHookTests.swift
//  HomeRecTests
//
//  The one place the stems feature touches the recording path: the recorder
//  tells `onTakeFinalized` about a take whose file closed cleanly.
//
//  What these pin, because each is a way stems could cost a take:
//  - it fires exactly once per clean stop, and never for a failed take;
//  - it reports the session's file, not the published row's, and the format
//    the controller was asked for;
//  - it runs inside the stop, before the state moves on, with no suspension
//    in between, so nothing it does can wait the transition out;
//  - neither the hook nor the queue behind it touches the file system there:
//    stems add nothing for a hung volume to hold. The recorder itself does ask
//    the disk before it calls the hook, on the main actor: whether the take is
//    still at its path (two `lstat`s at most) and can be read;
//  - with no hook set, nothing is captured or called.
//

import Testing
import Foundation
import Combine
@testable import HomeRec

@MainActor
struct TakeFinalizedHookTests {

    private struct Rig {
        let viewModel: RecorderViewModel
        let controller: MockRecordingControlling
        let clock: ManualClock
        let source: MockAudioSourceProviding
    }

    private func makeRig(source: AudioSource = .systemAll, fileURL: URL? = nil, defaults: UserDefaults = .standard) -> Rig {
        let controller = MockRecordingControlling()
        if let fileURL { controller.fileURL = fileURL }
        let clock = ManualClock()
        let audioSource = MockAudioSourceProviding(selectedSource: source)
        let viewModel = RecorderViewModel(
            controller: controller,
            permissions: MockPermissionProviding(.granted),
            clock: clock,
            audioSource: audioSource,
            defaults: defaults
        )
        return Rig(viewModel: viewModel, controller: controller, clock: clock, source: audioSource)
    }

    private final class Calls {
        var takes: [FinalizedTake] = []
    }

    private final class EventLog {
        var events: [String] = []
    }

    private func record(_ rig: Rig) -> Calls {
        let calls = Calls()
        rig.viewModel.onTakeFinalized = { calls.takes.append($0) }
        return calls
    }

    // MARK: - Fires once per clean stop

    @Test("A clean stop reports the take once, with its session URL, format, source kind and clock duration")
    func cleanStopReportsOnce() async {
        let rig = makeRig(source: .app(bundleID: "com.example.player"))
        let calls = record(rig)

        await rig.viewModel.startRecording()
        rig.clock.advance(by: 12.5)
        await rig.viewModel.stopRecording()

        #expect(calls.takes.count == 1)
        let take = calls.takes.first
        #expect(take?.url == rig.controller.fileURL)
        #expect(take?.format == .wav)
        #expect(take?.sourceKind == .app)
        #expect(take?.duration == 12.5)

        await rig.viewModel.startRecording()
        rig.clock.advance(by: 3)
        await rig.viewModel.stopRecording()
        #expect(calls.takes.count == 2)
        #expect(calls.takes.last?.duration == 3)
    }

    @Test("The take comes from the session owner, not the published last-recording row")
    func usesSessionURLNotPublishedURL() async {
        let rig = makeRig()
        let calls = record(rig)

        await rig.viewModel.startRecording()
        rig.viewModel.lastRecordingURL = URL(fileURLWithPath: "/tmp/somewhere-else.wav")
        await rig.viewModel.stopRecording()

        #expect(calls.takes.map(\.url) == [rig.controller.fileURL])
    }

    @Test("The source kind is the one captured at start, not whatever is selected at stop")
    func sourceKindCapturedAtStart() async {
        let rig = makeRig(source: .mic(deviceUID: "built-in"))
        let calls = record(rig)

        await rig.viewModel.startRecording()
        rig.source.setSelectedSource(.systemAll)
        await rig.viewModel.stopRecording()

        #expect(calls.takes.map(\.sourceKind) == [.microphone])
    }

    /// The format picker is not locked by state, so a change that lands
    /// while the start is in flight must not relabel the take.
    @Test("The format is the one the controller was asked for, even if changed during the start")
    func formatCapturedBeforeTheAwait() async throws {
        let domain = "stems-hook-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let rig = makeRig(defaults: defaults)
        let calls = record(rig)
        rig.controller.onStart = { [viewModel = rig.viewModel] in viewModel.setFormat(.flac) }

        await rig.viewModel.startRecording()
        await rig.viewModel.stopRecording()

        #expect(rig.controller.lastStartFormat == .wav)
        #expect(calls.takes.map(\.format) == [.wav])
    }

    @Test("A take stopped by the quit drain is reported like any clean stop")
    func quitDrainReports() async {
        let rig = makeRig()
        let calls = record(rig)
        await rig.viewModel.startRecording()

        await rig.viewModel.finishForTermination()

        #expect(calls.takes.count == 1)
    }

    // MARK: - Never for a failed take

    /// The take reached `stopRecording`, and only its `.idle` guard keeps it
    /// from being reported.
    enum StopFailure: String, CaseIterable, Sendable {
        case stopThrows
        case incompleteM4A
        case streamFailsWhileStopping
    }

    @Test("A take whose stop fails is never reported", arguments: StopFailure.allCases)
    func failedStopNeverReported(_ failure: StopFailure) async {
        let rig = makeRig()
        let calls = record(rig)
        await rig.viewModel.startRecording()
        rig.clock.advance(by: 60)

        switch failure {
        case .stopThrows:
            rig.controller.stopError = NSError(domain: "test", code: 1)
        case .incompleteM4A:
            rig.controller.stopError = M4AEncoderError.incompleteTake
        case .streamFailsWhileStopping:
            rig.controller.onStop = { [controller = rig.controller] in controller.emitStreamError("gone") }
        }
        await rig.viewModel.stopRecording()

        guard case .error = rig.viewModel.state else {
            Issue.record("expected an error state, got \(rig.viewModel.state)")
            return
        }
        #expect(calls.takes.isEmpty)
    }

    /// The take never reaches `stopRecording`: it failed mid-take and closed
    /// through the failure teardown, or never started. What keeps these
    /// unreported is that only the clean stop path calls the hook.
    enum EarlyFailure: String, CaseIterable, Sendable {
        case streamFailsMidTake
        case writeFailsMidTake
        case sizeLimitMidTake
        case startFails
    }

    @Test("A take that fails before Stop, or never starts, is never reported", arguments: EarlyFailure.allCases)
    func earlyFailureNeverReported(_ failure: EarlyFailure) async {
        let rig = makeRig()
        let calls = record(rig)
        if failure == .startFails { rig.controller.startError = RecordingControllerError.insufficientDiskSpace }

        await rig.viewModel.startRecording()
        rig.clock.advance(by: 60)
        switch failure {
        case .streamFailsMidTake: rig.controller.emitStreamError("gone")
        case .writeFailsMidTake: rig.controller.emitWriteError(.other("disk"))
        case .sizeLimitMidTake: rig.controller.emitWriteError(.sizeLimitReached)
        case .startFails: break
        }
        await rig.viewModel.stopRecording()
        await waitUntil("the failed take's teardown") { !rig.viewModel.isFinishingFailedTake }

        guard case .error = rig.viewModel.state else {
            Issue.record("expected an error state, got \(rig.viewModel.state)")
            return
        }
        #expect(calls.takes.isEmpty)
    }

    // MARK: - Ordering: inside the stop, no suspension before the transition

    /// The hook runs after the file closed and before `.idle` is published,
    /// and nothing can run on the main actor between the two: a task the
    /// hook schedules only gets its turn after the transition.
    @Test("The hook runs just before the transition, with no suspension point between them")
    func hookDoesNotDelayTheTransition() async {
        let rig = makeRig()
        let log = EventLog()
        rig.viewModel.onTakeFinalized = { [viewModel = rig.viewModel] _ in
            log.events.append("hook while \(viewModel.state)")
            Task { @MainActor in log.events.append("task") }
        }
        await rig.viewModel.startRecording()
        let subscription = rig.viewModel.$state.dropFirst().sink { log.events.append("state \($0)") }
        defer { subscription.cancel() }

        await rig.viewModel.stopRecording()

        #expect(log.events == ["state stopping", "hook while stopping", "state idle"])
        await waitUntil("the task the hook scheduled") { log.events.count == 4 }
        #expect(log.events.last == "task")
    }

    // MARK: - Off means nothing

    @Test("With no hook, nothing is set and nothing is captured for one installed mid-take")
    func noHookCapturesNothing() async {
        let rig = makeRig()
        #expect(rig.viewModel.onTakeFinalized == nil)

        await rig.viewModel.startRecording()
        let calls = record(rig)
        await rig.viewModel.stopRecording()

        #expect(rig.viewModel.state == .idle)
        #expect(calls.takes.isEmpty)
    }

    // MARK: - End to end with the real queue

    @Test("A clean stop of an eligible take is queued before stopRecording returns, and written after")
    func cleanStopEnqueuesSynchronously() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let takeURL = try h.makeTakeFile()
        let rig = makeRig(fileURL: takeURL)
        let queue = await h.makeLoadedQueue()
        rig.viewModel.onTakeFinalized = { queue.takeDidFinalize($0) }

        await rig.viewModel.startRecording()
        rig.clock.advance(by: 12)
        await rig.viewModel.stopRecording()

        #expect(queue.status(for: takeURL) == .queued)
        await queue.waitUntilSettled()
        let file = try h.readQueueFile()
        #expect(file.jobs.map(\.takePath) == [takeURL.path])
        #expect(file.jobs.first?.identity == FileIdentity(atPath: takeURL.path))
    }

    /// Every file-system call of the queue's waits until the test releases it,
    /// as on a hung volume. The stop must still reach `.idle` with none of them
    /// on the main thread, and the job appears once the volume answers. The
    /// recorder's own checks don't go through the queue, so they are not held.
    @Test("The queue never holds the transition to idle while the take's volume is hung")
    func hungVolumeDoesNotHoldTheTransition() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let takeURL = try h.makeTakeFile()
        let rig = makeRig(fileURL: takeURL)
        let queue = await h.makeLoadedQueue()
        rig.viewModel.onTakeFinalized = { queue.takeDidFinalize($0) }
        await rig.viewModel.startRecording()
        rig.clock.advance(by: 30)
        h.probe.hold()

        await rig.viewModel.stopRecording()

        #expect(rig.viewModel.state == .idle)
        #expect(h.probe.mainThreadCallCount == 0, "the queue made a file-system call on the main thread")
        #expect(queue.jobs.first?.identity == nil)

        h.probe.release()
        await queue.waitUntilSettled()
        #expect(queue.jobs.first?.identity == FileIdentity(atPath: takeURL.path))
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [takeURL.path])
    }

    @Test("Through the recorder: a short take or a microphone take enqueues nothing")
    func ineligibleTakesThroughTheRecorder() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()

        for (source, seconds) in [(AudioSource.systemAll, 9.9), (.mic(deviceUID: "built-in"), 60)] {
            let rig = makeRig(source: source, fileURL: try h.makeTakeFile())
            rig.viewModel.onTakeFinalized = { queue.takeDidFinalize($0) }
            await rig.viewModel.startRecording()
            rig.clock.advance(by: seconds)
            await rig.viewModel.stopRecording()
            #expect(rig.viewModel.state == .idle)
        }

        await queue.waitUntilSettled()
        #expect(queue.jobs.isEmpty)
        #expect(!h.exists(h.queueFileURL))
        #expect(h.probe.identityReadCount == 0)
    }

    /// Turned on while the take was recording: it finished after the switch,
    /// so it is split.
    @Test("A take that finishes after Stems is turned on is enqueued")
    func takeFinishedAfterSwitchOnIsEnqueued() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let takeURL = try h.makeTakeFile()
        let rig = makeRig(fileURL: takeURL)
        let queue = await h.makeLoadedQueue(isEnabled: false)
        rig.viewModel.onTakeFinalized = { queue.takeDidFinalize($0) }

        await rig.viewModel.startRecording()
        queue.setEnabled(true)
        rig.clock.advance(by: 30)
        await rig.viewModel.stopRecording()

        #expect(queue.jobs.map(\.takePath) == [takeURL.path])
    }

    // MARK: - A take renamed while it was recorded

    /// What a rename during the take leaves: the recording under another name,
    /// and, when `replaced`, a different file at the path the app remembers.
    private func rename(_ url: URL, replaced: Bool) throws {
        let elsewhere = url.deletingLastPathComponent().appendingPathComponent("renamed by the user.wav", isDirectory: false)
        try FileManager.default.moveItem(at: url, to: elsewhere)
        if replaced { try Data("somebody else's file".utf8).write(to: url) }
    }

    @Test("A take renamed while recording is never handed over, whether or not another file took its name", arguments: [false, true])
    func renamedTakeIsNotReported(replaced: Bool) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let takeURL = try h.makeTakeFile()
        let rig = makeRig(fileURL: takeURL)
        let calls = record(rig)
        rig.controller.onStop = { try? self.rename(takeURL, replaced: replaced) }

        await rig.viewModel.startRecording()
        rig.clock.advance(by: 30)
        await rig.viewModel.stopRecording()

        #expect(rig.viewModel.state == .idle)
        #expect(FileManager.default.fileExists(atPath: takeURL.path) == replaced)
        #expect(calls.takes.isEmpty)
    }

    @Test("The take carries the file the encoder created")
    func takeCarriesItsFile() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let takeURL = try h.makeTakeFile()
        let rig = makeRig(fileURL: takeURL)
        let calls = record(rig)

        await rig.viewModel.startRecording()
        await rig.viewModel.stopRecording()

        #expect(calls.takes.count == 1)
        #expect(calls.takes.first?.file == RecordingDrag(url: takeURL))
        #expect(calls.takes.first?.file != nil)
    }

    /// The rename can also land after the stop, before the queue has looked.
    @Test("A file that took the take's name before the queue identified it is dropped, not split")
    func replacedBeforeIdentificationIsDropped() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let kept = try h.makeTakeFile()
        let replaced = try h.makeTakeFile()
        let keptFile = try #require(RecordingDrag(url: kept))
        let replacedFile = try #require(RecordingDrag(url: replaced))
        try rename(replaced, replaced: true)

        queue.takeDidFinalize(h.take(at: kept, file: keptFile))
        queue.takeDidFinalize(h.take(at: replaced, file: replacedFile))
        await queue.waitUntilSettled()

        #expect(queue.jobs.map(\.takePath) == [kept.path])
        #expect(queue.jobs.first?.identity != nil)
        #expect(queue.lastOutcome?.reason == "moved")
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [kept.path])
        #expect(h.probe.mainThreadCallCount == 0)
    }
}

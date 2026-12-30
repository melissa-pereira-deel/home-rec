//
//  StemsWiringTests.swift
//  HomeRecTests
//
//  The connections `StemsComposition` makes, one at a time: each test is for a
//  wire that would leave every part working alone if it were missing, late, or
//  led to only one of its two ends.
//

import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsWiringTests {

    // MARK: - Order

    /// What this Mac is has not been answered yet, so nothing has started. The
    /// gates are there already, in the turn that connected them.
    @Test("Every gate follows the recorder from the moment it is connected, before anything starts")
    func gatesComeFirst() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        let answer = DispatchSemaphore(value: 0)
        rig.hardwareGate = answer
        rig.compose()
        #expect(!rig.runner.isRecordingGateOpen && !rig.models.mayStartWork && !rig.models.mayStartDownload,
                "closed until the recorder says otherwise")

        rig.delegate.connectStems(to: rig.recorder)
        #expect(rig.runner.isRecordingGateOpen)
        #expect(rig.models.mayStartWork && rig.models.mayStartDownload)
        #expect(rig.recorder.onTakeFinalized != nil, "a take started now would be missed")

        await rig.recorder.startRecording()
        #expect(!rig.runner.isRecordingGateOpen)
        #expect(!rig.models.mayStartWork && !rig.models.mayStartDownload)
        #expect(!rig.models.isStateKnown && !rig.queue.isLoaded)
        #expect(rig.components.machinePolicy == nil)
        #expect(rig.components.capability == nil)

        answer.signal()
        await waitUntil("the launch to go on") { rig.queue.isLoaded && rig.models.isStateKnown }
        #expect(rig.recorder.onTakeFinalized != nil)
        #expect(!rig.runner.isRecordingGateOpen, "the open take was forgotten")
        #expect(rig.files.mainThreadCallCount == 0)
    }

    @Test("The recorder and the components are connected whichever comes first, and once")
    func eitherOrderConnects() async throws {
        for composesFirst in [true, false] {
            let rig = try StemsAppRig()
            defer { Task { await rig.tearDown() } }
            if composesFirst { rig.compose() }
            rig.delegate.connectStems(to: rig.recorder)
            if !composesFirst { rig.compose() }
            // The window appearing again.
            rig.delegate.connectStems(to: rig.recorder)
            await waitUntil("the launch, composing \(composesFirst ? "first" : "second")") {
                rig.delegate.stemsComponents?.queue.isLoaded == true && rig.models.isStateKnown
            }
            #expect(rig.recorder.onTakeFinalized != nil)
            #expect(rig.monitor.subscriptionCount == 1)
        }
    }

    @Test("On a Mac that can't split stems nothing starts, and the report says why")
    func unsupportedMac() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        rig.hardware = StemsAppRig.intel
        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        let answer = DispatchSemaphore(value: 0)
        rig.hardwareGate = answer
        rig.compose()
        rig.delegate.connectStems(to: rig.recorder)
        // Before the answer the recorder is hooked, and the queue says no.
        let take = try await rig.recordTake()
        #expect(rig.queue.jobs.isEmpty)
        answer.signal()
        await waitUntil("the answer") { rig.components.capability != nil }
        await settle()

        #expect(rig.recorder.onTakeFinalized == nil)
        #expect(rig.names(in: rig.saveDirectory) == [take.lastPathComponent])
        #expect(rig.names(in: rig.appDataFolder) == nil)
        #expect(rig.components.machinePolicy == nil)
        #expect(rig.monitor.subscriptionCount == 0)
        #expect(!rig.models.isStateKnown && !rig.queue.isLoaded)
        #expect(rig.diagnostics?().capability == .unsupported(.intel))
        #expect(rig.diagnostics?().installState == nil)
        #expect(rig.diagnostics?().isFolderInUseElsewhere == false)
    }

    // MARK: - The machine

    /// One report, two consumers, and one hold of sixty seconds for both.
    @Test("A machine state that forbids work reaches the runner and the installer, and clears for both at once")
    func machineReasonsReachBoth() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        #expect(rig.models.mayStartWork)

        #expect(rig.diagnostics?().queue?.pauseReasons == [])
        rig.monitor.send(StemsAppRig.shortOfMemory)
        await waitUntil("the pause") { rig.components.machinePolicy?.pauseReasons == [.memoryPressure] }
        #expect(rig.diagnostics?().queue?.pauseReasons == [.memoryPressure])
        #expect(rig.runner.machinePauseReasons == [.memoryPressure])
        #expect(!rig.models.mayStartWork)

        let waits = rig.clock.sleepsBegun
        rig.monitor.send(StemsAppRig.calm)
        await waitUntil("the hold") { rig.clock.sleepsBegun > waits }
        rig.clock.advance(by: 59.9)
        await settle()
        #expect(rig.runner.machinePauseReasons == [.memoryPressure])
        #expect(!rig.models.mayStartWork)
        rig.clock.advance(by: 0.1)
        await waitUntil("the end of the hold") { rig.components.machinePolicy?.pauseReasons == [] }
        #expect(rig.runner.machinePauseReasons.isEmpty)
        #expect(rig.models.mayStartWork)
    }

    // MARK: - The preference

    @Test("The queue starts as the user left Stems, and reading that writes nothing", arguments: [true, false])
    func preferenceIsRead(isOn: Bool) throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        if isOn { rig.defaults.set(true, forKey: "stemsEnabled") }
        rig.compose()
        #expect(rig.queue.isEnabled == isOn)
        #expect(rig.defaults.object(forKey: "stemsEnabled") as? Bool == (isOn ? true : nil))
        #expect(rig.names(in: rig.appDataFolder) == nil)
    }

    // MARK: - The queue's facts

    /// Swept by name, and not by asking whether it is reachable: that question
    /// would be put on the main thread, to a share that may not answer.
    @Test("The launch sweep covers the chosen save folder, even one that can't be reached")
    func sweepsTheChosenFolder() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        rig.defaults.set("/Volumes/not-mounted-\(rig.root.lastPathComponent)", forKey: "saveLocationPath")
        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        // A store that can't be read is not a missing model, which would turn
        // Stems off, before the sweep or after it.
        try FileManager.default.createDirectory(at: rig.modelsFolder, withIntermediateDirectories: true)
        let folder = rig.modelsFolder.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        await rig.launch()
        #expect(rig.queue.isEnabled)
        #expect(rig.files.sweeps.map { $0.directories.map(\.path) } == [["/Volumes/not-mounted-\(rig.root.lastPathComponent)"]])
        #expect(rig.files.mainThreadCallCount == 0)
    }

    @Test("With Stems off, a launch looks into no folder of the user's")
    func offSweepsNothing() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        #expect(rig.files.sweeps.isEmpty && rig.files.listedSweeps.isEmpty)
        #expect(rig.files.identityReadCount == 0)
    }

    // MARK: - Another running copy

    private func stemsDirectory(of rig: StemsAppRig) -> URL { rig.queueFile.deletingLastPathComponent() }

    /// "Quit and reopen" starts this copy before the last one has gone. That
    /// one writes the queue as it quits, and this one must read what it wrote.
    @Test("With Stems on, a copy that starts beside another reads nothing until that one is gone, and records meanwhile")
    func waitsForTheOtherCopy() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        let other = try await OtherCopy(holdingLockIn: stemsDirectory(of: rig))
        rig.compose()
        rig.delegate.connectStems(to: rig.recorder)
        await waitUntil("the launch to get to the other copy") { rig.components.capability != nil }

        let take = try await rig.recordTake()
        await settle()
        #expect(!rig.queue.hasReadFile && !rig.models.isStateKnown)
        #expect(rig.components.machinePolicy == nil)

        let job = StemJob(id: UUID(), takePath: take.path, identity: FileIdentity(atPath: take.path), formatRawValue: "wav",
                          enqueuedAt: Date(), attempts: 0, phase: .queued, gain: nil)
        try JSONEncoder().encode(StemQueueFile(jobs: [job])).write(to: rig.queueFile)
        other.crash()
        // There is no model here to run it with, which only a queue that has
        // read the job has anything to say about.
        await waitUntil("the other copy's last write") { rig.queue.lastOutcome?.reason == "model" }
        #expect(rig.queue.hasReadFile && rig.models.isStateKnown)
    }

    @Test("With Stems off, nothing waits for another copy, and no lock or folder is made")
    func offLocksNothing() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        await settle()
        #expect(rig.names(in: rig.appDataFolder) == nil)

        await rig.startNextLaunch()
        let other = try await OtherCopy(holdingLockIn: stemsDirectory(of: rig))
        await rig.launch()
        #expect(rig.queue.isLoaded)
        withExtendedLifetime(other) {}
    }

    @Test("A copy that quits while it waits for another starts nothing")
    func quitsWhileWaiting() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        let other = try await OtherCopy(holdingLockIn: stemsDirectory(of: rig))
        rig.compose()
        rig.delegate.connectStems(to: rig.recorder)
        await waitUntil("the launch to get to the other copy") { rig.components.capability != nil }
        rig.quit()
        #expect(rig.runner.isTerminating)
        // Only the wait for the lock keeps them now.
        weak var components: StemsComponents?
        components = rig.components
        rig.forgetLaunch()
        #expect(components != nil)
        other.crash()
        await waitUntil("the wait to end") { components == nil }
        #expect(rig.monitor.subscriptionCount == 0)
        #expect(rig.names(in: stemsDirectory(of: rig)) == [StemsProcessLock.fileName])
    }
}

// MARK: - With a model

#if DEBUG
@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct StemsModelWiringTests {

    /// A launch with the stand-in installed and one take waiting in the queue,
    /// none of its delays served yet, and then the quit after it.
    private func rigWithAWaitingJob() async throws -> (rig: StemsAppRig, take: URL) {
        let rig = try StemsAppRig()
        try await rig.launch(installing: "gains")
        let take = try await rig.recordTake()
        await rig.queue.waitUntilSettled()
        await rig.startNextLaunch()
        #expect(try rig.readQueueFile().jobs.map(\.takePath) == [take.path])
        return (rig, take)
    }

    /// After an OS update the model is there but not ready. Its jobs wait, and
    /// a take finished meanwhile joins them.
    @Test("Jobs wait while the model is warmed after an OS update, and run when it is ready")
    func preparingKeepsTheJobs() async throws {
        let (rig, take) = try await rigWithAWaitingJob()
        defer { Task { await rig.tearDown() } }
        rig.spy.set { $0.osBuild = "26B200" }

        await rig.launch()
        #expect(rig.models.state == .preparing)
        #expect(rig.queue.isEnabled)
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        // The manager's launch delay is on the clock the runner's is on.
        await waitUntil("both launch delays") { rig.clock.sleeperCount == 2 }
        #expect(rig.clock.nextDeadline == 10)
        #expect(rig.runner.attemptsStarted == 0)

        rig.clock.advance(by: 10)
        await waitUntil("the warm-up", timeout: ModelInstallRig.coreMLTimeout) { rig.models.isModelReady }
        // Nothing but the model becoming ready can start it now.
        await rig.waitForOutcome(.done)
        #expect(rig.queue.status(for: take) == .done(folder: rig.stemsFolder(of: take)))
    }

    @Test("Jobs wait while the model has failed, and are still there at the next launch")
    func failedKeepsTheJobs() async throws {
        let (rig, take) = try await rigWithAWaitingJob()
        defer { Task { await rig.tearDown() } }
        rig.spy.set {
            $0.osBuild = "26B200"
            $0.beforeLoad = { _ in throw SeparationError.modelUnavailable }
            $0.beforeCompile = { throw SeparationError.modelUnavailable }
        }

        await rig.launch()
        await waitUntil("both launch delays") { rig.clock.sleeperCount == 2 }
        rig.clock.advance(by: 10)
        await waitUntil("the failure", timeout: ModelInstallRig.coreMLTimeout) { rig.models.state == .failed(.notWorking) }
        await settle()
        #expect(rig.queue.isEnabled)
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        #expect(rig.queue.lastOutcome == nil)
        #expect(rig.runner.attemptsStarted == 0)
        await rig.queue.waitUntilSettled()
        #expect(try rig.readQueueFile().jobs.map(\.takePath) == [take.path])
    }

    /// Deleted between two launches: the store's first answer is "nothing
    /// installed". It may come before the queue has read its file, and the
    /// jobs in that file must still go for the right reason.
    @Test("A model gone at launch clears the jobs on disk, with that as the reason")
    func goneAtLaunchClearsTheJobs() async throws {
        let (rig, _) = try await rigWithAWaitingJob()
        defer { Task { await rig.tearDown() } }
        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        rig.defaults.removeObject(forKey: StemsFeature.devArchivePathDefaultsKey)
        rig.defaults.removeObject(forKey: StemsFeature.devArchiveSHA256DefaultsKey)
        try FileManager.default.removeItem(at: rig.modelsFolder.appending(path: "local"))
        // The recordings never answer either, and nothing here waits for them.
        rig.files.hold()
        let (sweeps, reads) = (rig.files.sweeps.count, rig.files.identityReadCount)

        rig.compose()
        rig.queue.holdWrites()
        rig.delegate.connectStems(to: rig.recorder)
        await waitUntil("the store's answer") { rig.models.state == .unavailable && rig.models.isStateKnown }
        await settle()
        #expect(rig.queue.isEnabled, "the queue's file was to be read after the store's answer")
        rig.queue.releaseWrites()
        await waitUntil("the queue to be cleared") { !rig.queue.isEnabled && rig.queue.jobs.isEmpty }
        // Off by now, so no folder of the user's is looked into any more.
        await waitUntil("the rest of the launch") { rig.queue.isLoaded }
        #expect(rig.files.sweeps.count == sweeps && rig.files.identityReadCount == reads)

        #expect(!rig.queue.isEnabled)
        #expect(rig.queue.lastOutcome?.reason == "model")
        await rig.queue.waitUntilSettled()
        #expect(try rig.readQueueFile().jobs.isEmpty)
        #expect(!rig.defaults.bool(forKey: StemsFeature.enabledPreferenceKey), "Stems is On with no model")
    }

    // MARK: The model coming and going

    enum Arrival: String, CaseIterable, Sendable { case firstDownload, cancelledThenDownloaded }

    /// No developer session here: the preference alone turns the queue on.
    private func rigWithAnOffer(isOn: Bool) throws -> StemsAppRig {
        let rig = try StemsAppRig()
        let offer = DownloadHarness(payload: try Data(contentsOf: StemFixtures.url(of: "standin-gains.aar")))
        rig.offer = offer
        rig.defaults.set(isOn, forKey: StemsFeature.enabledPreferenceKey)
        return rig
    }

    /// As Settings does it: the preference is stored once a download has begun.
    private func turnOn(_ rig: StemsAppRig) async throws {
        rig.components.status.chooseOn(in: .settings)
        rig.components.status.confirmDownload()
        await waitUntil("the model", timeout: ModelInstallRig.coreMLTimeout) { rig.models.isModelReady }
    }

    private func download(in rig: StemsAppRig) async throws {
        rig.models.startDownload(try #require(rig.offer).entry)
        await waitUntil("the model", timeout: ModelInstallRig.coreMLTimeout) { rig.models.isModelReady }
    }

    @Test("Once a model the user asked for arrives, the queue takes recordings", arguments: Arrival.allCases)
    func aModelThatArrivesTurnsTheQueueOn(_ arrival: Arrival) async throws {
        let rig = try rigWithAnOffer(isOn: false)
        defer { Task { await rig.tearDown() } }
        let offer = try #require(rig.offer)
        await rig.launch()
        #expect(rig.models.state == .notInstalled)
        #expect(!rig.queue.isEnabled, "there is no model to run anything with")

        switch arrival {
        case .firstDownload:
            try await turnOn(rig)
        case .cancelledThenDownloaded:
            let payload = offer.payload
            offer.server.setHandler { _, _ in
                var reply = StubReply.ok(payload)
                reply.pauseAfter = 1000
                return reply
            }
            rig.components.status.chooseOn(in: .settings)
            rig.components.status.confirmDownload()
            await waitUntil("the transfer") { offer.server.pauses == 1 }
            rig.models.cancel()
            #expect(rig.models.state == .notInstalled)
            #expect(!rig.queue.isEnabled)
            offer.server.setHandler { _, _ in .ok(payload) }
            offer.server.release()
            try await turnOn(rig)
        }

        #expect(rig.queue.isEnabled)
        let take = try await rig.recordTake()
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        #expect(rig.defaults.bool(forKey: StemsFeature.enabledPreferenceKey))
    }

    @Test("With the preference off, a model that arrives turns nothing on")
    func aModelThatArrivesWithStemsOff() async throws {
        let rig = try rigWithAnOffer(isOn: false)
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        try await download(in: rig)
        #expect(!rig.queue.isEnabled)

        // Turned off while the model is away, it stays off when it comes back.
        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        rig.components.stemsPreferenceDidChange()
        #expect(rig.queue.isEnabled)
        let aside = rig.root.appending(path: "aside", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: rig.modelsFolder, to: aside)
        rig.activate()
        await waitUntil("the model to be missed") { rig.models.state == .notInstalled }
        rig.defaults.set(false, forKey: StemsFeature.enabledPreferenceKey)
        rig.components.stemsPreferenceDidChange()
        try FileManager.default.moveItem(at: aside, to: rig.modelsFolder)
        rig.activate()
        await waitUntil("the model to be found") { rig.models.isModelReady }
        #expect(!rig.queue.isEnabled)
    }

    /// After an OS update, with Stems off: nothing is loaded for a feature
    /// nobody uses. Turned on, the model is warmed before any job gets it.
    @Test("A cold model is left alone while Stems is off, and warmed before the first job once it is on")
    func turningStemsOnWarmsTheModelFirst() async throws {
        let rig = try rigWithAnOffer(isOn: true)
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        try await download(in: rig)
        await rig.startNextLaunch()
        rig.defaults.set(false, forKey: StemsFeature.enabledPreferenceKey)
        let load = HoldPoint()
        rig.spy.set {
            $0.osBuild = "26B200"
            $0.beforeLoad = { _ in await load.pass() }
        }
        let loads = rig.spy.loadCount

        await rig.launch()
        #expect(rig.models.state == .installed(version: "1.0.0"))
        #expect(!rig.models.isModelReady)
        await settle()
        #expect(rig.clock.sleeperCount == 0, "something waits for the launch delay to pass")
        rig.clock.advance(by: 10)
        await settle()
        #expect(rig.spy.loadCount == loads, "warmed with Stems off")

        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        rig.components.stemsPreferenceDidChange()
        #expect(rig.models.state == .preparing)
        #expect(rig.queue.isEnabled)
        await waitUntil("the warm-up") { load.arrivals == 1 }
        let take = try await rig.recordTake()
        await rig.passDelaysAfterTake()
        await settle()
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        #expect(rig.runner.attemptsStarted == 0, "a job got a cold model")

        load.open()
        await waitUntil("the job to start", timeout: ModelInstallRig.coreMLTimeout) { rig.runner.attemptsStarted == 1 }
        #expect(rig.models.isModelReady)

        rig.defaults.set(false, forKey: StemsFeature.enabledPreferenceKey)
        rig.components.stemsPreferenceDidChange()
        #expect(!rig.queue.isEnabled && rig.queue.jobs.isEmpty)
    }

    /// Both copies were started with Stems off, so neither has the lock yet.
    @Test("Stems turned on beside another copy that has it on: takes are queued, and none is split until that one is gone")
    func turnedOnBesideAnotherCopy() async throws {
        let rig = try rigWithAnOffer(isOn: false)
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        try await download(in: rig)
        #expect(rig.names(in: rig.appDataFolder)?.contains("Stems") == false)
        let other = try await OtherCopy(holdingLockIn: rig.queueFile.deletingLastPathComponent())

        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        rig.components.stemsPreferenceDidChange()
        #expect(rig.queue.isEnabled)
        let take = try await rig.recordTake()
        await rig.passDelaysAfterTake()
        await settle()
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        #expect(rig.runner.attemptsStarted == 0, "both copies may be splitting")
        let report = try #require(rig.diagnostics?())
        #expect(report.isTurnedOn == true)
        #expect(report.isFolderInUseElsewhere)
        #expect(StemsDiagnostics.lines(for: report).contains("On hold: another copy of the app has the folder"))

        other.crash()
        await waitUntil("the job to start") { rig.runner.attemptsStarted == 1 }
        #expect(rig.diagnostics?().isFolderInUseElsewhere == false)
    }

    /// The recorder asks whether anyone wants its takes as each one starts.
    @Test("A take started before this Mac has answered what it is is queued when it ends")
    func aTakeStartedAtOnceIsNotMissed() async throws {
        let (rig, first) = try await rigWithAWaitingJob()
        defer { Task { await rig.tearDown() } }
        let answer = DispatchSemaphore(value: 0)
        rig.hardwareGate = answer
        rig.compose()
        rig.delegate.connectStems(to: rig.recorder)
        let take = try await rig.writeTake()
        rig.controller.fileURL = take
        await rig.recorder.startRecording()
        #expect(rig.components.capability == nil)

        answer.signal()
        await waitUntil("the launch") { rig.queue.isLoaded && rig.models.isModelReady }
        rig.durationClock.advance(by: 10.5)
        await rig.recorder.stopRecording()
        #expect(rig.queue.jobs.last?.takePath == take.path)
        #expect(rig.queue.jobs.first?.takePath == first.path)
    }

    @Test("Coming back to the app tries a job whose volume didn't answer again")
    func activationTriesASlowVolumeAgain() async throws {
        let rig = try StemsAppRig(identityTimeout: 2)
        defer { Task { await rig.tearDown() } }
        try await rig.launch(installing: "gains")
        try await rig.recordTake()
        await rig.queue.waitUntilSettled()
        rig.files.holdHeaders()
        await rig.passDelaysAfterTake()
        await waitUntil("the read to be given up on") {
            rig.files.headerReadCount > 0 && rig.runner.wakeWaiterCount == 1
        }
        let reads = rig.files.headerReadCount
        rig.files.release()
        await settle()
        #expect(rig.files.headerReadCount == reads, "something other than the app coming forward helped")

        rig.activate()
        await waitUntil("another try") { rig.files.headerReadCount == reads + 1 }
        #expect(rig.files.mainThreadCallCount == 0)
    }

    /// Two takes the queue must leave alone, for reasons only the app knows:
    /// one the user recovered after a crash, and the one being recorded.
    @Test("A recovered take and the open take's file are never split", arguments: ["recovered", "ineligible"])
    func protectedTakesAreSkipped(reason: String) async throws {
        let (rig, take) = try await rigWithAWaitingJob()
        defer { Task { await rig.tearDown() } }
        if reason == "recovered" {
            let identity = try #require(FileIdentity(atPath: take.path))
            RecoveredRecordingsStore(defaults: rig.defaults).save([take.path: identity])
        } else {
            // Straight on the controller, so that the gate stays open and only
            // the session's own file can be what stops the job.
            rig.controller.fileURL = take
            _ = try await rig.controller.startRecording(format: .wav)
        }

        await rig.launch()
        await waitUntil("the model to be ready") { rig.models.isModelReady }
        await rig.passLaunchDelay()
        await rig.waitForOutcome(.skipped)
        #expect(rig.queue.lastOutcome?.reason == reason)
        #expect(rig.runner.attemptsStarted == 0)
        #expect(rig.stemsFolders.isEmpty)
    }
}
#endif

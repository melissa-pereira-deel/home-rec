//
//  StemsDriveTests.swift
//  HomeRecTests
//
//  Takes on a drive that is unplugged or ejected before their stems are done
//  (BL-197): the job waits and comes back, the drive is let go of in time, and
//  nothing else is held up. The last test ejects a real volume while a real
//  attempt has files open on it.
//

import AppKit
import Foundation
import Testing
@testable import HomeRec

// MARK: - The queue

@MainActor
struct StemQueueDriveTests {

    /// A folder standing in for a drive, with one waiting take on it.
    private func drive(in h: StemJobQueueHarness) throws -> URL {
        let drive = h.root.appendingPathComponent("Stick", isDirectory: true)
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        return drive
    }

    @Test("A take whose drive is away keeps its place, and the takes behind it are split meanwhile")
    func awayTakeWaits() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let queue = await h.makeLoadedQueue()
        let onStick = try await h.finalizeNewTake(into: queue, in: stick)
        let onMac = try await h.finalizeNewTake(into: queue)

        h.probe.setUnplugged(true, drive: stick)
        #expect(await queue.nextJobForAttempt()?.takePath == onMac.path)
        #expect(queue.jobs.map(\.takePath) == [onStick.path, onMac.path])
        queue.setPauseReasons([.battery])
        #expect(queue.status(for: onMac) == .paused(.battery), "the pause is shown on the job it holds back")
        queue.setPauseReasons([])

        h.probe.setUnplugged(false, drive: stick)
        let runner = SpyStemJobRunner()
        queue.runner = runner
        await queue.drivesDidChange()
        #expect(runner.runnableCount == 1)
        #expect(await queue.nextJobForAttempt()?.takePath == onStick.path)
        #expect(queue.awayJobIDs.isEmpty)
        #expect(h.probe.mainThreadCallCount == 0)
    }

    @Test("A drive pulled out as its header is read doesn't make the take look unfinished")
    func pulledOutDuringTheHeaderRead() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let queue = await h.makeLoadedQueue()
        let take = try await h.finalizeNewTake(into: queue, in: stick)
        h.probe.unfinalizedPaths = [take.path]
        h.probe.holdHeaders()

        async let next = queue.nextJobForAttempt()
        await waitUntil("the header read") { h.probe.headerReadCount == 1 }
        h.probe.setUnplugged(true, drive: stick)
        h.probe.release()

        #expect(await next == nil)
        #expect(queue.jobs.map(\.takePath) == [take.path])
    }

    @Test("A take whose drive goes as it closes is confirmed when the drive returns")
    func unpluggedAsTheTakeCloses() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let queue = await h.makeLoadedQueue()
        let url = try h.makeTakeFile(in: stick)
        let take = h.take(at: url)
        h.probe.setUnplugged(true, drive: stick)

        queue.takeDidFinalize(take)
        await queue.waitUntilSettled()
        #expect(queue.jobs.count == 1)
        #expect(queue.jobs.first?.identity == nil)

        h.probe.setUnplugged(false, drive: stick)
        await queue.drivesDidChange()
        await queue.waitUntilSettled()
        #expect(queue.jobs.first?.identity == FileIdentity(atPath: url.path))
        #expect(await queue.nextJobForAttempt()?.takePath == url.path)
    }

    /// By the time the launch scan ends, the drive's event has gone by.
    @Test("A drive that comes back between the launch scan's look at its take and the scan's end has the take confirmed")
    func driveReturnsDuringTheLaunchScan() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let seed = await h.makeLoadedQueue()
        let onStick = try h.makeTakeFile(in: stick)
        let take = h.take(at: onStick)
        h.probe.setUnplugged(true, drive: stick)
        seed.takeDidFinalize(take)
        await seed.waitUntilSettled()
        let onMac = try await h.finalizeNewTake(into: seed)
        #expect(try h.readQueueFile().jobs.map(\.identity) == [nil, FileIdentity(atPath: onMac.path)])

        // The jobs are looked at in order: at the second, the first is done.
        var dependencies = h.dependencies()
        let identity = dependencies.fileSystem.identity
        dependencies.fileSystem.identity = { [probe = h.probe] path in
            if path == onMac.path { probe.setUnplugged(false, drive: stick) }
            return identity(path)
        }
        let queue = StemJobQueue(directory: h.stemsDirectory, isEnabled: true, dependencies: dependencies)
        await queue.load()
        await queue.waitUntilSettled()
        #expect(queue.jobs.map(\.takePath) == [onStick.path, onMac.path])
        #expect(queue.jobs.first?.identity == FileIdentity(atPath: onStick.path))
        #expect(await queue.nextJobForAttempt()?.takePath == onStick.path)
        #expect(h.probe.mainThreadCallCount == 0)
    }

    /// The only waiting job is the take's, asked about once more and with no
    /// answer in time: that says nothing about the take.
    private func expectStillWaiting(_ take: URL, _ queue: StemJobQueue, _ h: StemJobQueueHarness,
                                    sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let job = try #require(queue.jobs.first, "the job was dropped", sourceLocation: sourceLocation)
        #expect(job.takePath == take.path && job.identity == nil, sourceLocation: sourceLocation)
        #expect(try h.readQueueFile().jobs.first?.id == job.id, sourceLocation: sourceLocation)
        #expect(queue.lastOutcome == nil, sourceLocation: sourceLocation)

        // It has answered by the next event.
        h.probe.release()
        await queue.drivesDidChange()
        await queue.waitUntilSettled()
        #expect(await queue.nextJobForAttempt()?.id == job.id, sourceLocation: sourceLocation)
    }

    private func expectNoSkip(of job: UUID, _ h: StemJobQueueHarness,
                              sourceLocation: SourceLocation = #_sourceLocation) throws {
        let lines = try h.logLines(about: job)
        #expect(lines.contains { $0.contains("stems.enqueue") }, "the log can't be read", sourceLocation: sourceLocation)
        #expect(!lines.contains { $0.contains("stems.skip") }, sourceLocation: sourceLocation)
    }

    @Test("A take whose drive is back but doesn't answer in time waits for the next event")
    func slowDriveAfterItsEvent() async throws {
        let h = try StemJobQueueHarness(probe: FileSystemProbe(identityTimeout: 0.5))
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let queue = await h.makeLoadedQueue()
        let url = try h.makeTakeFile(in: stick)
        let take = h.take(at: url)
        h.probe.setUnplugged(true, drive: stick)
        queue.takeDidFinalize(take)
        await queue.waitUntilSettled()
        let id = try #require(queue.jobs.first?.id)

        h.probe.setUnplugged(false, drive: stick)
        h.probe.hold()
        await queue.drivesDidChange()
        await queue.waitUntilSettled()
        try expectNoSkip(of: id, h)
        try await expectStillWaiting(url, queue, h)
    }

    @Test("A take that is no longer on its drive when that returns is dropped")
    func driveReturnsWithoutTheTake() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let queue = await h.makeLoadedQueue()
        let url = try h.makeTakeFile(in: stick)
        let take = h.take(at: url)
        h.probe.setUnplugged(true, drive: stick)
        queue.takeDidFinalize(take)
        await queue.waitUntilSettled()
        #expect(queue.jobs.count == 1)

        try FileManager.default.removeItem(at: url)
        h.probe.setUnplugged(false, drive: stick)
        await queue.drivesDidChange()
        await queue.waitUntilSettled()
        #expect(queue.jobs.isEmpty)
        #expect(queue.lastOutcome?.outcome == .skipped)
    }

    @Test("A take whose drive came back during the launch scan but doesn't answer in time waits for the next event")
    func slowDriveAfterTheLaunchScan() async throws {
        let h = try StemJobQueueHarness(probe: FileSystemProbe(identityTimeout: 0.5))
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let seed = await h.makeLoadedQueue()
        let onStick = try h.makeTakeFile(in: stick)
        let take = h.take(at: onStick)
        h.probe.setUnplugged(true, drive: stick)
        seed.takeDidFinalize(take)
        await seed.waitUntilSettled()
        let id = try #require(seed.jobs.first?.id)
        let onMac = try await h.finalizeNewTake(into: seed)

        // The jobs are looked at in order: at the second, the first is done.
        var dependencies = h.dependencies()
        let identity = dependencies.fileSystem.identity
        dependencies.fileSystem.identity = { [probe = h.probe] path in
            let found = identity(path)
            if path == onMac.path {
                probe.setUnplugged(false, drive: stick)
                probe.hold()
            }
            return found
        }
        let queue = StemJobQueue(directory: h.stemsDirectory, isEnabled: true, dependencies: dependencies)
        let reads = h.probe.identityReadCount
        await queue.load()
        await queue.waitUntilSettled()
        #expect(h.probe.identityReadCount - reads == 3, "the take wasn't asked about again")
        try expectNoSkip(of: id, h)
        try await expectStillWaiting(onStick, queue, h)
    }

    /// From a build that didn't say which file the recorder made: a file made
    /// after the job can't be its take.
    @Test("When a drive returns, a job that doesn't say which file is its take's adopts only one that predates it",
          arguments: [1.0, -1.0])
    func jobWithoutItsFileWhenTheDriveReturns(enqueuedAfterFile: TimeInterval) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let url = try h.makeTakeFile(in: stick)
        let created = try #require(FileIdentity(atPath: url.path)?.creationDate)
        let job = StemJob(id: UUID(), takePath: url.path, identity: nil, formatRawValue: "wav",
                          enqueuedAt: created.addingTimeInterval(enqueuedAfterFile), attempts: 0, phase: .queued, gain: nil)
        try h.writeQueueFile(StemQueueFile(jobs: [job]))
        h.probe.setUnplugged(true, drive: stick)
        let queue = await h.makeLoadedQueue()
        await queue.waitUntilSettled()
        #expect(queue.jobs == [job])

        h.probe.setUnplugged(false, drive: stick)
        await queue.drivesDidChange()
        await queue.waitUntilSettled()
        #expect(queue.jobs.map(\.identity) == (enqueuedAfterFile > 0 ? [FileIdentity(atPath: url.path)] : []))
        #expect(queue.lastOutcome?.reason == (enqueuedAfterFile > 0 ? nil : "moved"))
    }

    @Test("A launch without the drive forgets nothing that is on it")
    func relaunchWhileAway() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let first = await h.makeLoadedQueue()
        let waiting = try await h.finalizeNewTake(into: first, in: stick)
        let split = try await h.finalizeNewTake(into: first, in: stick)
        let folder = stick.appendingPathComponent("split stems", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let attempt = try #require(first.beginAttempt(jobID: first.jobs[1].id))
        first.finishAttempt(attempt, with: .done(folder: folder))
        // A folder an attempt left behind when the drive was pulled out.
        let leftover = try h.makeTempFolder(in: stick)
        #expect(await first.recordPendingCleanup(leftover))
        first.clearPendingCleanup(leftover, isLeftBehind: true)
        await first.waitUntilSettled()

        h.probe.setUnplugged(true, drive: stick)
        let second = await h.makeLoadedQueue()
        #expect(second.jobs == first.jobs)
        #expect(second.pendingCleanup == [leftover.path])
        #expect(second.awayJobIDs == Set(second.jobs.map(\.id)))
        #expect(await second.nextJobForAttempt() == nil)
        #expect(second.status(for: split) == .done(folder: folder))

        // With the drive here, a take that has gone is still forgotten.
        h.probe.setUnplugged(false, drive: stick)
        try FileManager.default.removeItem(at: waiting)
        let third = await h.makeLoadedQueue()
        #expect(third.jobs.map(\.takePath) == [split.path])
        #expect(third.lastOutcome?.reason == "moved")
    }

    /// FAT32 keeps local time, so a trip moves every time on the drive.
    @Test("A FAT32 take is still the same one in another time zone, and another file is not", arguments: [true, false])
    func otherTimeZone(isSameTake: Bool) async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let first = await h.makeLoadedQueue()
        let url = try h.makeTakeFile()
        let stamp = FATFileStamp(volumeID: UUID().uuidString, bytes: 4_096, modifiedAfterCreation: 12)
        let real = try #require(FileIdentity(atPath: url.path))
        let created = try #require(real.creationDate)
        let saved = FileIdentity(fileNumber: real.fileNumber, creationDate: created, fatStamp: stamp)
        let now = FileIdentity(fileNumber: real.fileNumber,
                               creationDate: created.addingTimeInterval(isSameTake ? 3 * 3_600 : 3 * 3_600 + 60), fatStamp: stamp)
        first.takeDidFinalize(h.take(at: url))
        await first.waitUntilSettled()
        var file = try h.readQueueFile()
        file.jobs[0].identity = saved
        try h.writeQueueFile(file)

        var dependencies = h.dependencies()
        dependencies.fileSystem.identity = { _ in now }
        let queue = StemJobQueue(directory: h.stemsDirectory, isEnabled: true, dependencies: dependencies)
        await queue.load()
        let next = await queue.nextJobForAttempt()

        #expect(queue.jobs.count == (isSameTake ? 1 : 0))
        // From here on the attempt accepts no difference at all.
        #expect(next?.identity == (isSameTake ? now : nil))
        #expect(queue.jobs.first?.identity == next?.identity)
    }

    @Test("Nothing on a volume being ejected is opened, and its neighbours are not mistaken for it")
    func beingEjected() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let stick = try drive(in: h)
        let queue = await h.makeLoadedQueue()
        let take = try await h.finalizeNewTake(into: queue, in: stick)
        let reads = h.probe.identityReadCount

        queue.setBeingEjected(true, volume: stick.path)
        #expect(await queue.nextJobForAttempt() == nil)
        #expect(queue.beginAttempt(jobID: queue.jobs[0].id) == nil)
        #expect(h.probe.identityReadCount == reads)
        #expect(!queue.isBeingEjected(stick.path + " 2/take.wav"))

        queue.setBeingEjected(false, volume: stick.path)
        #expect(await queue.nextJobForAttempt()?.takePath == take.path)
    }
}

// MARK: - The runner

@MainActor
struct StemRunnerDriveTests {

    /// With a clock of its own, so a test can tell its wait from the runner's.
    private func watcher(for rig: StemRunnerRig, center: NotificationCenter = NotificationCenter(),
                         clock: ManualPollClock = ManualPollClock()) -> StemsDriveWatcher {
        StemsDriveWatcher(queue: rig.queue, runner: rig.runner, clock: clock, workspaceCenter: center) { _ in nil }
    }

    @Test("An eject waits for the attempt and its temporary folder, and the job is split when the drive returns")
    func ejectDuringAnAttempt() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let center = NotificationCenter()
        let drives = watcher(for: rig, center: center)
        let stick = rig.files.saveDirectory
        let take = try await rig.recordTake()
        rig.engine.park(beforeBlock: 2, ignoresCancellation: true)
        await rig.passResumeDelay()
        await waitUntil("the attempt to be under way") { rig.engine.isParked }

        var mayGo = false
        let eject = Task {
            await drives.prepareForEject(of: stick.path)
            mayGo = true
        }
        await waitUntil("the attempt to be asked to stop") { rig.runner.isCurrentAttemptCancelled == true }
        await settle()
        #expect(!mayGo, "the drive was let go of with an attempt on it")

        rig.engine.release()
        await eject.value
        #expect(rig.runner.currentAttempt == nil)
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.jobs.first?.attempts == 0)
        await settle()
        #expect(rig.runner.attemptsStarted == 1, "a new attempt started on a drive that is leaving")

        rig.files.probe.setUnplugged(true, drive: stick)
        let userInfo = [NSWorkspace.volumeURLUserInfoKey: stick]
        center.post(name: NSWorkspace.didUnmountNotification, object: nil, userInfo: userInfo)
        await settle()
        #expect(rig.runner.attemptsStarted == 1)
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])

        rig.files.probe.setUnplugged(false, drive: stick)
        center.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: userInfo)
        await waitUntil("the stems") { rig.stemsFolders().count == 1 }
        #expect(rig.runner.attemptsStarted == 2)
    }

    @Test("Stems that are finished but held for a take don't stay on a drive that is leaving")
    func ejectWhileHoldingFinishedStems() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let drives = watcher(for: rig)
        try await rig.recordTake()
        rig.performer.holdNextBeforeReturning()
        await rig.passResumeDelay()
        await waitUntil("the stems to be done") { rig.performer.isHolding }
        try await rig.startTake()
        rig.performer.releaseHold()
        await waitUntil("the stems to be held for the take") { rig.runner.isHoldingFinishedStems }

        await drives.prepareForEject(of: rig.files.saveDirectory.path)

        #expect(!rig.runner.isHoldingFinishedStems)
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.jobs.first?.phase == .queued)
        #expect(rig.queue.jobs.first?.attempts == 0)
    }

    @Test("Ejecting another drive disturbs nothing, and a drive that stays after all is used again")
    func otherDriveAndRefusedEject() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let grace = ManualPollClock()
        let drives = watcher(for: rig, clock: grace)
        try await rig.recordTake()
        rig.engine.park(beforeBlock: 2)
        await rig.passResumeDelay()
        await waitUntil("the attempt to be under way") { rig.engine.isParked }

        await drives.prepareForEject(of: rig.files.saveDirectory.path + " 2")
        #expect(rig.runner.isCurrentAttemptCancelled == false)

        rig.engine.release()
        await waitUntil("the stems") { rig.stemsFolders().count == 1 }

        await drives.prepareForEject(of: rig.files.saveDirectory.path)
        try await rig.recordTake()
        await rig.passResumeDelay()
        await settle()
        #expect(rig.runner.attemptsStarted == 1)
        // Of the two ejects: only the second is for a drive with work on it.
        #expect(grace.sleeperCount == 2)
        grace.advance(by: StemsDriveWatcher.ejectGracePeriod)
        await waitUntil("the drive to be used again") { rig.stemsFolders().count == 2 }
    }

    enum LostDuring: CaseIterable { case separation, unnoticed, commitRead, rename }

    private func setWritable(_ isWritable: Bool, _ folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: isWritable ? 0o755 : 0o555], ofItemAtPath: folder.path)
    }

    /// Pulled out with no eject, so what comes back is an error, or stems that
    /// can't be put anywhere.
    @Test("A drive pulled out in the middle costs the job nothing", arguments: LostDuring.allCases)
    func pulledOut(during moment: LostDuring) async throws {
        final class Box { weak var rig: StemRunnerRig? }
        let box = Box()
        let failingOnce: @MainActor (PreparedStems) throws -> URL = { prepared in
            guard let rig = box.rig, rig.runner.attemptsStarted == 1 else { return try StemLayout.commit(prepared) }
            rig.files.probe.setUnplugged(true, drive: rig.files.saveDirectory)
            throw CocoaError(.fileNoSuchFile)
        }
        let rig = try await StemRunnerRig(commit: moment == .rename ? failingOnce : nil)
        box.rig = rig
        defer { Task { await rig.tearDown() } }
        let stick = rig.files.saveDirectory
        let take = try await rig.recordTake()
        switch moment {
        case .separation, .unnoticed:
            rig.files.probe.setExternal()
            rig.performer.update { $0.errorAfterRun = SeparationError.inputUnreadable }
            rig.engine.park(beforeBlock: 2)
        case .commitRead:
            rig.performer.holdNextBeforeReturning()
        case .rename:
            break
        }
        await rig.passResumeDelay()
        switch moment {
        case .separation:
            await waitUntil("the attempt to be under way") { rig.engine.isParked }
            rig.files.probe.setUnplugged(true, drive: stick)
            rig.engine.release()
        case .unnoticed:
            await waitUntil("the attempt to be under way") { rig.engine.isParked }
            // Nothing on it can be deleted any more, either.
            try setWritable(false, stick)
            rig.engine.release()
            await waitUntil("the failure") { rig.clock.sleeperCount == 1 }
            #expect(rig.queue.currentAttempt != nil, "it was called a failure too soon")
            rig.files.probe.setUnplugged(true, drive: stick)
            rig.clock.advance(by: 2)
        case .commitRead:
            await waitUntil("the stems to be done") { rig.performer.isHolding }
            rig.files.probe.setUnplugged(true, drive: stick)
            rig.performer.releaseHold()
        case .rename:
            break
        }
        await waitUntil("the attempt to end") { rig.runner.attemptsStarted == 1 && rig.runner.liveAttempts == 0 }
        await rig.waitForRunnerIdle()
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        #expect(rig.queue.jobs.first?.phase == .queued)
        #expect(rig.queue.jobs.first?.attempts == 0)
        #expect(rig.queue.pendingCleanup.count == 1, "a folder on the drive was forgotten")
        #expect(rig.runner.attemptsStarted == 1)

        rig.performer.update { $0.errorAfterRun = nil }
        try setWritable(true, stick)
        rig.files.probe.setUnplugged(false, drive: stick)
        await rig.queue.drivesDidChange()
        await waitUntil("the stems") { rig.stemsFolders().count == 1 }
        await rig.waitForRunnerIdle()
        #expect(rig.queue.pendingCleanup.isEmpty)
        #expect(rig.temporaryFolders().isEmpty)
    }

    @Test("A failure on a drive that is still here after a moment is a failure")
    func failureOnAConnectedDrive() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.files.probe.setExternal()
        rig.performer.update { $0.errorAfterRun = StemWriterError.writeFailed }
        let take = try await rig.recordTake()
        await rig.passResumeDelay()
        await waitUntil("the failure") { rig.runner.attemptsStarted == 1 && rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 2)
        await waitUntil("the job to have failed") { rig.queue.status(for: take) == .failed(.writeFailed) }
        #expect(rig.runner.attemptsStarted == 1)
    }

    @Test("A take that starts while a lost drive is being noticed doesn't make it a failure")
    func takeStartsBeforeTheDriveIsMissed() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.files.probe.setExternal()
        rig.performer.update { $0.errorAfterRun = SeparationError.inputUnreadable }
        let take = try await rig.recordTake()
        await rig.passResumeDelay()
        await waitUntil("the failure") { rig.runner.attemptsStarted == 1 && rig.clock.sleeperCount == 1 }

        try await rig.startTake()
        await rig.waitForRunnerIdle()
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        #expect(rig.queue.jobs.first?.phase == .queued)
        #expect(rig.queue.jobs.first?.attempts == 0)

        rig.performer.update { $0.errorAfterRun = nil }
        await rig.stopTake()
        await rig.passResumeDelay()
        await waitUntil("the stems of both") { rig.stemsFolders().count == 2 }
    }

    @Test("Memory pressure before the unplug notification costs an attempt only on a connected drive",
          arguments: [true, false])
    func pressureDuringPrediction(hasGone: Bool) async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.files.probe.setExternal()
        rig.engine.park(beforeBlock: 2, ignoresCancellation: true)
        try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("an active prediction") { rig.engine.isParked }

        if hasGone { rig.files.probe.setUnplugged(true, drive: rig.files.saveDirectory) }
        rig.runner.setMachinePauseReasons([.memoryPressure])
        rig.engine.release()
        await rig.waitForRunnerIdle()
        #expect(rig.queue.jobs.first?.phase == .queued)
        #expect(rig.queue.jobs.first?.attempts == (hasGone ? 0 : 1))
    }

    @Test("Memory that runs short while a lost drive is being noticed costs an attempt only if the drive is still here",
          arguments: [true, false])
    func memoryRunsShortBeforeTheDriveIsMissed(hasGone: Bool) async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.files.probe.setExternal()
        rig.performer.update { $0.errorAfterRun = SeparationError.inputUnreadable }
        let take = try await rig.recordTake()
        await rig.passResumeDelay()
        await waitUntil("the failure") { rig.runner.attemptsStarted == 1 && rig.clock.sleeperCount == 1 }

        if hasGone { rig.files.probe.setUnplugged(true, drive: rig.files.saveDirectory) }
        rig.runner.setMachinePauseReasons([.memoryPressure])
        await rig.waitForRunnerIdle()
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        #expect(rig.queue.jobs.first?.phase == .queued)
        #expect(rig.queue.jobs.first?.attempts == (hasGone ? 0 : 1))
    }

    /// The folder can't be deleted while the drive is away, and its space may
    /// be needed for the next attempt.
    @Test("What an attempt left on a drive is gone before the next attempt there starts")
    func leftoversGoFirst() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let stick = h.root.appendingPathComponent("Stick", isDirectory: true)
        try FileManager.default.createDirectory(at: stick, withIntermediateDirectories: true)
        let queue = await h.makeLoadedQueue()
        let leftover = try h.makeTempFolder(in: stick)
        let runner = SpyStemJobRunner()
        queue.runner = runner
        var wasThereAtWake: [Bool] = []
        runner.onRunnable = { wasThereAtWake.append(FileManager.default.fileExists(atPath: leftover.path)) }
        #expect(await queue.recordPendingCleanup(leftover))
        h.probe.setUnplugged(true, drive: stick)
        queue.clearPendingCleanup(leftover, isLeftBehind: true)
        await queue.drivesDidChange()
        #expect(queue.pendingCleanup == [leftover.path])
        #expect(FileManager.default.fileExists(atPath: leftover.path))

        h.probe.setUnplugged(false, drive: stick)
        await queue.drivesDidChange()
        #expect(queue.pendingCleanup.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(wasThereAtWake == [true, false], "the next attempt was let in before the old folder went")
    }

    @Test("Nothing is opened on a drive that is being ejected, not even to tidy it")
    func leftoversWaitForAnEject() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        let queue = await h.makeLoadedQueue()
        let leftover = try h.makeTempFolder(in: h.saveDirectory)
        #expect(await queue.recordPendingCleanup(leftover))
        queue.clearPendingCleanup(leftover, isLeftBehind: true)

        queue.setBeingEjected(true, volume: h.saveDirectory.path)
        await queue.drivesDidChange()
        #expect(FileManager.default.fileExists(atPath: leftover.path))
        queue.setBeingEjected(false, volume: h.saveDirectory.path)
        await queue.drivesDidChange()
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }
}

// MARK: - A real drive

#if DEBUG
@MainActor
@Suite(.serialized, .enabled("Needs hdiutil and Core ML") {
    guard StemsCoreMLGate.isEnabled else { return false }
    return await DiskImage.isAvailable()
})
struct StemsRealDriveTests {

    /// The app's own wiring, asked by macOS itself. Without an answer from the
    /// app the eject fails: the take and the unfinished stems are open.
    @Test("A drive can be ejected while its take is being split, and the stems are made when it returns",
          arguments: [DiskImage.FileSystem.exFAT, .fat32])
    func ejectWhileSplitting(_ fileSystem: DiskImage.FileSystem) async throws {
        try await DiskImage.withVolume(fileSystem) { disk in
            let rig = try StemsAppRig(saveDirectory: disk.volume)
            let files = SavedFileCheck.checkingMounts(of: disk)
            rig.isUnplugged = files.isUnplugged
            rig.watchEjects = { DriveEjectApproval(prepare: $0) }
            let predictions = try await GatedPrediction(standIn: "gains")
            rig.predictions = predictions
            do {
                try await rig.launch(installing: "gains")
                predictions.holdOnce { $0 >= 3 }
                let take = try await rig.recordTake()
                await rig.passDelaysAfterTake()
                await waitUntil("the job to be mid-segment", timeout: StemsAppRig.splitTimeout) { predictions.isHolding }
                #expect(rig.temporaryFolders.count == 1)

                let eject = Task { try await disk.ejectAtFirstTry() }
                await waitUntil("macOS to ask the app", timeout: .seconds(20)) { rig.runner.isCurrentAttemptCancelled == true }
                predictions.release()
                try await eject.value
                #expect(rig.queue.jobs.map(\.takePath) == [StemPath.canonical(take)])
                #expect(rig.queue.pendingCleanup.isEmpty)

                try await disk.attach()
                #expect(rig.temporaryFolders.isEmpty, "a temporary folder was left on the drive")
                rig.drives.post(name: NSWorkspace.didMountNotification, object: nil,
                                userInfo: [NSWorkspace.volumeURLUserInfoKey: disk.volume])
                await rig.waitForOutcome(.done)
                #expect(rig.stemsFolders.count == 1)
            } catch {
                await rig.tearDown()
                throw error
            }
            // Before the volume goes: nothing may be left open on it.
            await rig.tearDown()
        }
    }
}
#endif

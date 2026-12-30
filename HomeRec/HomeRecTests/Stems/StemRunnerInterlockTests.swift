//
//  StemRunnerInterlockTests.swift
//  HomeRecTests
//
//  Quit and updates with a stems job running. Both are guard tests: they wire
//  the real `TerminationCoordinator`, `UpdaterController` and
//  `RelaunchPostponement` to the app's own predicates (`AppSafetyGates`),
//  exactly as the app does, and prove a running job changes none of their
//  answers. If someone ever "helps" by making quit or an update wait for
//  stems, these fail.
//

import Testing
import Foundation
import AppKit
@testable import HomeRec

@MainActor
struct StemRunnerInterlockTests {

    private final class Counter {
        private(set) var count = 0
        func hit() { count += 1 }
    }

    private final class Replies {
        private(set) var values: [Bool] = []
        var count: Int { values.count }
        func record(_ value: Bool) { values.append(value) }
    }

    /// Counts updater effects without constructing Sparkle.
    private final class Checker: UpdateChecking {
        var canCheckForUpdates = true
        private(set) var checks = 0
        func start() throws {}
        func checkForUpdates() { checks += 1 }
    }

    /// The app's wiring (`HomeRecApp`): the predicate is read when AppKit asks,
    /// and the drain is the recorder's.
    private func coordinator(_ rig: StemRunnerRig, drain: Counter, replies: Replies) -> TerminationCoordinator {
        TerminationCoordinator(
            isSafeToQuit: { [weak viewModel = rig.viewModel] in AppSafetyGates.isSafeToQuit(viewModel) },
            drain: { [weak viewModel = rig.viewModel] in
                drain.hit()
                await viewModel?.finishForTermination()
            },
            reply: { replies.record($0) }
        )
    }

    // MARK: - Quit

    @Test("Quit with a job mid-unit is as immediate as idle, and willTerminate cancels without waiting for the engine")
    func quitDuringAJob() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        rig.engine.park(beforeBlock: 2)
        await waitUntil("the job to be mid-attempt") { rig.engine.isParked }

        let drain = Counter()
        let replies = Replies()
        let quit = coordinator(rig, drain: drain, replies: replies)
        #expect(quit.shouldTerminate() == .terminateNow)
        #expect(drain.count == 0)
        #expect(replies.count == 0, "terminateNow is the answer; AppKit waits for no reply")

        // The engine's cleanup can't finish, so anything that waited for
        // stems would hang here.
        rig.engine.holdCleanup()
        rig.center.post(name: NSApplication.willTerminateNotification, object: nil)

        #expect(rig.runner.isTerminating)
        #expect(rig.runner.isCurrentAttemptCancelled == true, "cancelled synchronously, inside the notification")
        #expect(rig.engine.activeRuns == 1, "and nothing waited for the engine to stop")
        await waitUntil("the run's cleanup to be held") { rig.engine.cleanupsHeld == 1 }

        await rig.queue.waitUntilSettled()
        let file = try rig.files.readQueueFile()
        #expect(file.jobs.map(\.takePath) == [take.path])
        #expect(file.jobs.first?.phase == .queued)
        #expect(file.jobs.first?.attempts == 0, "a quit gives its attempt back")
        #expect(file.pendingCleanup.count == 1, "the temporary folder stays listed for the next launch")

        rig.engine.releaseCleanup()
        await waitUntil("the attempt to return") { rig.runner.currentAttempt == nil }
        await settle()
        #expect(rig.runner.attemptsStarted == 1, "nothing starts after willTerminate")
        #expect(rig.temporaryFolders().count == 1, "nothing is deleted at quit")
    }

    enum QuitDuring: CaseIterable { case separation, finishedStemsOnHold }

    /// The process ends as soon as this has returned. A write that is only
    /// scheduled is lost with it, and then the quit counts like a crash.
    @Test("The attempt a quit gives back is given back on disk by the time willTerminate returns", arguments: QuitDuring.allCases)
    func quitIsOnDisk(during moment: QuitDuring) async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        switch moment {
        case .separation:
            rig.engine.park(beforeBlock: 2)
            try await rig.files.finalizeNewTake(into: rig.queue)
            await waitUntil("the job to be mid-attempt") { rig.engine.isParked }
        case .finishedStemsOnHold:
            rig.performer.holdNextBeforeReturning()
            try await rig.files.finalizeNewTake(into: rig.queue)
            await waitUntil("the stems to be finished") { rig.performer.isHolding }
            try await rig.startTake()
            rig.performer.releaseHold()
            await waitUntil("the stems to wait for the take") { rig.runner.liveAttempts == 0 }
        }
        await rig.queue.waitUntilSettled()
        #expect(try rig.files.readQueueFile().jobs.first?.attempts == 1, "a crash from here on has to count")

        rig.center.post(name: NSApplication.willTerminateNotification, object: nil)
        // No await before this: nothing else gets to run in a process that ends.
        let file = try rig.files.readQueueFile()
        #expect(file.jobs.first?.attempts == 0)
        #expect(file.jobs.first?.phase == .queued)
        #expect(file.pendingCleanup.count == 1)
    }

    /// Held writes are the worst case: their queue is suspended, so a wait with
    /// no limit would never end. A disk that doesn't answer is the same to it.
    @Test("A queue file that can't be written holds a quit up for its limit and no longer")
    func quitWithAStalledDisk() async throws {
        let rig = try await StemRunnerRig(quitSaveLimit: 0.05)
        defer { Task { await rig.tearDown() } }
        rig.engine.park(beforeBlock: 2)
        try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("the job to be mid-attempt") { rig.engine.isParked }
        await rig.queue.waitUntilSettled()

        rig.queue.holdWrites()
        rig.center.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(rig.runner.isTerminating)
        #expect(try rig.files.readQueueFile().jobs.first?.attempts == 1, "lost, and the quit has ended all the same")
        rig.queue.releaseWrites()
        await rig.queue.waitUntilSettled()
        #expect(try rig.files.readQueueFile().jobs.first?.attempts == 0)
    }

    @Test("Quit during a take with a job paused: the drain finishes the take once, and no attempt starts before willTerminate")
    func quitDuringATakeWithAJobPaused() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        try await rig.recordTake()
        rig.engine.park(beforeBlock: 2)
        await rig.passResumeDelay()
        await waitUntil("the job to be mid-attempt") { rig.engine.isParked }
        try await rig.startTake()
        await rig.waitForRunnerIdle("the paused attempt to return")

        let drain = Counter()
        let replies = Replies()
        let quit = coordinator(rig, drain: drain, replies: replies)
        rig.durationClock.advance(by: 12)
        #expect(quit.shouldTerminate() == .terminateLater)
        await waitUntil("the drain to finish the take and reply") { replies.count == 1 }
        #expect(drain.count == 1)
        #expect(replies.values == [true])
        #expect(rig.viewModel.state == .idle)

        await rig.queue.waitUntilSettled()
        #expect(rig.queue.jobs.count == 2, "the drained take was enqueued by the hook")
        await settle()
        #expect(rig.runner.attemptsStarted == 1, "the resume delay keeps an attempt from starting inside termination")

        rig.center.post(name: NSApplication.willTerminateNotification, object: nil)
        rig.clock.advance(by: 60)
        await settle()
        #expect(rig.runner.attemptsStarted == 1)
    }

    // MARK: - Sparkle

    @Test("An update check and a relaunch with a job running behave exactly as when idle")
    func updateCheckDuringAJob() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        try await rig.files.finalizeNewTake(into: rig.queue)
        rig.engine.park(beforeBlock: 2)
        await waitUntil("the job to be mid-attempt") { rig.engine.isParked }

        let checker = Checker()
        let isSafeToInstall: @MainActor () -> Bool = { [weak viewModel = rig.viewModel] in
            AppSafetyGates.isSafeToInstall(viewModel)
        }
        let updater = UpdaterController(
            installLocation: .applications,
            isSafeToInstall: isSafeToInstall,
            environment: [:],
            makeUpdater: { _ in checker }
        )
        #expect(updater.canCheckForUpdates)
        updater.checkForUpdates()
        #expect(checker.checks == 1)

        let relaunches = Counter()
        let postponement = RelaunchPostponement(isSafeToInstall: isSafeToInstall)
        #expect(postponement.postpone { relaunches.hit() } == false, "Sparkle relaunches at once; nothing is parked behind stems")
        #expect(rig.runner.currentAttempt != nil, "the job was running throughout")

        // Unchanged with a take open: the update still parks.
        try await rig.startTake()
        #expect(!updater.canCheckForUpdates)
        #expect(postponement.postpone { relaunches.hit() } == true)
        await rig.stopTake()
        postponement.release()
        #expect(relaunches.count == 1)
    }
}

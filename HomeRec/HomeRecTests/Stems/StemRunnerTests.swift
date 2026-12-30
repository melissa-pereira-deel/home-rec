//
//  StemRunnerTests.swift
//  HomeRecTests
//
//  The stems runner against a live take: what happens to an attempt when a
//  take starts, when it may start again, what may be committed and when, and
//  how attempts are counted.
//
//  Every test drives a real `RecorderViewModel` through the mock controller,
//  so the pause is triggered by the same `allowsProcessTerminationPublisher`
//  quit and Sparkle read. Time is the rig's manual clock; nothing sleeps.
//

import Testing
import Foundation
@testable import HomeRec

@MainActor
struct StemRunnerTests {

    // MARK: - The take always wins

    @Test("A take starting mid-attempt cancels it inside the transition, and an uninterruptible unit never delays the take")
    func takeStartCancelsAttemptWithinTheTransition() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        // Unit 3 (index 2) is a prediction that can't be interrupted.
        rig.engine.park(beforeBlock: 2, ignoresCancellation: true)
        await rig.passResumeDelay()
        await waitUntil("unit 3 to be in flight") { rig.engine.isParked }
        #expect(rig.engine.unitsStarted == 3)

        final class Seen {
            var cancelledInsideStart: Bool?
            var pausedInsideStart: StemJobStatus?
            var unitStillInFlightInsideStart: Bool?
            var cancelTime: TimeInterval?
        }
        let seen = Seen()
        rig.controller.onStart = { [rig] in
            // Runs after `.starting` was applied, before the file exists.
            seen.cancelledInsideStart = rig.runner.isCurrentAttemptCancelled
            seen.pausedInsideStart = rig.queue.status(for: take)
            seen.unitStillInFlightInsideStart = rig.engine.isParked
            seen.cancelTime = rig.clock.now
        }
        try await rig.startTake()

        #expect(seen.cancelledInsideStart == true, "the cancel must land inside the transition, before the controller is asked to start")
        #expect(seen.pausedInsideStart == .paused(.recording))
        #expect(seen.unitStillInFlightInsideStart == true)
        // The take is recording while the uninterruptible unit is still running.
        #expect(rig.viewModel.state == .recording)
        #expect(rig.engine.isParked)

        rig.clock.advance(by: 0.4)
        rig.engine.release()
        await rig.waitForRunnerIdle()

        #expect(rig.engine.unitsStarted == 3, "no unit may start after the gate closed")
        #expect(rig.engine.ended == [.cancelled])
        #expect(rig.engine.activeRuns == 0)
        // The resume delay put the clock at 5 s when the take started.
        #expect(seen.cancelTime == 5)
        #expect(abs((rig.runner.lastPauseLatency ?? -1) - 0.4) < 1e-9, "StemsPause measures from the gate closing to the attempt's return")
        // The interrupted attempt is given back and its output discarded.
        #expect(rig.queue.jobs.first?.attempts == 0)
        #expect(rig.queue.status(for: take) == .paused(.recording))
        #expect(rig.stemsFolders().isEmpty)
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.activityBegins == 1 && rig.activityEnds == 1)
    }

    @Test("The engine is free before the take's start completes, with no help from the recording path")
    func engineIsFreeBeforeTheStartCompletes() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        try await rig.recordTake()
        rig.engine.park(beforeBlock: 2)
        await rig.passResumeDelay()
        await waitUntil("the attempt to reach unit 3") { rig.engine.isParked }

        final class Seen { var freeDuringStart = false }
        let seen = Seen()
        rig.controller.onStart = { [rig] in
            // Stands in for capture setup, the time a real start takes.
            await waitUntil("the engine to be free while the take starts") {
                rig.engine.activeRuns == 0 && rig.runner.currentAttempt == nil
            }
            seen.freeDuringStart = rig.engine.activeRuns == 0
        }
        try await rig.startTake()

        #expect(seen.freeDuringStart)
        #expect(rig.engine.unitsStarted == 2)
        #expect(rig.engine.ended == [.cancelled])
        #expect(rig.runner.maxConcurrentAttempts == 1)
    }

    // MARK: - Resume

    @Test("After the take, a new attempt waits for the resume delay and for the old attempt to return, and restarts from zero")
    func resumeWaitsForDelayAndForOldAttempt() async throws {
        let performer = FakeStemAttemptPerformer(script: .init(gainBeforeRun: 0.5))
        let rig = try await StemRunnerRig(performer: performer)
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        rig.engine.park(beforeBlock: 2)
        await rig.passResumeDelay()
        await waitUntil("attempt 1 to reach unit 3") { rig.engine.isParked }
        await waitUntil("attempt 1's gain to be stored") { rig.queue.jobs.first?.gain != nil }

        // Attempt 1 can't finish its cleanup yet.
        rig.engine.holdCleanup()
        try await rig.startTake()
        await waitUntil("attempt 1's cleanup to be held") { rig.engine.cleanupsHeld == 1 }
        await rig.stopTake()
        await rig.queue.waitUntilSettled()

        // The take is over, but attempt 1 hasn't returned: no attempt.
        rig.clock.advance(by: 2)
        await settle()
        #expect(rig.runner.attemptsStarted == 1)
        #expect(rig.clock.sleeperCount == 0)

        rig.engine.releaseCleanup()
        await waitUntil("the rest of the resume delay to start after attempt 1 returned") { rig.clock.sleeperCount == 1 }
        #expect(rig.runner.currentAttempt == nil)
        rig.clock.advance(by: 2.9)
        await settle()
        #expect(rig.runner.attemptsStarted == 1, "4.9 s after the take is inside the delay")

        rig.clock.advance(by: 0.1)
        let stems = take.deletingPathExtension().lastPathComponent + " stems"
        await waitUntil("attempt 2 to commit the first take's stems") {
            rig.stemsFolders().contains { $0.lastPathComponent == stems }
        }

        #expect(rig.runner.maxConcurrentAttempts == 1)
        #expect(rig.engine.maxConcurrentActiveRuns == 1)
        #expect(rig.performer.firstBlockStarts.prefix(2) == [0, 0], "attempt 2 restarts from the first frame")
        let second = rig.performer.works.dropFirst().first
        #expect(second?.request.mixURL == take)
        #expect(second?.knownGain == 0.5, "the gain chosen before the pause is reused")
        #expect(second?.request.outputGain == 0.5)
    }

    @Test("A resume delay that ran out while the old attempt wound down is not served again, and the two attempts never overlap")
    func delaySpentDuringWindDownIsNotServedAgain() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        try await rig.recordTake()
        rig.engine.park(beforeBlock: 2)
        await rig.passResumeDelay()
        await waitUntil("attempt 1 to reach unit 3") { rig.engine.isParked }
        rig.engine.holdCleanup()
        try await rig.startTake()
        await waitUntil("attempt 1's cleanup to be held") { rig.engine.cleanupsHeld == 1 }
        await rig.stopTake()
        await rig.queue.waitUntilSettled()

        rig.clock.advance(by: 10)
        await settle()
        #expect(rig.runner.attemptsStarted == 1, "never before attempt 1 has returned")

        rig.engine.releaseCleanup()
        await waitUntil("attempt 2 to start") { rig.runner.attemptsStarted == 2 }
        #expect(rig.clock.now == 15, "with no further wait")
        #expect(rig.runner.maxConcurrentAttempts == 1)
    }

    @Test("A retake during the resume delay restarts the delay and starts nothing")
    func retakeDuringResumeDelayStartsNothing() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        try await rig.recordTake()
        await waitUntil("the resume delay to start") { rig.clock.sleeperCount == 1 }

        rig.clock.advance(by: 2)                // t = 2
        try await rig.startTake()
        await rig.stopTake()                    // a fresh 5 s delay, due at t = 7
        await rig.queue.waitUntilSettled()
        await waitUntil("the fresh delay to start") { rig.clock.sleeperCount == 1 }

        rig.clock.advance(by: 3.5)              // t = 5.5: past the first delay
        await settle()
        #expect(rig.runner.attemptsStarted == 0)

        rig.clock.advance(by: 1.5)              // t = 7
        await waitUntil("an attempt to start once the fresh delay has passed") { rig.runner.attemptsStarted == 1 }
    }

    // MARK: - Late reports

    @Test("Progress and gain from an attempt that was stopped never reach the queue")
    func lateReportsFromACancelledAttemptAreDropped() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        rig.engine.park(beforeBlock: 2, ignoresCancellation: true)
        await rig.passResumeDelay()
        await waitUntil("attempt 1's unit 3 to be in flight") { rig.engine.isParked }
        let fractionBefore = rig.queue.currentFraction

        // Stopped, but not returned yet: still the runner's attempt.
        try await rig.startTake()
        rig.performer.sendLate(.progress(0.9), fromAttempt: 0)
        await settle()
        #expect(rig.queue.currentFraction == fractionBefore)

        rig.engine.release()
        await rig.waitForRunnerIdle()
        await rig.stopTake()
        await rig.queue.waitUntilSettled()
        rig.engine.park(beforeBlock: 1)
        await rig.passResumeDelay()
        await waitUntil("attempt 2 to be parked") { rig.engine.isParked && rig.runner.currentAttempt != nil }

        rig.performer.sendLate(.progress(0.9), fromAttempt: 0)
        rig.performer.sendLate(.gainChosen(0.25), fromAttempt: 0)
        await settle()
        guard case .running(let fraction) = rig.queue.status(for: take) else {
            Issue.record("expected attempt 2 to be running, got \(rig.queue.status(for: take))")
            return
        }
        #expect(fraction < 0.9)
        #expect(rig.queue.jobs.first(where: { $0.takePath == take.path })?.gain == nil)
    }

    // MARK: - Commit

    @Test("With the gate open, finished stems are committed beside the take")
    func commitsWhenTheGateIsOpen() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)

        await waitUntil("the job to be done") {
            if case .done = rig.queue.status(for: take) { return true }
            return false
        }
        await rig.waitForRunnerIdle()

        let folder = take.deletingPathExtension().path + " stems"
        guard case .done(let committed) = rig.queue.status(for: take) else { return }
        #expect(committed.standardizedFileURL.path == folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        #expect(names.count == 4)
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.pendingCleanup.isEmpty)
        #expect(rig.queue.temporaryDirectoriesInUse.isEmpty)
        await rig.queue.waitUntilSettled()
        #expect(try rig.files.readQueueFile().jobs.first?.phase == .done(folderPath: folder))
        #expect(rig.activityBegins == 1 && rig.activityEnds == 1)
        #expect(rig.engine.maxConcurrentActiveRuns == 1)
    }

    @Test("Stems finished after a take started are kept, and committed as soon as the take ends")
    func gateClosedAtCommitHoldsThenCommits() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        rig.performer.holdNextBeforeReturning()
        await rig.passResumeDelay()
        await waitUntil("the performer to finish its run and hold") { rig.performer.isHolding }
        #expect(rig.engine.activeRuns == 0)

        try await rig.startTake()
        rig.performer.releaseHold()
        await waitUntil("the finished stems to be held") { rig.runner.isHoldingFinishedStems }

        #expect(rig.stemsFolders().isEmpty)
        #expect(rig.temporaryFolders().count == 1, "the finished folder is kept while the take records")
        #expect(rig.queue.status(for: take) == .paused(.recording))

        // No resume delay for a rename: it lands as the take ends. (The new
        // take supersedes the finished row, so look at the disk.)
        await rig.stopTake()
        await waitUntil("the held stems to be committed") { rig.stemsFolders().count == 1 }
        await rig.waitForRunnerIdle()
        #expect(rig.queue.lastOutcome?.outcome == .done)
        #expect(rig.stemsFolders().first?.lastPathComponent == take.deletingPathExtension().lastPathComponent + " stems")
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.clock.now == 5, "only the first attempt's delay ever passed")
    }

    enum FailedRecheck: String, CaseIterable, Sendable {
        case takeReplaced, stemsOff, userCancelled
    }

    @Test("Any failed re-check other than the gate discards the finished stems", arguments: FailedRecheck.allCases)
    func failedRecheckDiscards(_ check: FailedRecheck) async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        rig.performer.holdNextBeforeReturning()
        await rig.passResumeDelay()
        await waitUntil("the performer to hold") { rig.performer.isHolding }
        try await rig.startTake()
        rig.performer.releaseHold()
        await waitUntil("the finished stems to be held") { rig.runner.isHoldingFinishedStems }

        switch check {
        case .takeReplaced:
            try FileManager.default.removeItem(at: take)
            try Data("another take".utf8).write(to: take)
        case .stemsOff:
            rig.queue.setEnabled(false)
        case .userCancelled:
            rig.queue.cancel(mix: take)
        }
        await rig.stopTake()
        await rig.queue.waitUntilSettled()
        await waitUntil("the held stems to be dropped") { !rig.runner.isHoldingFinishedStems }
        await rig.waitForRunnerIdle()

        #expect(rig.stemsFolders().isEmpty)
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.pendingCleanup.isEmpty)
        if case .done = rig.queue.status(for: take) { Issue.record("a failed re-check must never commit") }
    }

    @Test("An attempt whose job was cancelled while it finished never commits")
    func cancelledAttemptNeverCommits() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        rig.performer.holdNextBeforeReturning()
        await waitUntil("the performer to hold") { rig.performer.isHolding }

        rig.queue.cancel(mix: take)
        rig.performer.releaseHold()
        await rig.waitForRunnerIdle()

        #expect(rig.stemsFolders().isEmpty)
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.status(for: take) == .none)
    }

    // MARK: - Outcomes

    @Test("A retryable failure is retried after a backoff, through finishAttempt, until the job runs out of attempts")
    func retriesAreCountedThroughFinishAttempt() async throws {
        let performer = FakeStemAttemptPerformer(script: .init(errorAfterRun: SeparationError.inferenceFailed(segment: 0)))
        let rig = try await StemRunnerRig(performer: performer)
        defer { Task { await rig.tearDown() } }
        let backoff = StemJobRunner.Policy().retryBackoff
        let take = try await rig.files.finalizeNewTake(into: rig.queue)

        for performed in 1..<StemsPolicy.maximumAttempts {
            await waitUntil("attempt \(performed) to fail and the retry to wait") {
                rig.performer.performs == performed && rig.runner.currentAttempt == nil && rig.clock.sleeperCount == 1
            }
            rig.clock.advance(by: backoff - 0.1)
            await settle()
            #expect(rig.performer.performs == performed, "a retry waits out the whole backoff")
            rig.clock.advance(by: 0.1)
        }
        await waitUntil("the job to fail") { rig.queue.status(for: take) == .failed(.engine) }
        await rig.waitForRunnerIdle()
        #expect(rig.performer.performs == StemsPolicy.maximumAttempts)
        #expect(rig.queue.jobs.first?.attempts == StemsPolicy.maximumAttempts)
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.clock.sleeperCount == 0, "a job out of attempts holds up nothing behind it")
    }

    @Test("A retry's backoff is never shorter than the resume delay after a take")
    func retryBackoffIsAtLeastTheResumeDelay() async throws {
        let performer = FakeStemAttemptPerformer(script: .init(errorAfterRun: SeparationError.nonFiniteOutput(segment: 0)))
        let rig = try await StemRunnerRig(
            performer: performer,
            policy: StemJobRunner.Policy(resumeDelayAfterTake: 5, resumeDelayAtLaunch: 0, retryBackoff: 1)
        )
        defer { Task { await rig.tearDown() } }
        try await rig.files.finalizeNewTake(into: rig.queue)

        await waitUntil("attempt 1 to fail and the retry to wait") {
            rig.performer.performs == 1 && rig.runner.currentAttempt == nil && rig.clock.sleeperCount == 1
        }
        rig.clock.advance(by: 4.9)
        await settle()
        #expect(rig.performer.performs == 1)
        rig.clock.advance(by: 0.1)
        await waitUntil("the retry once the resume delay has passed") { rig.performer.performs == 2 }
    }

    @Test("A take during a retry's backoff neither shortens it nor starts it again")
    func takeDuringBackoffKeepsItsEnd() async throws {
        let performer = FakeStemAttemptPerformer(script: .init(errorAfterRun: SeparationError.inferenceFailed(segment: 0)))
        let rig = try await StemRunnerRig(performer: performer)
        defer { Task { await rig.tearDown() } }
        try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("attempt 1 to fail and the retry to wait") {
            rig.performer.performs == 1 && rig.runner.currentAttempt == nil && rig.clock.sleeperCount == 1
        }

        rig.clock.advance(by: 10)
        try await rig.recordTake()              // its own delay would end at t = 15
        await waitUntil("the wait to go on after the take") { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 19.9)             // t = 29.9
        await settle()
        #expect(rig.performer.performs == 1)
        rig.clock.advance(by: 0.1)              // t = 30, the backoff's end
        await waitUntil("the retry") { rig.performer.performs == 2 }
    }

    @Test("An engine that reports busy fails the job at once, with no retry")
    func engineBusyIsFatal() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        // Another run holds the engine, as only an orchestration bug could.
        rig.engine.park(beforeBlock: 0)
        let blocker = rig.engine.separate(SeparationRequest(mixURL: URL(fileURLWithPath: "/dev/null"), frameCount: 48_000, sampleRate: 48_000, channelCount: 2))
        let pull = Task { for try await _ in blocker {} }
        await waitUntil("the blocking run to hold the engine") { rig.engine.isParked }

        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("the job to fail") { rig.queue.status(for: take) == .failed(.engine) }
        await rig.waitForRunnerIdle()
        #expect(rig.performer.performs == 1)
        #expect(rig.queue.lastOutcome?.outcome == .failed)

        pull.cancel()
        await blocker.cancel()
    }

    @Test("A silent take is skipped and leaves nothing behind")
    func silentInputIsSkipped() async throws {
        var script = FakeSeparationEngine.Script()
        script.blockFrames = StemRunnerRig.blockFrames
        script.silentInput = true
        let rig = try await StemRunnerRig(engineScript: script)
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)

        await waitUntil("the job to be skipped") { rig.queue.lastOutcome?.outcome == .skipped }
        await rig.waitForRunnerIdle()
        #expect(rig.queue.status(for: take) == .none)
        #expect(rig.queue.lastOutcome?.reason == "silent")
        #expect(rig.temporaryFolders().isEmpty)
    }

    @Test("A take shorter than the minimum, measured from the file, is skipped before any folder is made")
    func shortMixIsSkipped() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.setMix(StemMixInfo(frameCount: 48_000 * 9, sampleRate: 48_000, channelCount: 2))
        try await rig.files.finalizeNewTake(into: rig.queue)

        await waitUntil("the job to be skipped") { rig.queue.lastOutcome?.reason == "short" }
        await rig.waitForRunnerIdle()
        #expect(rig.performer.performs == 0)
        #expect(rig.queue.pendingCleanup.isEmpty)
    }

    // MARK: - Machine pauses (the seam for the time policy)

    @Test("A machine pause reason cancels like a take, and clearing it resumes with no delay of the runner's own")
    func machinePauseReasonCancelsAndResumes() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        rig.engine.park(beforeBlock: 2)
        await waitUntil("unit 3 to be reached") { rig.engine.isParked }

        rig.runner.setMachinePauseReasons([.thermal, .recording])
        #expect(rig.runner.isCurrentAttemptCancelled == true)
        #expect(rig.runner.machinePauseReasons == [.thermal])
        await rig.waitForRunnerIdle()
        #expect(rig.queue.status(for: take) == .paused(.thermal))
        #expect(rig.engine.unitsStarted == 2)

        rig.runner.setMachinePauseReasons([])
        await waitUntil("the job to finish after the reason cleared") {
            if case .done = rig.queue.status(for: take) { return true }
            return false
        }
        #expect(rig.clock.now == 0)
    }

    // MARK: - A slow volume at commit

    @Test("A volume that doesn't answer at commit holds the finished stems and commits them later, never separating again")
    func unansweredCommitReadHoldsTheStems() async throws {
        let slow = FileSystemProbe(identityTimeout: 0.2)
        let rig = try await StemRunnerRig(runnerProbe: slow)
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        rig.performer.holdNextBeforeReturning()
        await rig.passResumeDelay()
        await waitUntil("the performer to finish its run and hold") { rig.performer.isHolding }

        slow.hold()
        rig.performer.releaseHold()
        await waitUntil("the read to time out and the stems to wait for a later look") {
            slow.identityReadCount == 1 && rig.clock.sleeperCount == 1
        }
        #expect(rig.runner.isHoldingFinishedStems)
        #expect(rig.temporaryFolders().count == 1, "the finished folder is kept")
        #expect(rig.stemsFolders().isEmpty)
        #expect(rig.queue.jobs.first?.attempts == 1, "the attempt is neither given back nor ended")
        #expect(rig.runner.attemptsStarted == 1)

        slow.release()
        rig.clock.advance(by: StemJobRunner.Policy().slowCommitRetryDelay)
        await waitUntil("the held stems to be committed") { rig.stemsFolders().count == 1 }
        await rig.waitForRunnerIdle()
        #expect(rig.performer.performs == 1, "the stems were separated once")
        guard case .done = rig.queue.status(for: take) else {
            Issue.record("expected the job to be done, got \(rig.queue.status(for: take))")
            return
        }
        #expect(rig.temporaryFolders().isEmpty)
    }

    @Test("Stems held for a volume that never answers are given up as a counted write failure after a bounded number of reads")
    func heldStemsAreGivenUpAfterBoundedReads() async throws {
        let slow = FileSystemProbe(identityTimeout: 0.2)
        let rig = try await StemRunnerRig(runnerProbe: slow)
        defer { Task { await rig.tearDown() } }
        let policy = StemJobRunner.Policy()
        rig.performer.holdNextBeforeReturning()
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("the performer to hold") { rig.performer.isHolding }

        slow.hold()
        rig.performer.releaseHold()
        for read in 1..<policy.maximumSlowCommitReads {
            await waitUntil("slow read \(read) to time out and the stems to be held") {
                slow.identityReadCount == read && rig.clock.sleeperCount == 1
            }
            #expect(rig.runner.isHoldingFinishedStems)
            rig.clock.advance(by: policy.slowCommitRetryDelay)
        }
        await waitUntil("the job to fail") { rig.queue.status(for: take) == .failed(.writeFailed) }
        await rig.waitForRunnerIdle()

        #expect(slow.identityReadCount == policy.maximumSlowCommitReads)
        #expect(rig.performer.performs == 1, "the stems were never separated again")
        #expect(rig.queue.jobs.first?.attempts == 1, "the failure counts")
        #expect(rig.queue.lastOutcome?.reason == "write")
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.pendingCleanup.isEmpty)
        #expect(rig.stemsFolders().isEmpty)
    }

    @Test("A commit read that answers, but slower than the limit, holds the stems rather than renaming on the main actor")
    func slowCommitReadHoldsRatherThanRenaming() async throws {
        let rig = try await StemRunnerRig(runnerProbe: FileSystemProbe())
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        rig.performer.holdNextBeforeReturning()
        await rig.passResumeDelay()
        await waitUntil("the performer to hold") { rig.performer.isHolding }

        let probe = rig.runnerProbe
        probe.hold()
        rig.performer.releaseHold()
        await waitUntil("the commit's identity read to be in flight") { probe.identityReadCount == 1 }
        // The volume takes longer than the limit to answer the stat.
        probe.advance(by: StemJobRunner.Policy().commitReadLimit + 0.05)
        probe.release()
        await waitUntil("the stems to be held for a later look") { rig.clock.sleeperCount == 1 }
        #expect(rig.stemsFolders().isEmpty, "no rename on the main actor after a slow answer")
        #expect(rig.runner.isHoldingFinishedStems)

        rig.clock.advance(by: StemJobRunner.Policy().slowCommitRetryDelay)
        await waitUntil("the stems to be committed once the volume answers quickly") { rig.stemsFolders().count == 1 }
        await rig.waitForRunnerIdle()
        #expect(probe.identityReadCount == 2)
        #expect(rig.performer.performs == 1)
        #expect(rig.stemsFolders().first?.lastPathComponent == take.deletingPathExtension().lastPathComponent + " stems")
    }

    /// The way back to the main actor takes its time on a busy Mac. Counted as
    /// the volume's, a few of those would throw finished stems away.
    @Test("A commit read that answered quickly commits, however long its answer took to be heard")
    func aBusyMacDoesNotMakeTheVolumeSlow() async throws {
        let rig = try await StemRunnerRig(runnerProbe: FileSystemProbe())
        defer { Task { await rig.tearDown() } }
        _ = try await rig.recordTake()
        rig.performer.holdNextBeforeReturning()
        await rig.passResumeDelay()
        await waitUntil("the performer to hold") { rig.performer.isHolding }

        let probe = rig.runnerProbe
        probe.hold()
        rig.performer.releaseHold()
        await waitUntil("the commit's identity read to be in flight") { probe.identityReadCount == 1 }
        rig.clock.advance(by: StemJobRunner.Policy().commitReadLimit * 20)
        probe.release()

        await rig.waitForRunnerIdle("the commit, or the stems to be held")
        #expect(rig.stemsFolders().count == 1)
        #expect(probe.identityReadCount == 1)
    }

    @Test("A job that waits for the model to be ready starts when told, and looks at nothing until then")
    func aJobWaitsForReadinessWithoutSpinning() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.files.modelReady = false
        let take = try await rig.recordTake()
        await rig.passResumeDelay()
        await waitUntil("the driver to wait for a wake") { rig.runner.wakeWaiterCount == 1 }
        let reads = rig.files.probe.identityReadCount

        rig.clock.advance(by: 3600)
        await settle()
        #expect(rig.runner.wakeWaiterCount == 1 && rig.clock.sleeperCount == 0, "it waits for a wake, not for a time")
        #expect(rig.files.probe.identityReadCount == reads, "it kept asking about the take")
        #expect(rig.runner.attemptsStarted == 0)
        #expect(rig.queue.status(for: take) == .queued)

        rig.files.modelReady = true
        rig.runner.jobsDidBecomeRunnable()
        await waitUntil("the job to be done") {
            if case .done = rig.queue.status(for: take) { return true }
            return false
        }
    }

    @Test("A mix read the volume doesn't answer in time gives the attempt back and waits for a wake; the job is never skipped")
    func mixReadTimeoutWaitsForAWake() async throws {
        let mixReads = MixReadGate()
        let rig = try await StemRunnerRig(
            runnerProbe: FileSystemProbe(identityTimeout: 0.2, isHeldElsewhere: { mixReads.isHeld }), mixReads: mixReads
        )
        defer { Task { await rig.tearDown() } }
        rig.mixReads.hold()
        let take = try await rig.files.finalizeNewTake(into: rig.queue)

        await waitUntil("the read to time out and the attempt to be given back") {
            rig.mixReads.readCount == 1 && rig.runner.attemptsStarted == 1
                && rig.runner.currentAttempt == nil && rig.runner.wakeWaiterCount == 1
        }
        await settle()
        #expect(rig.mixReads.readCount == 1, "no read again until something changes")
        #expect(rig.queue.status(for: take) == .queued)
        #expect(rig.queue.jobs.first?.attempts == 0, "the attempt is given back")
        #expect(rig.queue.lastOutcome == nil, "a slow volume is never a skip")
        #expect(rig.performer.performs == 0)
        #expect(rig.queue.pendingCleanup.isEmpty)

        rig.mixReads.release()
        rig.runner.jobsDidBecomeRunnable()
        await waitUntil("the job to be done once the volume answers") {
            if case .done = rig.queue.status(for: take) { return true }
            return false
        }
        #expect(rig.mixReads.readCount == 2)
    }

    // MARK: - Priority

    @Test("The driver and every attempt run at utility, even when started from a higher priority, and nothing escalates them")
    func attemptsRunAtUtilityPriority() async throws {
        final class Seen { var commitPriority: TaskPriority? }
        let seen = Seen()
        // As the app will: started from main-thread work at user-initiated.
        let rig = try await Task(priority: .userInitiated) { @MainActor in
            try await StemRunnerRig(commit: { prepared in
                seen.commitPriority = Task.currentPriority
                return try StemLayout.commit(prepared)
            })
        }.value
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("the job to be done") {
            if case .done = rig.queue.status(for: take) { return true }
            return false
        }
        await rig.waitForRunnerIdle()

        #expect(rig.performer.priorities.count == 2)
        #expect(rig.performer.priorities.allSatisfy { $0 <= .utility }, "the attempt ran at \(rig.performer.priorities)")
        #expect(seen.commitPriority.map { $0 <= .utility } == true, "the driver ran at \(String(describing: seen.commitPriority))")
    }

    // MARK: - Resume delays supplied by the machine-state policy

    @Test("The runner has no resume delays of its own")
    func theRunnersOwnResumeDelaysAreZero() {
        let policy = StemJobRunner.Policy()
        #expect(policy.resumeDelayAfterTake == 0)
        #expect(policy.resumeDelayAtLaunch == 0)
    }

    @Test("Resume delays come from the supplied policy when one is given")
    func suppliedResumeDelaysAreUsed() async throws {
        let rig = try await StemRunnerRig(resumeDelay: { $0 == .launch ? 3 : 7 })
        defer { Task { await rig.tearDown() } }
        await waitUntil("the supplied launch delay to start") { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 3)
        try await rig.recordTake()
        await waitUntil("the supplied delay after the take to start") { rig.clock.sleeperCount == 1 }

        rig.clock.advance(by: 5)
        await settle()
        #expect(rig.runner.attemptsStarted == 0, "the rig's 5 s is not used")
        rig.clock.advance(by: 2)
        await waitUntil("an attempt once the supplied 7 s have passed") { rig.runner.attemptsStarted == 1 }
    }

    // MARK: - Wakes and late gains

    @Test("A second waiter for a wake never replaces the first: every waiter is woken")
    func everyWakeWaiterIsWoken() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        await waitUntil("the driver to wait for work") { rig.runner.wakeWaiterCount == 1 }

        final class Woken { var count = 0 }
        let woken = Woken()
        let first = Task { await rig.runner.waitForWake(); woken.count += 1 }
        let second = Task { await rig.runner.waitForWake(); woken.count += 1 }
        await waitUntil("both to wait beside the driver") { rig.runner.wakeWaiterCount == 3 }

        rig.runner.jobsDidBecomeRunnable()
        await waitUntil("both waiters to be woken") { woken.count == 2 }
        await waitUntil("the driver, finding no work, to wait again") { rig.runner.wakeWaiterCount == 1 }
        _ = (first, second)
    }

    @Test("A gain whose hop lands after its paused attempt returned is still kept for the restart")
    func lateGainFromTheLastAttemptIsKept() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        rig.engine.park(beforeBlock: 2)
        await rig.passResumeDelay()
        await waitUntil("attempt 1 to reach unit 3") { rig.engine.isParked }
        try await rig.startTake()
        await rig.waitForRunnerIdle("attempt 1 to return")
        #expect(rig.queue.jobs.first?.gain == nil)

        // The gain attempt 1 chose, its hop landing only now.
        rig.performer.sendLate(.gainChosen(0.5), fromAttempt: 0)
        await waitUntil("the late gain to be stored") {
            rig.queue.jobs.first(where: { $0.takePath == take.path })?.gain != nil
        }
        await rig.stopTake()
        await rig.queue.waitUntilSettled()
        await rig.passResumeDelay()
        await waitUntil("attempt 2 to start") { rig.performer.works.count == 2 }
        #expect(rig.performer.works[1].request.mixURL == take)
        #expect(rig.performer.works[1].knownGain == 0.5, "the restart skips its measuring pass")
    }

    // MARK: - Pure pieces

    @Test("Errors map to queue results and log tokens in one place; busy is fatal and named")
    func classification() {
        func check(_ error: any Error, _ result: StemAttemptResult, _ reason: String, sourceLocation: SourceLocation = #_sourceLocation) {
            let ending = StemAttemptEnding.classify(error)
            #expect(ending.result == result, sourceLocation: sourceLocation)
            #expect(ending.reason == reason, sourceLocation: sourceLocation)
            if !reason.isEmpty { #expect(StemsLogEvent.isValidValue(reason), sourceLocation: sourceLocation) }
        }
        check(CancellationError(), .interrupted, "")
        check(SeparationError.busy, .failed(.engine), "busy")
        check(SeparationError.modelUnavailable, .failed(.engine), "engine")
        check(SeparationError.inferenceFailed(segment: 3), .retryableFailure, "retry")
        check(SeparationError.silentInput, .skipped(.silent), "silent")
        check(SeparationError.inputUnreadable, .skipped(.ineligible), "ineligible")
        check(StemAttemptError.writeFailed, .failed(.writeFailed), "write")
        check(StemAttemptError.insufficientSpace(requiredBytes: 42), .failed(.insufficientSpace(requiredBytes: 42)), "space")
        check(CocoaError(.fileWriteUnknown), .failed(.writeFailed), "write")
    }

    @Test("The line about finished stems says how often the engine ran, with and without clamped samples", arguments: [(0, 1), (0, 2), (7, 2)])
    func doneLineHasTheRuns(clamped: Int, runs: Int) async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.performer.update {
            $0.clampedSamples = clamped
            $0.engineRuns = runs
        }
        try await rig.files.finalizeNewTake(into: rig.queue)
        let job = try #require(rig.queue.jobs.first?.id)
        await waitUntil("the stems") { rig.queue.lastOutcome?.outcome == .done }
        let line = try #require(try rig.files.logLines(about: job).first { $0.hasPrefix("stems.done ") })
        let fields = line.split(separator: " ").map(String.init)
        #expect(fields.contains("runs=\(runs)"), "\(line)")
        #expect(fields.contains("clamped=\(clamped)") == (clamped > 0), "\(line)")
    }

    @Test("Progress is published at most four times a second, for changes of at least 1 %, and always at completion")
    func progressThrottle() {
        var throttle = StemProgressThrottle()
        let steps: [(fraction: Double, time: TimeInterval, published: Bool, why: String)] = [
            (0.005, 0, false, "under 1 %"),
            (0.02, 0, true, "the first change of 1 % or more"),
            (0.5, 0.2, false, "inside 250 ms"),
            (0.5, 0.25, true, "250 ms later"),
            (0.505, 1, false, "under 1 % since the last publication"),
            (0.4, 2, false, "never backwards"),
            (1, 2.01, true, "completion always passes"),
            (.nan, 3, false, "not a number"),
        ]
        for step in steps {
            let published = throttle.admit(step.fraction, at: step.time)
            #expect(published == step.published, "\(step.why)")
        }
    }
}

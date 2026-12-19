//
//  StemsDiskPreflightTests.swift
//  HomeRecTests
//
//  The free-space check before every attempt: where the line is, what the job
//  becomes when it doesn't fit, that it never retries by itself, and what a
//  volume that doesn't answer means. Free space is a number the test sets.
//

import Testing
import Foundation
@testable import HomeRec

/// Free space as the test says, and a volume that can stop answering.
private nonisolated final class FreeSpace: @unchecked Sendable {
    private let condition = NSCondition()
    private var bytes: Int64?
    private var held = false
    private var reads = 0
    private var mainThreadReads = 0

    init(_ bytes: Int64?) { self.bytes = bytes }

    func set(_ bytes: Int64?) { condition.withLock { self.bytes = bytes } }
    func hold() { condition.withLock { held = true } }
    var isHeld: Bool { condition.withLock { held } }
    func release() {
        condition.withLock {
            held = false
            condition.broadcast()
        }
    }

    var readCount: Int { condition.withLock { reads } }
    var mainThreadReadCount: Int { condition.withLock { mainThreadReads } }

    var read: @Sendable (URL) -> Int64? {
        { [self] _ in
            condition.withLock {
                reads += 1
                // Never waits on the main thread: counted instead, so a
                // misplaced read fails a test rather than hanging the host.
                if Thread.isMainThread { mainThreadReads += 1 } else { while held { condition.wait() } }
                return bytes
            }
        }
    }
}

@MainActor
struct StemsDiskPreflightTests {

    /// What the rig's 12 s WAV take needs, by the one estimator.
    private nonisolated static let required = StemLayout.estimatedBytes(
        frames: 48_000 * 12, mixFormat: .wav, stemCount: 4, channelCount: 2
    )!
    private nonisolated static let justEnough = DiskSpace.stemsReserveBytes + required

    private func isDone(_ rig: StemRunnerRig, _ take: URL) -> Bool {
        if case .done = rig.queue.status(for: take) { return true }
        return false
    }

    // MARK: The line

    @Test("The stems fit only if the whole reserve is left afterwards; an unknown free space does not fit")
    func verdict() {
        func verdict(_ required: Int64, _ available: Int64?) -> StemsDiskPreflight.Verdict {
            StemsDiskPreflight.verdict(requiredBytes: required, availableBytes: available)
        }
        let reserve: Int64 = 1_178_599_424
        #expect(verdict(1000, reserve + 999) == .insufficientSpace)
        #expect(verdict(1000, reserve + 1000) == .fits)
        #expect(verdict(1000, reserve + 1001) == .fits)
        #expect(verdict(1000, nil) == .insufficientSpace)
        #expect(verdict(.max, .max) == .insufficientSpace, "a saturated estimate never fits")
        #expect(verdict(0, 0) == .insufficientSpace)
    }

    @Test("One byte short, or unknown, the job fails before the model, the folder or a cleanup entry; at the line it runs",
          arguments: [(Int64?.some(justEnough - 1), false), (justEnough, true), (nil, false)])
    func boundary(_ available: Int64?, runs: Bool) async throws {
        let space = FreeSpace(available)
        let rig = try await StemRunnerRig(availableBytes: space.read)
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)

        if runs {
            await waitUntil("the job to be done") { isDone(rig, take) }
            return
        }
        let failure = StemsFailure.insufficientSpace(requiredBytes: Self.required)
        await waitUntil("the job to fail") { rig.queue.status(for: take) == .failed(failure) }
        #expect(rig.performer.performs == 0)
        #expect(rig.engine.runsStarted == 0)
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.pendingCleanup.isEmpty)
        #expect(rig.queue.lastOutcome?.reason == "space")
        #expect(space.mainThreadReadCount == 0)
        #expect(rig.files.exists(take))
        await rig.queue.waitUntilSettled()
        #expect(try rig.files.readQueueFile().jobs.first?.phase == .failed(failure), "a relaunch does not retry it either")
    }

    @Test("What is needed follows the stems' own format, from the mix's length", arguments: [AudioFormat.m4a, .flac])
    func requiredFollowsTheFormat(_ format: AudioFormat) async throws {
        let rig = try await StemRunnerRig(availableBytes: { _ in 0 })
        defer { Task { await rig.tearDown() } }
        let take = try rig.files.makeTakeFile("recording_x.\(format.fileExtension)")
        rig.queue.takeDidFinalize(rig.files.take(at: take, format: format))
        let required = try #require(StemLayout.estimatedBytes(
            frames: StemRunnerRig.mixFrames, mixFormat: format, stemCount: 4, channelCount: 2
        ))
        await waitUntil("the job to fail with its own estimate") {
            rig.queue.status(for: take) == .failed(.insufficientSpace(requiredBytes: required))
        }
    }

    // MARK: No loop

    @Test("A job without room is asked about once, whatever happens next; Try again asks once more and runs if there is room")
    func neverRetriesByItself() async throws {
        let space = FreeSpace(0)
        let rig = try await StemRunnerRig(availableBytes: space.read)
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        let failed = StemJobStatus.failed(.insufficientSpace(requiredBytes: Self.required))
        await waitUntil("the job to fail") { rig.queue.status(for: take) == failed }

        // Space is back, and everything that wakes the runner happens.
        space.set(.max)
        for _ in 0..<5 {
            rig.runner.jobsDidBecomeRunnable()
            rig.runner.setMachinePauseReasons([.battery])
            rig.runner.setMachinePauseReasons([])
            rig.clock.advance(by: 3600)
            await settle()
        }
        #expect(space.readCount == 1)
        #expect(rig.runner.attemptsStarted == 1)
        #expect(rig.queue.status(for: take) == failed)

        // Still no room: one more question, one more refusal.
        space.set(0)
        rig.queue.retry(mix: take)
        await waitUntil("the second refusal") { space.readCount == 2 && rig.queue.status(for: take) == failed }
        await settle()
        #expect(space.readCount == 2)

        space.set(.max)
        rig.queue.retry(mix: take)
        await waitUntil("the job to be done") { isDone(rig, take) }
    }

    @Test("A job without room does not hold up the one behind it")
    func theNextJobStillRuns() async throws {
        let space = FreeSpace(0)
        let rig = try await StemRunnerRig(availableBytes: space.read)
        defer { Task { await rig.tearDown() } }
        rig.runner.setMachinePauseReasons([.thermal])
        let first = try await rig.files.finalizeNewTake(into: rig.queue)
        let second = try await rig.files.finalizeNewTake(into: rig.queue)
        space.hold()
        rig.runner.setMachinePauseReasons([])
        await waitUntil("the first job's check") { space.readCount == 1 }
        space.release()
        await waitUntil("the first job to be refused and the second asked about") { space.readCount == 2 }
        await waitUntil("the second job to be refused too") {
            rig.queue.status(for: second) == .failed(.insufficientSpace(requiredBytes: Self.required))
        }
        #expect(rig.queue.status(for: first) == .none, "only the newest take keeps a failure to show")
        await settle()
        #expect(space.readCount == 2, "one question per job")
    }

    // MARK: Around a pause

    @Test("The restart after a pause asks again, so a disk filled by the take is noticed")
    func resumeAsksAgain() async throws {
        let space = FreeSpace(Self.justEnough)
        let rig = try await StemRunnerRig(availableBytes: space.read)
        defer { Task { await rig.tearDown() } }
        rig.engine.park(beforeBlock: 2)
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("attempt 1 to be under way") { rig.engine.isParked }
        rig.runner.setMachinePauseReasons([.battery])
        await rig.waitForRunnerIdle()

        space.set(Self.justEnough - 1)
        rig.runner.setMachinePauseReasons([])
        await waitUntil("the restart to be refused") {
            rig.queue.status(for: take) == .failed(.insufficientSpace(requiredBytes: Self.required))
        }
        #expect(space.readCount == 2)
        #expect(rig.performer.performs == 1)
    }

    @Test("A take that starts during the check is not delayed by it, and the job is paused, not failed")
    func pauseDuringTheCheck() async throws {
        let space = FreeSpace(0)
        let rig = try await StemRunnerRig(availableBytes: space.read)
        defer { Task { await rig.tearDown() } }
        space.hold()
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("the check to be in flight") { space.readCount == 1 }

        try await rig.startTake()
        #expect(rig.viewModel.state == .recording, "with the read still hanging")
        space.release()
        await rig.waitForRunnerIdle()
        #expect(rig.queue.status(for: take) == .paused(.recording))
        #expect(rig.queue.jobs.first?.attempts == 0)
        #expect(rig.queue.lastOutcome == nil)
    }

    // MARK: A volume that doesn't answer

    @Test("A volume that doesn't answer starts nothing and fails nothing: the job waits for a change and is asked about again")
    func timeoutWaitsForAWake() async throws {
        let space = FreeSpace(.max)
        let rig = try await StemRunnerRig(
            // Two seconds, because the mix is read under the same limit, unheld.
            runnerProbe: FileSystemProbe(identityTimeout: 2, isHeldElsewhere: { space.isHeld }), availableBytes: space.read
        )
        defer { Task { await rig.tearDown() } }
        space.hold()
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("the check to time out and the attempt to be given back") {
            space.readCount == 1 && rig.runner.attemptsStarted == 1
                && rig.runner.currentAttempt == nil && rig.runner.wakeWaiterCount == 1
        }
        await settle()
        #expect(space.readCount == 1, "not asked again until something changes")
        #expect(rig.performer.performs == 0)
        #expect(rig.queue.status(for: take) == .queued)
        #expect(rig.queue.jobs.first?.attempts == 0)
        #expect(rig.queue.lastOutcome == nil)

        space.release()
        rig.runner.jobsDidBecomeRunnable()
        await waitUntil("the job to be done once the volume answers") { isDone(rig, take) }
    }
}

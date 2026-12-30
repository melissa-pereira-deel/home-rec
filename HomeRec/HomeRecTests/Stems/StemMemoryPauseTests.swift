//
//  StemMemoryPauseTests.swift
//  HomeRecTests
//
//  What a pause costs a job. One for memory pressure uses up an attempt: a
//  split may cause the pressure that stops it, and would then start over
//  without end. Every other pause gives the attempt back.
//

import Foundation
import Testing
@testable import HomeRec

@MainActor
struct StemMemoryPauseTests {

    /// Runs the waiting job up to the unit it is parked before.
    private func startAttempt(_ number: Int, on rig: StemRunnerRig) async {
        await waitUntil("attempt \(number) to be parked") { rig.engine.isParked && rig.runner.currentAttempt != nil }
    }

    private func waitUntilDone(_ take: URL, on rig: StemRunnerRig) async {
        await waitUntil("the job to be done") {
            if case .done = rig.queue.status(for: take) { return true }
            return false
        }
    }

    @Test("A job that memory pressure stops three times has failed, with a relaunch in between too",
          arguments: [false, true])
    func memoryPausesAreBounded(relaunches: Bool) async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.engine.park(beforeBlock: 2)
        let take = try await rig.files.finalizeNewTake(into: rig.queue)

        for number in 1...StemsPolicy.maximumAttempts {
            await startAttempt(number, on: rig)
            rig.engine.park(beforeBlock: 2)
            rig.runner.setMachinePauseReasons([.memoryPressure])
            await rig.waitForRunnerIdle()
            #expect(rig.queue.jobs.first?.attempts == number)
            guard number < StemsPolicy.maximumAttempts else { break }
            #expect(rig.queue.status(for: take) == .paused(.memoryPressure))
            await rig.queue.waitUntilSettled()
            #expect(try rig.files.readQueueFile().jobs.first?.attempts == number)
            if relaunches { await rig.relaunch() }
            rig.runner.setMachinePauseReasons([])
        }
        #expect(rig.queue.status(for: take) == .failed(.engine), "a job that can't be split says so at once")
        #expect(rig.queue.lastOutcome?.outcome == .failed)
        #expect(rig.queue.lastOutcome?.reason == "memory")
        #expect(StemsDiagnostics.safeReason("memory") == "memory", "the support report withholds it")
        #expect(rig.temporaryFolders().isEmpty)

        // Not by itself, whatever the memory does; and not at the next launch.
        rig.runner.setMachinePauseReasons([])
        await settle()
        #expect(rig.runner.currentAttempt == nil && !rig.engine.isParked)
        #expect(rig.performer.performs == StemsPolicy.maximumAttempts)
        if relaunches {
            await rig.relaunch()
            await settle()
            #expect(rig.queue.status(for: take) == .failed(.engine))
            #expect(rig.queue.lastOutcome?.reason == "memory")
            #expect(rig.performer.performs == StemsPolicy.maximumAttempts)
        }

        // "Try again" starts from the beginning.
        rig.engine.release()
        rig.queue.retry(mix: take)
        await waitUntilDone(take, on: rig)
        #expect(rig.performer.performs == StemsPolicy.maximumAttempts + 1)
    }

    @Test("A job that memory pressure stops twice is split once there is memory")
    func twoMemoryPausesAreNotTheEnd() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.engine.park(beforeBlock: 2)
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        for number in 1...2 {
            await startAttempt(number, on: rig)
            if number == 1 { rig.engine.park(beforeBlock: 2) }
            rig.runner.setMachinePauseReasons([.memoryPressure])
            await rig.waitForRunnerIdle()
            rig.runner.setMachinePauseReasons([])
        }
        await waitUntilDone(take, on: rig)
    }

    /// Everything but memory pressure that stops an attempt without ending its
    /// job.
    enum Interruption: String, CaseIterable, Sendable {
        case recording, sleep, thermal, lowPowerMode, battery, eject, quit
    }

    @Test("After more interruptions of any other kind than a job has attempts it is still split", arguments: Interruption.allCases)
    func otherInterruptionsNeverCount(_ interruption: Interruption) async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        // At its first unit: each unit is real work for a processor that a busy
        // Mac gives this priority late, and none of it matters here. With units
        // to compute, a step once took more than 10 s (2026-12-29), most likely
        // for that reason. If one still does, look for a delay in the app.
        rig.engine.park(beforeBlock: 0)
        let take = try await rig.files.finalizeNewTake(into: rig.queue)

        let interruptions = StemsPolicy.maximumAttempts + 2
        for number in 1...interruptions {
            await startAttempt(number, on: rig)
            #expect(rig.queue.jobs.first?.attempts == 1)
            if number < interruptions { rig.engine.park(beforeBlock: 0) }
            switch interruption {
            case .recording:
                // Too short to be split, so that this job stays the only one.
                try await rig.startTake()
                await rig.waitForRunnerIdle()
                #expect(rig.queue.jobs.first?.attempts == 0)
                rig.durationClock.advance(by: 2)
                await rig.viewModel.stopRecording()
                await rig.passResumeDelay()
            case .eject:
                rig.runner.stopUsing(volume: StemPath.canonical(rig.files.saveDirectory))
            case .quit:
                await rig.relaunch { #expect(rig.queue.jobs.first?.attempts == 0) }
            case .sleep, .thermal, .lowPowerMode, .battery:
                rig.runner.setMachinePauseReasons([try #require(StemsPauseReason(rawValue: interruption.rawValue))])
                await rig.waitForRunnerIdle()
                #expect(rig.queue.jobs.first?.attempts == 0)
                rig.runner.setMachinePauseReasons([])
            }
        }
        await waitUntilDone(take, on: rig)
        #expect(rig.performer.performs == interruptions + 1)
    }

    /// What else happens before an attempt that is being stopped has returned.
    enum Company: String, CaseIterable, Sendable {
        case togetherWithHeat, togetherWithBattery, heatAfter, recordingBefore, recordingAfter
        /// Over again before the attempt has returned.
        case shortRecordingAfter
        case ejectAfter, quitAfter
    }

    @Test("Memory pressure with anything else at the same time, a new recording above all, costs the job nothing",
          arguments: Company.allCases)
    func memoryPressureInCompanyDoesNotCount(_ company: Company) async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        // A prediction in flight, so that the attempt outlasts the first cause.
        rig.engine.park(beforeBlock: 2, ignoresCancellation: true)
        try await rig.files.finalizeNewTake(into: rig.queue)
        await startAttempt(1, on: rig)

        switch company {
        case .togetherWithHeat:
            rig.runner.setMachinePauseReasons([.memoryPressure, .thermal])
        case .togetherWithBattery:
            rig.runner.setMachinePauseReasons([.memoryPressure, .battery])
        case .heatAfter:
            rig.runner.setMachinePauseReasons([.memoryPressure])
            rig.runner.setMachinePauseReasons([.memoryPressure, .thermal])
        case .recordingBefore:
            try await rig.startTake()
            rig.runner.setMachinePauseReasons([.memoryPressure])
        case .recordingAfter:
            rig.runner.setMachinePauseReasons([.memoryPressure])
            try await rig.startTake()
        case .shortRecordingAfter:
            rig.runner.setMachinePauseReasons([.memoryPressure])
            try await rig.startTake()
            rig.durationClock.advance(by: 2)
            await rig.viewModel.stopRecording()
        case .ejectAfter:
            rig.runner.setMachinePauseReasons([.memoryPressure])
            rig.runner.stopUsing(volume: StemPath.canonical(rig.files.saveDirectory))
        case .quitAfter:
            rig.runner.setMachinePauseReasons([.memoryPressure])
            rig.runner.applicationWillTerminate()
        }
        #expect(rig.engine.isParked, "the attempt was to be on its way out still")
        rig.engine.release()
        await rig.waitForRunnerIdle()
        #expect(rig.queue.jobs.count == 1)
        #expect(rig.queue.jobs.first?.attempts == 0)
    }

    /// Finished stems are only waiting for their name.
    @Test("Stems that are finished as memory runs short are kept")
    func finishedStemsAreKept() async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.performer.holdNextBeforeReturning()
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("the performer to hold") { rig.performer.isHolding }
        rig.runner.setMachinePauseReasons([.memoryPressure])
        rig.performer.releaseHold()
        await waitUntilDone(take, on: rig)
        #expect(rig.stemsFolders().count == 1)
    }
}

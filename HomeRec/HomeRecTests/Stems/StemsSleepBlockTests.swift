//
//  StemsSleepBlockTests.swift
//  HomeRecTests
//
//  When an attempt keeps the Mac from falling asleep by itself: on which power,
//  for how long without progress, and that every way out of an attempt ends it,
//  once. The real runner, on the rig's manual clock; only what macOS is asked
//  for is counted instead of asked. The last suite asks macOS.
//

import AppKit
import Foundation
import IOKit.pwr_mgt
import Testing
@testable import HomeRec

@MainActor
struct StemsSleepBlockTests {

    /// An attempt in its first unit, which can't be interrupted.
    private func rigInAnAttempt(on power: RuntimeConditions.PowerSource) async throws -> (rig: StemRunnerRig, take: URL) {
        let rig = try await StemRunnerRig()
        rig.runner.setPowerSource(power)
        rig.engine.park(beforeBlock: 0, ignoresCancellation: true)
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("the attempt to be under way") { rig.engine.isParked }
        // The engine's first word. Every later one is the test's.
        await waitUntil("the first progress to have arrived") { rig.runner.furthestProgress == 0 }
        return (rig, take)
    }

    // MARK: - Every way out

    enum AttemptEnd: String, CaseIterable, Sendable {
        case done, failed, failedForNow, skipped

        var error: SeparationError? {
            switch self {
            case .done: nil
            case .failed: .modelUnavailable
            case .failedForNow: .inferenceFailed(segment: 0)
            case .skipped: .silentInput
            }
        }
    }

    @Test("An attempt that comes to an end lets the Mac sleep, once", arguments: AttemptEnd.allCases)
    func endedByItself(_ end: AttemptEnd) async throws {
        let (rig, _) = try await rigInAnAttempt(on: .ac)
        defer { Task { await rig.tearDown() } }
        #expect(rig.isSleepBlocked == true)
        rig.performer.update { $0.errorAfterRun = end.error }
        rig.engine.release()
        await waitUntil("the attempt to have ended") {
            rig.activityEnds == 1 && rig.runner.currentAttempt == nil && rig.runner.discardsInFlight == 0
        }
        #expect(rig.sleepBlocksBegun == 1)
        #expect(rig.sleepBlocksEnded == 1)
    }

    enum Stop: String, CaseIterable, Sendable {
        case cancelled, off, modelGone, sleep, heat, battery, recording, eject, quit
    }

    /// Not when it has returned: that may take as long as its drive does.
    @Test("An attempt that is stopped lets the Mac sleep at once, and once", arguments: Stop.allCases)
    func stopped(_ stop: Stop) async throws {
        let (rig, take) = try await rigInAnAttempt(on: .ac)
        defer { Task { await rig.tearDown() } }
        #expect(rig.isSleepBlocked == true)

        switch stop {
        case .cancelled: rig.queue.cancel(mix: take)
        case .off: rig.queue.setEnabled(false)
        case .modelGone: rig.queue.modelBecameUnavailable()
        case .sleep: rig.runner.setMachinePauseReasons([.sleep])
        case .heat: rig.runner.setMachinePauseReasons([.thermal])
        case .battery: rig.runner.setMachinePauseReasons([.battery])
        case .recording: try await rig.startTake()
        case .eject: rig.runner.stopUsing(volume: StemPath.canonical(rig.files.saveDirectory))
        case .quit: rig.center.post(name: NSApplication.willTerminateNotification, object: nil)
        }
        #expect(rig.isSleepBlocked == false)
        #expect(rig.engine.isParked, "the attempt was to be on its way out still")
        #expect(rig.activityEnds == 0, "App Nap is held off until the attempt has returned")

        // What still arrives on the way out changes nothing.
        rig.performer.sendLate(.progress(0.5), fromAttempt: 0)
        rig.runner.setPowerSource(.ac)
        await settle()
        #expect(rig.sleepBlocksBegun == 1)

        // Whatever starts after this one is not what is tested.
        rig.runner.setPowerSource(.unknown)
        rig.engine.release()
        await waitUntil("the attempt to have returned") { rig.activityEnds >= 1 }
        #expect(rig.sleepBlocksBegun == 1)
        #expect(rig.sleepBlocksEnded == 1)
    }

    @Test("A recording that begins has the block gone before its file is made")
    func releasedInsideTheTransition() async throws {
        let (rig, _) = try await rigInAnAttempt(on: .ac)
        defer { Task { await rig.tearDown() } }
        final class Seen { var isBlocked: Bool? }
        let seen = Seen()
        rig.controller.onStart = { [rig] in seen.isBlocked = rig.isSleepBlocked }
        try await rig.startTake()
        #expect(seen.isBlocked == false)
    }

    @Test("Each attempt has a block of its own")
    func oneForEachAttempt() async throws {
        let (rig, _) = try await rigInAnAttempt(on: .ac)
        defer { Task { await rig.tearDown() } }
        rig.runner.setMachinePauseReasons([.thermal])
        rig.engine.release()
        await rig.waitForRunnerIdle()
        #expect(rig.isSleepBlocked == false)
        rig.engine.park(beforeBlock: 0)
        rig.runner.setMachinePauseReasons([])
        await waitUntil("the second attempt to be under way") { rig.engine.isParked }
        #expect(rig.sleepBlocksBegun == 2)
        #expect(rig.isSleepBlocked == true)
    }

    // MARK: - Power

    @Test("Only mains power keeps the Mac awake; App Nap is held off on any", arguments: RuntimeConditions.PowerSource.allCases)
    func eachKindOfPower(_ power: RuntimeConditions.PowerSource) async throws {
        let (rig, _) = try await rigInAnAttempt(on: power)
        defer { Task { await rig.tearDown() } }
        #expect(rig.isSleepBlocked == (power == .ac))
        #expect(rig.activityBegins == 1)
        #expect(rig.activityEnds == 0)
        if power == .ac {
            await waitUntil("the wait for progress") { rig.clock.sleeperCount == 1 }
        } else {
            await settle()
            #expect(rig.clock.sleeperCount == 0, "nothing to wait for with nothing blocked")
        }
    }

    @Test("Power that changes during an attempt is followed", arguments: [RuntimeConditions.PowerSource.ups, .unknown, .battery])
    func powerChanges(_ other: RuntimeConditions.PowerSource) async throws {
        let (rig, _) = try await rigInAnAttempt(on: other)
        defer { Task { await rig.tearDown() } }
        #expect(rig.isSleepBlocked == false)
        rig.runner.setPowerSource(.ac)
        #expect(rig.isSleepBlocked == true)
        rig.runner.setPowerSource(.ac)
        #expect(rig.sleepBlocksBegun == 1, "the same news again asks for nothing more")
        rig.runner.setPowerSource(other)
        #expect(rig.isSleepBlocked == false)
        rig.runner.setPowerSource(.ac)
        #expect(rig.isSleepBlocked == true)
        #expect(rig.sleepBlocksBegun == 2)
        #expect(rig.runner.isCurrentAttemptCancelled == false)
    }

    // MARK: - Progress

    private func report(_ fraction: Double, on rig: StemRunnerRig) async {
        rig.performer.sendLate(.progress(fraction), fromAttempt: 0)
        await waitUntil("the progress to have arrived") { rig.runner.furthestProgress == fraction }
    }

    @Test("Ten minutes without progress let the Mac sleep, and progress keeps it awake again")
    func tenMinutes() async throws {
        let (rig, _) = try await rigInAnAttempt(on: .ac)
        defer { Task { await rig.tearDown() } }
        rig.clock.advance(by: 300)
        // Less than the queue is told of: a long recording takes a slow Mac
        // more than ten minutes for one percent.
        await report(0.001, on: rig)
        #expect(rig.queue.currentFraction == 0)

        rig.clock.advance(by: 300)      // ten minutes after the attempt began
        await waitUntil("the rest of the wait to begin") { rig.clock.nextDeadline == 900 }
        #expect(rig.isSleepBlocked == true)
        rig.clock.advance(by: 299.9)
        await settle()
        #expect(rig.isSleepBlocked == true, "stopped before ten minutes without progress")
        rig.clock.advance(by: 0.1)
        await waitUntil("the Mac to be allowed to sleep") { rig.isSleepBlocked == false }
        #expect(rig.runner.isCurrentAttemptCancelled == false, "the attempt itself goes on")
        #expect(rig.activityEnds == 0)
        #expect(rig.clock.sleeperCount == 0)

        // The same place as before is no progress.
        rig.performer.sendLate(.progress(0.001), fromAttempt: 0)
        await settle()
        #expect(rig.isSleepBlocked == false)
        rig.clock.advance(by: 3600)
        await report(0.002, on: rig)
        #expect(rig.isSleepBlocked == true)
        #expect(rig.sleepBlocksBegun == 2)

        await waitUntil("the new wait to begin") { rig.clock.nextDeadline == rig.clock.now + 600 }
        rig.clock.advance(by: 600)
        await waitUntil("the Mac to be allowed to sleep again") { rig.isSleepBlocked == false }
        #expect(rig.sleepBlocksEnded == 2)
    }

    @Test("An attempt that got stuck on a UPS doesn't keep the Mac awake when mains power is back")
    func stuckWhilePowerWasAway() async throws {
        let (rig, _) = try await rigInAnAttempt(on: .ups)
        defer { Task { await rig.tearDown() } }
        rig.clock.advance(by: 600)
        rig.runner.setPowerSource(.ac)
        #expect(rig.isSleepBlocked == false)
        await report(0.1, on: rig)
        #expect(rig.isSleepBlocked == true)
    }

    // MARK: - In the app

    @Test("The app's own wiring: mains power blocks sleep during a split, a UPS doesn't, and nothing is blocked before or after")
    func wiring() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        let predictions = try await GatedPrediction(standIn: "gains")
        rig.predictions = predictions
        try await rig.launch(installing: "gains")
        predictions.holdOnce { $0 >= 1 }
        try await rig.recordTake()
        #expect(rig.sleepBlocks == 0)
        await rig.passDelaysAfterTake()
        await waitUntil("the job to be mid-segment", timeout: StemsAppRig.splitTimeout) { predictions.isHolding }
        #expect(rig.sleepBlocks == 1)

        var conditions = StemsAppRig.calm
        conditions.powerSource = .ups
        rig.monitor.send(conditions)
        await waitUntil("the Mac to be allowed to sleep") { rig.sleepBlocks == 0 }
        #expect(rig.runner.isCurrentAttemptCancelled == false)
        rig.monitor.send(StemsAppRig.calm)
        await waitUntil("mains power to be noticed") { rig.sleepBlocks == 1 }

        predictions.release()
        await rig.waitForOutcome(.done)
        #expect(rig.sleepBlocks == 0)
    }
}

// MARK: - What macOS says

/// The runner's own activities, read back from macOS the way `pmset -g
/// assertions` reads them. Nothing appears on screen, and the Mac is kept awake
/// for as long as the test takes.
@MainActor
struct StemsSleepAssertionTests {

    /// The kinds of assertion that this process holds under `reason`.
    private func assertions(named reason: String) throws -> [String] {
        var byProcess: Unmanaged<CFDictionary>?
        try #require(IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess)
        let all = try #require(byProcess?.takeRetainedValue() as? [NSNumber: [[String: Any]]])
        return (all[NSNumber(value: getpid())] ?? [])
            .filter { $0[kIOPMAssertionNameKey] as? String == reason }
            .compactMap { $0[kIOPMAssertionTypeKey] as? String }
    }

    @Test("During an attempt this process blocks idle sleep, and not the display's, and after it nothing")
    func theRealActivity() async throws {
        #expect(StemJobRunner.activityReason == "Splitting stems", "the checks by hand look for these words")
        // Other suites split stems in this process too.
        let reason = "\(StemJobRunner.activityReason) \(UUID().uuidString)"
        let rig = try await StemRunnerRig(blockIdleSleep: { StemJobRunner.beginIdleSleepBlock(reason: reason) })
        defer { Task { await rig.tearDown() } }
        rig.runner.setPowerSource(.ac)
        rig.engine.park(beforeBlock: 0)
        #expect(try assertions(named: reason).isEmpty)
        try await rig.files.finalizeNewTake(into: rig.queue)
        await waitUntil("the attempt to be under way") { rig.engine.isParked }
        #expect(try assertions(named: reason) == ["PreventUserIdleSystemSleep"])

        rig.engine.release()
        await waitUntil("the attempt to have ended") { rig.activityEnds == 1 }
        // It is let go of on another thread.
        await waitUntil("macOS to have been told") { (try? assertions(named: reason).isEmpty) == true }
    }

    @Test("Holding off App Nap alone lets the Mac sleep")
    func appNapAlone() throws {
        let reason = UUID().uuidString
        let end = StemJobRunner.beginAppNapActivity(reason: reason)
        #expect(try assertions(named: reason).isEmpty)
        end()
    }
}

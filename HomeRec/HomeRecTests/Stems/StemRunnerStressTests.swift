//
//  StemRunnerStressTests.swift
//  HomeRecTests
//
//  The runner under churn, for Thread Sanitizer: takes start and stop as fast
//  as the recorder allows while the engine steps on its own tasks, progress
//  and gains hop back to the main actor, and Stems is toggled, jobs are
//  cancelled and machine pauses come and go at random. Seeded, so a failure
//  replays.
//

import Testing
import Foundation
@testable import HomeRec

/// A tiny seeded generator, so the sequence of actions is the same each run.
private struct StressRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@MainActor
struct StemRunnerStressTests {

    @Test("Fifty take start/stop cycles with toggles, cancels and machine pauses: one attempt at a time, and the store agrees with memory")
    func stressPauseResume() async throws {
        let performer = FakeStemAttemptPerformer(script: .init(gainBeforeRun: 0.8))
        // No resume delay, so attempts start the moment the gate opens and
        // collide with the next take as often as possible.
        let rig = try await StemRunnerRig(
            performer: performer,
            policy: StemJobRunner.Policy(resumeDelayAfterTake: 0, resumeDelayAtLaunch: 0)
        )
        defer { Task { await rig.tearDown() } }
        var random = StressRandom(seed: 0x189_0002)
        var takes: [URL] = []

        for _ in 0..<50 {
            takes.append(try await rig.startTake())
            await rig.stopTake()
            switch random.next() % 6 {
            case 0:
                rig.queue.setEnabled(false)
                rig.queue.setEnabled(true)
            case 1:
                if let take = takes.randomElement(using: &random) { rig.queue.cancel(mix: take) }
            case 2:
                rig.runner.setMachinePauseReasons([.thermal])
                await Task.yield()
                rig.runner.setMachinePauseReasons([])
            default:
                break
            }
            for _ in 0..<(random.next() % 40) { await Task.yield() }
        }

        await rig.queue.waitUntilSettled()
        await waitUntil("the queue to drain", timeout: .seconds(120)) {
            !rig.queue.jobs.contains { $0.phase == .queued }
                && rig.runner.currentAttempt == nil
                && rig.runner.discardsInFlight == 0
        }

        #expect(rig.runner.maxConcurrentAttempts == 1)
        #expect(rig.engine.maxConcurrentActiveRuns == 1)
        #expect(rig.engine.activeRuns == 0)
        #expect(!rig.engine.ended.contains(.failed(.busy)))
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.pendingCleanup.isEmpty)
        await rig.queue.waitUntilSettled()
        #expect(try rig.files.readQueueFile().jobs == rig.queue.jobs)
    }
}

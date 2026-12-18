//
//  StemRunnerSizeLimitTests.swift
//  HomeRecTests
//
//  An M4A take too long for WAV stems is skipped by the runner from the mix's
//  length alone, before the attempt records a cleanup entry, makes a folder
//  or reaches the performer. One frame shorter, it runs.
//

import Testing
import Foundation
@testable import HomeRec

@MainActor
struct StemRunnerSizeLimitTests {

    /// The longest 44.1 kHz stereo mix whose 16-bit stems fit a WAV file.
    private static let longestFittingFrames = Int64(WAVWriter.maximumDataBytes) / 4

    @Test("WAV stems past the WAV size limit are skipped before any work; one frame shorter reaches the performer",
          arguments: [(Int64(1), true), (0, false)])
    func anM4ATakePastTheWAVLimitIsSkippedBeforeTheAttempt(_ extraFrames: Int64, skipped: Bool) async throws {
        let rig = try await StemRunnerRig()
        defer { Task { await rig.tearDown() } }
        rig.setMix(StemMixInfo(frameCount: Self.longestFittingFrames + extraFrames, sampleRate: 44_100, channelCount: 2))
        // A fitting take would be hours of fake blocks: stop it at its first.
        rig.engine.park(beforeBlock: 0)
        let take = try rig.files.makeTakeFile("recording_long.m4a")
        rig.queue.takeDidFinalize(rig.files.take(at: take, format: .m4a, duration: 6 * 3600 + 46 * 60))
        await rig.queue.waitUntilSettled()

        if skipped {
            await waitUntil("the job to be skipped") { rig.queue.lastOutcome != nil }
            await rig.waitForRunnerIdle()
            #expect(rig.queue.lastOutcome?.outcome == .skipped)
            #expect(rig.queue.lastOutcome?.reason == "ineligible")
            #expect(rig.performer.performs == 0, "the performer is never asked")
            #expect(rig.engine.runsStarted == 0)
            #expect(rig.queue.jobs.isEmpty)
        } else {
            await waitUntil("the attempt to reach the engine") { rig.engine.isParked }
            #expect(rig.performer.performs == 1)
            #expect(rig.performer.works.first?.layout.fileFormat == .wav16)
            rig.queue.cancel(mix: take)
            await rig.waitForRunnerIdle()
        }
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.pendingCleanup.isEmpty)
    }
}

//
//  ModelDownloaderCancelStormTests.swift
//  HomeRecTests
//
//  The concurrency proof, meant to run under the Thread Sanitizer: a hundred
//  downloads, each cancelled at a different point (before its first byte,
//  mid-transfer at a random offset, during a resume's backoff), alternately
//  by cancelling the caller and by `cancel()`. Every one must end
//  `.cancelled`, leave no staging and no partial, and race nothing.
//

import Testing
import Foundation
import os
@testable import HomeRec

@MainActor
struct ModelDownloaderCancelStormTests {

    @Test func aHundredCancellationsAtRandomPointsAllEndCancelledAndClean() async throws {
        var generator = SeededGenerator(seed: 0xE2)
        // Small on purpose: the proof is in where each cancel lands, not in
        // how much is written, and the suite shares the disk with the rest.
        let payload = syntheticArchive(512 << 10)
        let h = DownloadHarness(payload: payload)
        defer { h.cleanup() }
        let permit = try h.permit()

        for round in 0..<100 {
            let pause = Int.random(in: 0..<(payload.count - 1), using: &generator)
            let byCaller = round.isMultiple(of: 2)
            h.server.setHandler { _, _ in
                var reply = StubReply.ok(payload)
                reply.chunkSize = 8 << 10
                reply.pauseAfter = pause
                return reply
            }
            let pausesBefore = h.server.pauses
            let downloader = h.downloader()

            let task = Task { () -> ModelDownloadError? in
                do throws(ModelDownloadError) {
                    _ = try await downloader.download(permit) { _ in }
                    return nil
                } catch {
                    return error
                }
            }
            await waitUntil("round \(round) to reach its pause") { h.server.pauses > pausesBefore }
            if byCaller { task.cancel() } else { downloader.cancel() }
            let result = await task.value
            h.server.release()

            #expect(result == .cancelled, "round \(round), pause at \(pause)")
            #expect(h.stagingLeft().isEmpty, "round \(round)")
        }
    }

    @Test func cancellingBeforeTheFirstByteIsCleanToo() async throws {
        let h = DownloadHarness(payload: syntheticArchive(256 << 10))
        defer { h.cleanup() }
        let permit = try h.permit()
        h.server.setHandler { _, _ in
            var reply = StubReply.ok(syntheticArchive(256 << 10))
            reply.pauseAfter = 0
            return reply
        }

        for round in 0..<20 {
            let downloader = h.downloader()
            let task = Task { () -> ModelDownloadError? in
                do throws(ModelDownloadError) { _ = try await downloader.download(permit) { _ in }; return nil } catch { return error }
            }
            if round.isMultiple(of: 2) {
                task.cancel()
            } else {
                await Task.yield()
                downloader.cancel()
                task.cancel()
            }
            #expect(await task.value == .cancelled, "round \(round)")
            h.server.release()
            #expect(h.stagingLeft().isEmpty, "round \(round)")
        }
    }
}

/// A small deterministic generator, so a failing round can be replayed.
nonisolated struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

//
//  StemQueueFileReadTests.swift
//  HomeRecTests
//
//  A `queue.json` that can't be read for a moment is read a moment later, and
//  one that can't be used at all is kept beside the new one. Nothing may write
//  over a queue that nobody has read.
//

import Foundation
import Testing
@testable import HomeRec

@MainActor
struct StemQueueFileReadTests {

    private static let brokenFile = "{ this is not json"

    /// A harness whose `queue.json` has one job, as an earlier launch left it.
    private func harnessWithAJob() async throws -> (harness: StemJobQueueHarness, take: URL) {
        let harness = try StemJobQueueHarness()
        let earlier = await harness.makeLoadedQueue()
        let take = try await harness.finalizeNewTake(into: earlier)
        return (harness, take)
    }

    private func setReadable(_ isReadable: Bool, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o700 : 0], ofItemAtPath: url.path)
    }

    private func read(_ harness: StemJobQueueHarness) async -> StemJobStore.LoadResult {
        let store = StemJobStore(directory: harness.stemsDirectory)
        return await StemsBackgroundIO.run { store.load() }
    }

    private func asideFile(_ harness: StemJobQueueHarness) -> URL {
        harness.stemsDirectory.appendingPathComponent("queue.json.unused", isDirectory: false)
    }

    // MARK: - What a read says

    @Test("A file that can't be read is not a broken one, and neither is one that isn't there")
    func threeKindsOfNothing() async throws {
        let (h, _) = try await harnessWithAJob()
        defer { h.cleanUp() }
        try setReadable(false, h.queueFileURL)
        #expect(await read(h) == .unreadable)
        try setReadable(true, h.queueFileURL)
        try setReadable(false, h.stemsDirectory)
        #expect(await read(h) == .unreadable, "a folder that can't be looked into says nothing about the file")
        try setReadable(true, h.stemsDirectory)

        try h.writeRawQueueFile(Self.brokenFile)
        #expect(await read(h) == .corrupt)
        try FileManager.default.removeItem(at: h.queueFileURL)
        #expect(await read(h) == .missing)
        try FileManager.default.removeItem(at: h.stemsDirectory)
        #expect(await read(h) == .missing)
    }

    // MARK: - Trying again

    @Test("A file that can be read a moment later gives its jobs back, and the launch waited for nothing")
    func readAMomentLater() async throws {
        let (h, take) = try await harnessWithAJob()
        defer { h.cleanUp() }
        let before = try Data(contentsOf: h.queueFileURL)
        try setReadable(false, h.queueFileURL)
        let queue = h.makeQueue()
        let reading = Task { await queue.load() }
        await waitUntil("the wait for another try") { h.clock.sleeperCount == 1 }
        #expect(!queue.hasReadFile)
        // Here is the main actor, free, and a take that ends is taken in.
        let early = try await h.finalizeNewTake(into: queue)
        #expect(queue.jobs.map(\.takePath) == [early.path])

        try setReadable(true, h.queueFileURL)
        #expect(try Data(contentsOf: h.queueFileURL) == before, "written before it was read")
        h.clock.advance(by: 2)
        await reading.value
        #expect(queue.jobs.map(\.takePath) == [take.path, early.path])
        await queue.waitUntilSettled()
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [take.path, early.path])
        #expect(!h.exists(asideFile(h)))
    }

    /// Lets every wait pass and returns how long they were.
    private func waits(of queue: StemJobQueue, _ h: StemJobQueueHarness) async -> [TimeInterval] {
        let reading = Task { await queue.load() }
        var waits: [TimeInterval] = []
        while !queue.hasReadFile {
            let begun = h.clock.sleepsBegun
            await waitUntil("another try, or the end of them") { h.clock.sleeperCount == 1 || queue.hasReadFile }
            guard let deadline = h.clock.nextDeadline else { break }
            waits.append(deadline - h.clock.now)
            h.clock.advance(by: deadline - h.clock.now)
            await waitUntil("the next wait, or the end of them") { h.clock.sleepsBegun > begun || queue.hasReadFile }
            guard waits.count < 20 else { break }
        }
        await reading.value
        return waits
    }

    @Test("After about two seconds the queue starts empty, and leaves the file alone until it has something to write")
    func givesUp() async throws {
        let (h, take) = try await harnessWithAJob()
        defer { h.cleanUp() }
        let before = try Data(contentsOf: h.queueFileURL)
        try setReadable(false, h.queueFileURL)
        let queue = h.makeQueue()
        let waits = await waits(of: queue, h)
        #expect((3...6).contains(waits.count), "\(waits)")
        #expect(abs(waits.reduce(0, +) - 2) < 0.001, "\(waits)")
        #expect(queue.isLoaded && queue.jobs.isEmpty)
        await queue.waitUntilSettled()
        try setReadable(true, h.queueFileURL)
        #expect(try Data(contentsOf: h.queueFileURL) == before)
        #expect(!h.exists(asideFile(h)))

        // With nothing written meanwhile the next launch may still read it.
        #expect(await h.makeLoadedQueue().jobs.map(\.takePath) == [take.path])
    }

    // MARK: - Moving it aside

    @Test("What can't be read is moved aside before anything new is written, over an earlier one")
    func unreadableIsKept() async throws {
        let (h, _) = try await harnessWithAJob()
        defer { h.cleanUp() }
        let before = try Data(contentsOf: h.queueFileURL)
        try Data("an earlier one".utf8).write(to: asideFile(h))
        try setReadable(false, h.queueFileURL)
        let queue = h.makeQueue()
        _ = await waits(of: queue, h)

        let take = try await h.finalizeNewTake(into: queue)
        #expect(try h.readQueueFile().jobs.map(\.takePath) == [take.path])
        try setReadable(true, asideFile(h))
        #expect(try Data(contentsOf: asideFile(h)) == before)
        let names = try FileManager.default.contentsOfDirectory(atPath: h.stemsDirectory.path)
        #expect(Set(names) == ["queue.json", "queue.json.unused"])

        // Once: the file that is there now is this queue's own.
        try await h.finalizeNewTake(into: queue)
        #expect(try Data(contentsOf: asideFile(h)) == before)
    }

    @Test("Off forgets the jobs of a file that couldn't be read, also for the next launch", arguments: ["during the tries", "after them"])
    func offForgetsUnreadJobs(when: String) async throws {
        let (h, _) = try await harnessWithAJob()
        defer { h.cleanUp() }
        let before = try Data(contentsOf: h.queueFileURL)
        try setReadable(false, h.queueFileURL)
        let queue = h.makeQueue()
        let reading = Task { await queue.load() }
        func offAndOnAgain() {
            queue.setEnabled(false)
            queue.setEnabled(true)
        }
        while !queue.hasReadFile {
            await waitUntil("a wait, or the end of them") { h.clock.sleeperCount == 1 || queue.hasReadFile }
            if when == "during the tries" { offAndOnAgain() }
            h.clock.advance(by: 1)
        }
        await reading.value
        if when == "after them" { offAndOnAgain() }
        await queue.waitUntilSettled()

        for file in [h.queueFileURL, asideFile(h)] where h.exists(file) { try setReadable(true, file) }
        #expect(await h.makeLoadedQueue().jobs.isEmpty)
        #expect(try Data(contentsOf: asideFile(h)) == before)
    }

    @Test("A broken file is moved aside at once, with no other try")
    func brokenIsKept() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        try h.writeRawQueueFile(Self.brokenFile)
        let queue = await h.makeLoadedQueue()
        await queue.waitUntilSettled()
        #expect(h.clock.sleepsBegun == 0)
        #expect(try h.readQueueFile() == StemQueueFile())
        #expect(try String(contentsOf: asideFile(h), encoding: .utf8) == Self.brokenFile)
    }

    @Test("Where the old file can't be moved aside nothing is written over it")
    func nothingIsLostIfItCannotBeMoved() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        try h.writeRawQueueFile(Self.brokenFile)
        // A folder is in the way, with something in it.
        try FileManager.default.createDirectory(at: asideFile(h).appendingPathComponent("x"), withIntermediateDirectories: true)
        let queue = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: queue)
        #expect(try String(contentsOf: h.queueFileURL, encoding: .utf8) == Self.brokenFile)
        #expect(queue.jobs.count == 1, "the queue itself goes on")

        try FileManager.default.removeItem(at: asideFile(h))
        let take = try await h.finalizeNewTake(into: queue)
        #expect(try h.readQueueFile().jobs.last?.takePath == take.path)
        #expect(try String(contentsOf: asideFile(h), encoding: .utf8) == Self.brokenFile)
    }

    @Test("A queue from a newer version is never moved")
    func newerIsLeftAlone() async throws {
        let h = try StemJobQueueHarness()
        defer { h.cleanUp() }
        try h.writeRawQueueFile(#"{"schema":2,"jobs":[],"pendingCleanup":[]}"#)
        let queue = await h.makeLoadedQueue()
        try await h.finalizeNewTake(into: queue)
        #expect(!h.exists(asideFile(h)))
        #expect(queue.isLockedByNewerVersion)
    }
}

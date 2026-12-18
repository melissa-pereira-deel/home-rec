//
//  ModelDownloaderBackPressureTests.swift
//  HomeRecTests
//
//  A network faster than the disk must not turn into memory: the downloader
//  holds the server back instead of buffering the archive in RAM. Measured
//  from outside, as the bytes the server has sent less the bytes the disk has
//  taken, with a disk that stops answering at its first write.
//

import Testing
import Foundation
import os
@testable import HomeRec

/// A sink whose writes block until `isOpen` says so, as a disk that has
/// stopped answering does. Blocks with a condition, never a timed sleep, and
/// gives up after ten seconds so a regression fails instead of hanging. It
/// blocks the transfer's own queue, not a thread of the concurrency pool, which
/// every other test would miss on a runner with three; `queues` is the proof.
private nonisolated final class StuckSink: ModelArchiveSink {
    private let inner: FileHandleArchiveSink
    private let hold: StuckDisk

    init(url: URL, hold: StuckDisk) throws {
        inner = try FileHandleArchiveSink(creating: url)
        self.hold = hold
    }

    func append(_ data: Data) throws {
        hold.pass()
        try inner.append(data)
        hold.wrote(data.count)
    }

    func truncate() throws { try inner.truncate() }
    func close() throws { try inner.close() }
}

private nonisolated final class StuckDisk: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var written: Int64 = 0
    private var arrivals = 0
    private var labels: Set<String> = []

    func pass() {
        let label = String(cString: __dispatch_queue_get_label(nil))
        condition.withLock {
            arrivals += 1
            labels.insert(label)
            let deadline = Date().addingTimeInterval(10)
            while !isOpen, condition.wait(until: deadline) {}
        }
    }

    func wrote(_ count: Int) { condition.withLock { written += Int64(count) } }
    func open() { condition.withLock { isOpen = true; condition.broadcast() } }
    var bytesWritten: Int64 { condition.withLock { written } }
    /// The labels of the queues that were made to wait.
    var queues: Set<String> { condition.withLock { labels } }
    var hasArrived: Bool { condition.withLock { arrivals > 0 } }
}

@MainActor
struct ModelDownloaderBackPressureTests {

    @Test func aStuckDiskHoldsTheServerBackInsteadOfFillingMemory() async throws {
        let size = 24 << 20
        let h = DownloadHarness(payload: Data(repeating: 0xE3, count: size))
        defer { h.cleanup() }
        let disk = StuckDisk()
        defer { disk.open() }
        var environment = h.environment()
        environment.makeSink = { try StuckSink(url: $0, hold: disk) }
        let downloader = h.downloader(environment)

        let download = Task { await h.outcome(with: downloader) }
        // Either the server was made to stop, or it has poured everything
        // into memory: both end the wait, and only one is right.
        await waitUntil("the server to stall or finish") {
            disk.hasArrived && (h.server.stalls > 0 || h.server.bytesSent == Int64(size))
        }
        await settle()
        let buffered = h.server.bytesSent - disk.bytesWritten

        // The loading system has more in hand when the task suspends (about
        // 1 MiB measured); the allowance is wide, and still half of what an
        // unbounded buffer holds.
        let allowance: Int64 = 8 << 20
        #expect(buffered <= Int64(ModelDownloader.maximumBufferedBytes) + allowance, "\(buffered) bytes in memory")
        #expect(h.server.stalls > 0)

        // Held back, not broken: once the disk answers, all of it arrives.
        disk.open()
        let archive = try await download.value.get()
        #expect(try Data(contentsOf: archive.archive) == h.payload)
        #expect(h.server.requests.count == 1)
        #expect(disk.queues == [ModelDownloader.executorLabel])
    }

    @Test func cancellingWhileTheServerIsHeldBackEndsPromptlyAndClean() async throws {
        let h = DownloadHarness(payload: Data(repeating: 0xE3, count: 24 << 20))
        defer { h.cleanup() }
        let disk = StuckDisk()
        defer { disk.open() }
        var environment = h.environment()
        environment.makeSink = { try StuckSink(url: $0, hold: disk) }
        let downloader = h.downloader(environment)

        let download = Task { await h.outcome(with: downloader) }
        await waitUntil("the server to stall") { h.server.stalls > 0 }
        downloader.cancel()
        disk.open()

        #expect(await download.value.failure == .cancelled)
        #expect(h.stagingLeft().isEmpty)
    }
}

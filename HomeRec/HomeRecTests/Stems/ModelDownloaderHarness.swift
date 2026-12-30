//
//  ModelDownloaderHarness.swift
//  HomeRecTests
//
//  One downloader wired to a stub server, a temporary model store, a fake
//  clock, a recorded sleep and an injectable disk and sink, plus a permit for
//  a synthetic archive whose pinned size and SHA-256 are the real ones.
//

import CryptoKit
import Foundation
import os
@testable import HomeRec

/// Deterministic, non-repeating bytes of any length.
nonisolated func syntheticArchive(_ count: Int, seed: UInt8 = 7) -> Data {
    var state = UInt32(seed) &+ 2_463_534_242
    var bytes = [UInt8](repeating: 0, count: count)
    for i in 0..<count {
        state ^= state << 13; state ^= state >> 17; state ^= state << 5
        bytes[i] = UInt8(truncatingIfNeeded: state)
    }
    return Data(bytes)
}

nonisolated func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// A clock that moves forward a fixed step each time the downloader reads it.
nonisolated final class SteppingClock: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: Duration.zero)
    let step: Duration

    init(step: Duration) { self.step = step }

    func tick() -> Duration { value.withLock { $0 += step; return $0 } }
    var current: Duration { value.withLock { $0 } }
}

/// Every wait the downloader asked for, returned at once.
nonisolated final class SleepRecorder: Sendable {
    private let delays = OSAllocatedUnfairLock(initialState: [Duration]())
    var recorded: [Duration] { delays.withLock { $0 } }
    func sleep(_ duration: Duration) async throws {
        delays.withLock { $0.append(duration) }
        try Task.checkCancellation()
    }
}

/// Counts what is asked of an environment's factories.
nonisolated final class CallCounter: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { count.withLock { $0 } }
    func increment() { count.withLock { $0 += 1 } }
}

/// A sink over a real file that can fail at a chosen byte and remembers the
/// most bytes the file ever held.
nonisolated final class SpySink: ModelArchiveSink {
    private let inner: FileHandleArchiveSink
    private let failAt: Int64?
    private let error: any Error
    private let largest: OSAllocatedUnfairLock<Int64>
    private var size: Int64 = 0

    init(url: URL, failAt: Int64?, error: any Error, largest: OSAllocatedUnfairLock<Int64>) throws {
        inner = try FileHandleArchiveSink(creating: url)
        self.failAt = failAt
        self.error = error
        self.largest = largest
    }

    func append(_ data: Data) throws {
        if let failAt, size + Int64(data.count) > failAt { throw error }
        try inner.append(data)
        size += Int64(data.count)
        let now = size
        largest.withLock { $0 = max($0, now) }
    }

    func truncate() throws {
        try inner.truncate()
        size = 0
    }

    func close() throws { try inner.close() }
}

/// Progress as it reached the main actor, with the clock's reading then.
@MainActor
final class ProgressLog {
    private(set) var reports: [ModelDownloadProgress] = []
    private(set) var times: [Duration] = []

    func record(_ progress: ModelDownloadProgress, at time: Duration) {
        reports.append(progress)
        times.append(time)
    }
}

nonisolated struct DownloadHarness: Sendable {
    let server: StubServer
    let temp: TemporaryModelStore
    let payload: Data
    let entry: ModelEntry
    let catalog: ModelCatalog
    let clock = SteppingClock(step: .milliseconds(10))
    let sleeps = SleepRecorder()
    let configurations = CallCounter()
    let largestFile = OSAllocatedUnfairLock(initialState: Int64(0))

    /// - Parameters:
    ///   - payload: the archive the entry pins (size and SHA-256).
    ///   - urlScheme: the pinned URL's scheme; anything but `https` is refused.
    ///   - contract: the entry's contract id.
    ///   - handler: how the stub answers; defaults to serving `payload` whole.
    init(payload: Data = syntheticArchive(1 << 20), urlScheme: String = "https",
         contract: String = ModelFixtures.contract, handler: StubServer.Handler? = nil) {
        self.payload = payload
        let body = payload
        server = StubServer.register(handler ?? { _, _ in .ok(body) })
        temp = TemporaryModelStore()
        var components = URLComponents(url: server.url(), resolvingAgainstBaseURL: false)!
        components.scheme = urlScheme
        entry = ModelFixtures.entry(contract: contract, archiveBytes: Int64(payload.count), sha256: sha256Hex(payload),
                                    url: components.url!.absoluteString)
        catalog = ModelCatalog(entries: [entry])
    }

    var store: ModelStore { temp.store }

    /// What the store issues once the user has acknowledged the entry's terms.
    func permit() throws -> ModelDownloadPermit {
        try store.recordAcknowledgment(of: entry)
        return try store.downloadPermit(for: entry, in: catalog)
    }

    func environment(available: @escaping @Sendable (URL) -> Int64? = { _ in 1 << 50 },
                     sinkFailure: (at: Int64, error: any Error & Sendable)? = nil,
                     diskRecheckInterval: Int64 = 16 << 20,
                     sleep: (@Sendable (Duration) async throws -> Void)? = nil) -> ModelDownloadEnvironment {
        var environment = ModelDownloadEnvironment.live
        let configurations = configurations
        environment.makeConfiguration = {
            configurations.increment()
            let configuration = ModelDownloader.liveConfiguration()
            configuration.protocolClasses = [StubURLProtocol.self]
            return configuration
        }
        let largest = largestFile
        let failAt = sinkFailure?.at
        let failError: any Error = sinkFailure?.error ?? CocoaError(.fileWriteUnknown)
        environment.makeSink = { try SpySink(url: $0, failAt: failAt, error: failError, largest: largest) }
        environment.availableBytes = available
        let sleeps = sleeps
        environment.sleep = sleep ?? { try await sleeps.sleep($0) }
        let clock = clock
        environment.now = { clock.tick() }
        environment.diskRecheckInterval = diskRecheckInterval
        return environment
    }

    func downloader(_ environment: ModelDownloadEnvironment? = nil) -> ModelDownloader {
        ModelDownloader(store: store, environment: environment ?? self.environment())
    }

    /// Downloads with a fresh permit, recording progress.
    @MainActor
    func download(with downloader: ModelDownloader? = nil, log: ProgressLog = ProgressLog())
        async throws(ModelDownloadError) -> DownloadedModelArchive {
        let permit: ModelDownloadPermit
        do { permit = try self.permit() } catch { fatalError("permit: \(error)") }
        let clock = clock
        return try await (downloader ?? self.downloader()).download(permit) { progress in
            log.record(progress, at: clock.current)
        }
    }

    /// The result as a value, for `#expect`.
    @MainActor
    func outcome(with downloader: ModelDownloader? = nil, log: ProgressLog = ProgressLog())
        async -> Result<DownloadedModelArchive, ModelDownloadError> {
        do {
            return .success(try await download(with: downloader, log: log))
        } catch {
            return .failure(error)
        }
    }

    /// Staging directories left in the store.
    func stagingLeft() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.root.path)) ?? []
        return names.filter { $0.hasPrefix(ModelStore.stagingPrefix) || $0.hasSuffix(ModelStore.partialSuffix) }
    }

    func cleanup() {
        server.unregister()
        temp.cleanup()
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}

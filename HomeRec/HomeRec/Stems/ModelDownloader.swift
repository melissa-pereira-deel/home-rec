//
//  ModelDownloader.swift
//  HomeRec
//
//  Downloads one pinned model archive into the model store, hashing it while
//  it streams and trusting nothing the server says about it.
//
//  Consent. The only entry point takes a `ModelDownloadPermit`, which only
//  `ModelStore.downloadPermit(for:in:)` issues, and only for an offered entry
//  whose current terms the user acknowledged. So "nothing downloads before the
//  user presses Download" holds by construction. Constructing a downloader
//  makes no `URLSession`, no request and no file: every session is made inside
//  `download(_:progress:)`, after the disk preflight, and dies with it.
//
//  The request. One HTTPS GET to the entry's pinned URL, plus one per redirect
//  the host answers with (GitHub serves release assets through a 302 to its
//  CDN). The app sets exactly these headers:
//
//      User-Agent: Home Rec/<CFBundleShortVersionString>
//      Accept-Encoding: identity
//      Accept-Language: en
//      Range: bytes=<received>-          a resume only
//      If-Range: "<strong ETag>"         a resume only, when the first reply had one
//
//  `identity` keeps the byte counts, the hash and `Range` all about the same
//  bytes. `Accept-Language` is pinned because the system would otherwise fill
//  it from the user's language list, which says something about the person
//  and differs between Macs; pinned, every Mac on one version sends the same
//  request. The system's networking stack still adds its own fixed defaults
//  (`Accept`, `Host`, connection headers); the app adds no cookie,
//  credential, identifier or other header.
//  The session is ephemeral with cookies, cache and credential storage all
//  off, so nothing from Safari or any other session can ride along and
//  nothing from the host is kept.
//
//  Trust. The pinned size is a hard cap checked before every write, so the
//  file never grows past it; the SHA-256 is computed over exactly the bytes
//  written; `Content-Length` is logged, never used. Only after the size and
//  the hash both match is `archive.aar.partial` renamed to `archive.aar`.
//  Nothing is extracted or compiled here.
//
//  Files. Everything lives in a fresh `.staging-<uuid>` directory inside the
//  store's root, created only once the preflight has passed. Any failure or
//  cancellation deletes that whole directory before `download` returns. A
//  quit mid-transfer leaves it behind, and the store's launch sweep deletes
//  it. There is no resume across launches: CryptoKit's hasher state cannot be
//  saved, and a fresh press of Download keeps consent explicit.
//
//  Threading. Each download runs in its own detached task at utility
//  priority, so the hashing and the file writes never run on the main actor,
//  whatever actor the caller awaits from. The transfer's mutable state (bytes
//  received, the hasher, the file) is local to that task; URLSession's
//  delegate only forwards events into an `AsyncThrowingStream`, so no state is
//  shared between threads and the types are `Sendable` without `@unchecked`.
//
//  Memory. That stream has no limit of its own, so a network faster than the
//  disk would pile the archive up in RAM. `TransferFlow` counts the bytes that
//  have arrived and are not yet written, suspends the task above
//  `maximumBufferedBytes` and resumes it at `resumeBufferedBytes`: the
//  connection's receive window fills and the server waits for the disk.
//

import CryptoKit
import Foundation
import os

// MARK: - Progress, result and failure

/// Bytes received of the archive's pinned size.
nonisolated struct ModelDownloadProgress: Equatable, Sendable {
    let received: Int64
    let total: Int64

    /// The install state this progress is shown as.
    var installState: ModelInstallState { .downloading(received: received, total: total) }
}

/// A downloaded archive whose size and SHA-256 matched its catalog entry.
///
/// The archive sits in a staging directory of the store that the caller now
/// owns: the installer extracts and compiles into the same directory and
/// commits it, or deletes it.
nonisolated struct DownloadedModelArchive: Equatable, Sendable {
    let entry: ModelEntry
    /// `<root>/.staging-<uuid>/`, holding only `archive.aar`.
    let staging: URL
    /// `staging/archive.aar`.
    let archive: URL
}

/// Why a download ended without an archive.
nonisolated enum ModelDownloadError: Error, Equatable, Sendable {
    /// No network, or it went away and did not come back within the retries.
    case offline
    /// The host answered 404 or 410: the asset was taken down.
    case withdrawn
    /// The bytes, or where they came from, cannot be trusted.
    case integrity(Integrity)
    /// The model's volume is too full. `requiredBytes` is the archive plus the
    /// installed model, excluding the reserve kept for the next recording.
    case noSpace(requiredBytes: Int64)
    /// The download was cancelled.
    case cancelled
    case other(Other)

    nonisolated enum Integrity: String, Equatable, Sendable {
        /// The pinned URL is not `https`. No request was made.
        case insecureURL = "insecure"
        /// A redirect pointed somewhere other than `https`.
        case insecureRedirect = "redirect"
        /// More bytes arrived than the pinned size.
        case oversize
        /// The SHA-256 of the complete archive is not the pinned one.
        case hash
        /// A resumed reply's `Content-Range` did not continue where the file ends.
        case contentRange = "range"
    }

    nonisolated enum Other: Equatable, Sendable {
        /// The reply ended cleanly but short of the pinned size.
        case truncated
        case timeout
        /// Any status other than 200, 206 (on a resume), 404 and 410.
        case http(status: Int)
        case tls
        case network
        /// The staging file could not be created, written or renamed.
        case file
    }

    /// What the install state shows, or `nil` for a cancellation, which
    /// returns to `.notInstalled` rather than showing a failure.
    ///
    /// A withdrawn asset has a status of its own: asking again can't bring it
    /// back, so the row says the download isn't available.
    var installFailure: ModelInstallFailure? {
        switch self {
        case .offline: .offline
        case .noSpace(let required): .noSpace(requiredBytes: required)
        case .integrity: .integrity
        case .withdrawn: .downloadNotAvailable
        case .other: .other
        case .cancelled: nil
        }
    }

    /// The `reason=` value of `model.download fail` (and of `retry`).
    /// Every value is in `StemsLogEvent.modelDownload.documentedReasons`.
    var logReason: String {
        switch self {
        case .offline: "offline"
        case .withdrawn: "withdrawn"
        case .integrity(let integrity): integrity.rawValue
        case .noSpace: "space"
        case .cancelled: "cancelled"
        case .other(.truncated): "truncated"
        case .other(.timeout): "timeout"
        case .other(.http): "http"
        case .other(.tls): "tls"
        case .other(.network): "network"
        case .other(.file): "file"
        }
    }
}

// MARK: - Interface

/// What the installer needs from a downloader.
nonisolated protocol ModelDownloading: Sendable {
    /// Downloads and verifies `permit`'s archive.
    ///
    /// `progress` is called on the main actor, at most four times a second
    /// plus once at completion, and never goes backwards (a server that
    /// ignores a resume and restarts from zero holds the reported value until
    /// the new transfer passes it). Returns only once the archive is verified;
    /// throws only once the staging directory is gone.
    ///
    /// Cancelling the calling task, or `cancel()`, ends it promptly with
    /// `.cancelled`.
    func download(_ permit: ModelDownloadPermit,
                  progress: @escaping @MainActor @Sendable (ModelDownloadProgress) -> Void)
        async throws(ModelDownloadError) -> DownloadedModelArchive

    /// Cancels every download in flight, without waiting. Safe from any
    /// thread, at any time, any number of times; for Quit, which must not wait.
    func cancel()
}

// MARK: - Seams

/// Where the archive's bytes are written. Replaceable so a test can fill the
/// disk at a chosen byte.
nonisolated protocol ModelArchiveSink: AnyObject {
    func append(_ data: Data) throws
    /// Back to zero length, for a server that restarts instead of resuming.
    func truncate() throws
    /// Idempotent.
    func close() throws
}

/// The production sink: a plain file handle on a new file.
nonisolated final class FileHandleArchiveSink: ModelArchiveSink {
    private let handle: FileHandle
    private var isClosed = false

    init(creating url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
    }

    func append(_ data: Data) throws { try handle.write(contentsOf: data) }

    func truncate() throws { try handle.truncate(atOffset: 0) }

    func close() throws {
        guard !isClosed else { return }
        isClosed = true
        try handle.close()
    }
}

/// Everything a downloader depends on besides the store, replaceable by tests.
nonisolated struct ModelDownloadEnvironment: Sendable {
    /// A fresh configuration per attempt. Tests take `liveConfiguration()` and
    /// add a stub protocol class, so the production settings are what they test.
    var makeConfiguration: @Sendable () -> URLSessionConfiguration
    var makeSink: @Sendable (URL) throws -> any ModelArchiveSink
    /// Free bytes on the volume holding `url`'s parent, as `DiskSpace.availableBytes(at:)`.
    var availableBytes: @Sendable (URL) -> Int64?
    /// Space every check leaves untouched for the next recording.
    var reserveBytes: Int64
    /// The waits before each in-session resume; their count is the retry limit.
    var retryDelays: [Duration]
    var sleep: @Sendable (Duration) async throws -> Void
    /// A monotonic clock, for the progress rate.
    var now: @Sendable () -> Duration
    /// How often, in bytes received, free space is checked again.
    var diskRecheckInterval: Int64
    var userAgent: String

    static var live: ModelDownloadEnvironment {
        ModelDownloadEnvironment(
            makeConfiguration: { ModelDownloader.liveConfiguration() },
            makeSink: { try FileHandleArchiveSink(creating: $0) },
            availableBytes: { DiskSpace.availableBytes(at: $0) },
            reserveBytes: DiskSpace.stemsReserveBytes,
            retryDelays: [.seconds(1), .seconds(4), .seconds(16)],
            sleep: { try await Task.sleep(for: $0) },
            now: { .seconds(ProcessInfo.processInfo.systemUptime) },
            diskRecheckInterval: 16 << 20,
            userAgent: ModelDownloader.userAgent(bundle: .main)
        )
    }
}

// MARK: - Downloader

/// Downloads pinned model archives into one model store.
nonisolated final class ModelDownloader: ModelDownloading {
    static let partialName = "archive.aar" + ModelStore.partialSuffix
    static let archiveName = "archive.aar"
    /// A connection lost before this much arrived is reported, not retried:
    /// it is far more likely a dead network than a blip worth resuming.
    static let minimumBytesBeforeRetry: Int64 = 1 << 20
    /// At most four progress reports a second.
    static let progressInterval: Duration = .milliseconds(250)
    /// The largest single write, so a large chunk never turns into one long
    /// write while a take may be recording to the same disk.
    static let maximumWriteBytes = 1 << 20
    /// Once this much has arrived and not yet been written, the network is
    /// held back until the disk catches up.
    static let maximumBufferedBytes = 4 << 20
    /// The network is let go again at or below this.
    static let resumeBufferedBytes = 1 << 20
    /// The label of the queue each transfer runs on, so a test can tell it
    /// from the concurrency pool.
    static let executorLabel = "com.mdebritto.HomeRec.stems.download"

    private let store: ModelStore
    private let environment: ModelDownloadEnvironment
    private let inFlight = OSAllocatedUnfairLock<[UUID: Task<Result<DownloadedModelArchive, ModelDownloadError>, Never>]>(initialState: [:])

    /// Stores its arguments. Makes no session, request or file.
    init(store: ModelStore, environment: ModelDownloadEnvironment = .live) {
        self.store = store
        self.environment = environment
    }

    /// The session settings for a model download.
    ///
    /// Foreground and ephemeral, never a background session: a background
    /// session hands the transfer to `nsurlsessiond`, which keeps going after
    /// Quit, and offers only download tasks, which cannot be hashed as they
    /// stream.
    static func liveConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpAdditionalHeaders = nil
        // Offline fails at once instead of waiting silently for a network.
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 1800
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        return configuration
    }

    /// `Home Rec/<CFBundleShortVersionString>`: the app and its version,
    /// nothing about the Mac or the user.
    static func userAgent(bundle: Bundle) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return "Home Rec/\(version)"
    }

    func download(_ permit: ModelDownloadPermit,
                  progress: @escaping @MainActor @Sendable (ModelDownloadProgress) -> Void)
        async throws(ModelDownloadError) -> DownloadedModelArchive {
        let transfer = Transfer(entry: permit.entry, store: store, environment: environment, progress: progress)
        let id = UUID()
        // On a queue of its own: a disk that stops answering blocks the write,
        // which must not take one of the concurrency pool's few threads.
        let executor = TransferExecutor()
        // This call outlives the task, and keeps its executor alive until then.
        defer { withExtendedLifetime(executor) {} }
        let work = Task.detached(executorPreference: executor, priority: .utility) { await transfer.run() }
        inFlight.withLock { $0[id] = work }
        defer { _ = inFlight.withLock { $0.removeValue(forKey: id) } }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        return try result.get()
    }

    func cancel() {
        let tasks = inFlight.withLock { Array($0.values) }
        for task in tasks { task.cancel() }
    }
}

/// Runs one transfer's task on a serial queue. `DispatchQueue` is a
/// `TaskExecutor` itself only from macOS 15.4.
private nonisolated final class TransferExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: ModelDownloader.executorLabel, qos: .utility,
                                      autoreleaseFrequency: .workItem)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

// MARK: - One transfer

/// One download, from preflight to a verified archive. Runs entirely inside
/// its own task; nothing here is shared.
private nonisolated struct Transfer: Sendable {
    let entry: ModelEntry
    let store: ModelStore
    let environment: ModelDownloadEnvironment
    let progress: @MainActor @Sendable (ModelDownloadProgress) -> Void

    /// The archive and the installed model, without the reserve.
    var requiredBytes: Int64 { entry.archiveBytes + entry.installedBytes }

    func run() async -> Result<DownloadedModelArchive, ModelDownloadError> {
        do {
            let (archive, contentLength) = try await preflightAndTransfer()
            let bytes = String(entry.archiveBytes)
            if let contentLength {
                StemsLogEvent.modelDownload.log(token: "done", ["bytes": bytes, "content_length": String(contentLength)])
            } else {
                StemsLogEvent.modelDownload.log(token: "done", ["bytes": bytes])
            }
            return .success(archive)
        } catch {
            let failure = error as? ModelDownloadError ?? .other(.network)
            switch failure {
            case .cancelled:
                StemsLogEvent.modelDownload.log(token: "cancel")
            case .other(.http(let status)):
                StemsLogEvent.modelDownload.log(token: "fail", ["reason": failure.logReason, "status": String(status)])
            default:
                StemsLogEvent.modelDownload.log(token: "fail", ["reason": failure.logReason])
            }
            return .failure(failure)
        }
    }

    /// The verified archive, and the `Content-Length` the last reply declared
    /// (for the log only).
    private func preflightAndTransfer() async throws -> (DownloadedModelArchive, Int64?) {
        guard entry.url.scheme?.lowercased() == "https", entry.url.host() != nil else {
            throw ModelDownloadError.integrity(.insecureURL)
        }
        // The probe URL's parent is the root, which is the volume asked about.
        let probe = store.root.appending(path: ModelStore.stagingPrefix)
        if let available = environment.availableBytes(probe), available - requiredBytes < environment.reserveBytes {
            throw ModelDownloadError.noSpace(requiredBytes: requiredBytes)
        }
        if Task.isCancelled { throw ModelDownloadError.cancelled }

        let staging: URL
        do {
            staging = try store.makeStaging()
        } catch {
            throw fileFailure(error)
        }
        do {
            let (archive, contentLength) = try await transfer(into: staging)
            // A cancel that raced the last byte still wins: the caller asked
            // for nothing, so it is handed nothing.
            if Task.isCancelled { throw ModelDownloadError.cancelled }
            return (DownloadedModelArchive(entry: entry, staging: staging, archive: archive), contentLength)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private func transfer(into staging: URL) async throws -> (URL, Int64?) {
        let partial = staging.appending(path: ModelDownloader.partialName)
        let sink: any ModelArchiveSink
        do {
            sink = try environment.makeSink(partial)
        } catch {
            throw fileFailure(error)
        }
        defer { try? sink.close() }

        var state = TransferState(total: entry.archiveBytes, recheckInterval: environment.diskRecheckInterval)
        var retries = 0
        StemsLogEvent.modelDownload.log(token: "start", ["bytes": String(entry.archiveBytes)])

        while true {
            do {
                try await attempt(state: &state, sink: sink, partial: partial)
                if state.received == entry.archiveBytes { break }
                throw TruncatedReply()
            } catch {
                if Task.isCancelled { throw ModelDownloadError.cancelled }
                let (failure, isTransient) = Self.classify(error)
                guard isTransient,
                      state.received >= ModelDownloader.minimumBytesBeforeRetry,
                      retries < environment.retryDelays.count else { throw failure }
                retries += 1
                StemsLogEvent.modelDownload.log(token: "retry", ["attempt": String(retries), "reason": failure.logReason])
                do {
                    try await environment.sleep(environment.retryDelays[retries - 1])
                } catch {
                    throw ModelDownloadError.cancelled
                }
                if Task.isCancelled { throw ModelDownloadError.cancelled }
            }
        }

        // Size is already exact; now the hash, and only then the rename.
        let digest = state.hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == entry.archiveSHA256 else {
            StemsLogEvent.modelVerify.log(token: "fail", ["reason": "hash"])
            throw ModelDownloadError.integrity(.hash)
        }
        StemsLogEvent.modelVerify.log(token: "ok")
        let archive = staging.appending(path: ModelDownloader.archiveName)
        do {
            try sink.close()
            try FileManager.default.moveItem(at: partial, to: archive)
        } catch {
            throw fileFailure(error)
        }
        return (archive, state.lastContentLength)
    }

    /// One request, read to its end. Returns on a clean finish, however many
    /// bytes it brought; throws on anything else.
    private func attempt(state: inout TransferState, sink: any ModelArchiveSink, partial: URL) async throws {
        var request = URLRequest(url: entry.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        request.setValue(environment.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        let isResume = state.received > 0
        if isResume {
            request.setValue("bytes=\(state.received)-", forHTTPHeaderField: "Range")
            if let etag = state.strongETag { request.setValue(etag, forHTTPHeaderField: "If-Range") }
        }

        let (events, continuation) = AsyncThrowingStream<TransferEvent, any Error>.makeStream()
        let flow = TransferFlow()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        let session = URLSession(configuration: environment.makeConfiguration(),
                                 delegate: TransferDelegate(continuation: continuation, flow: flow),
                                 delegateQueue: queue)
        // Invalidating releases the delegate, which the session holds strongly.
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        task.priority = URLSessionTask.lowPriority
        continuation.onTermination = { _ in task.cancel() }
        task.resume()

        for try await event in events {
            switch event {
            case .insecureRedirect:
                throw ModelDownloadError.integrity(.insecureRedirect)
            case .response(let head):
                try state.accept(head, isResume: isResume, sink: sink)
            case .data(let data):
                try state.append(data, sink: sink, fileFailure: fileFailure) { received in
                    let remaining = entry.archiveBytes - received + entry.installedBytes
                    if let available = environment.availableBytes(partial), available - remaining < environment.reserveBytes {
                        throw ModelDownloadError.noSpace(requiredBytes: requiredBytes)
                    }
                }
                flow.wrote(data.count, of: task)
                if let report = state.throttle.next(received: state.received, now: environment.now()) {
                    await progress(report)
                }
            }
        }
        if Task.isCancelled { throw ModelDownloadError.cancelled }
    }

    private func fileFailure(_ error: any Error) -> ModelDownloadError {
        if let failure = error as? ModelDownloadError { return failure }
        return Self.isOutOfSpace(error) ? .noSpace(requiredBytes: requiredBytes) : .other(.file)
    }

    static func isOutOfSpace(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) || error.code == Int(EDQUOT) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isOutOfSpace(underlying) }
        return false
    }

    /// The failure an error maps to, and whether an in-session resume may be
    /// tried for it.
    static func classify(_ error: any Error) -> (ModelDownloadError, isTransient: Bool) {
        switch error {
        case let failure as ModelDownloadError:
            return (failure, false)
        case is TruncatedReply:
            return (.other(.truncated), true)
        case let error as URLError:
            switch error.code {
            case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .dataNotAllowed, .internationalRoamingOff:
                return (.offline, false)
            case .networkConnectionLost:
                return (.offline, true)
            case .timedOut:
                return (.other(.timeout), true)
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .clientCertificateRejected, .clientCertificateRequired,
                 .appTransportSecurityRequiresSecureConnection:
                return (.other(.tls), false)
            default:
                return (.other(.network), false)
            }
        default:
            return (.other(.network), false)
        }
    }
}

/// A reply that ended cleanly before the pinned size.
private nonisolated struct TruncatedReply: Error {}

/// The mutable state of one transfer, carried across its attempts.
private nonisolated struct TransferState {
    let total: Int64
    var received: Int64 = 0
    var hasher = SHA256()
    var strongETag: String?
    /// What the last reply declared. Logged, never used.
    var lastContentLength: Int64?
    var nextDiskCheck: Int64
    let recheckInterval: Int64
    var throttle: ProgressThrottle

    init(total: Int64, recheckInterval: Int64) {
        self.total = total
        self.recheckInterval = max(1, recheckInterval)
        nextDiskCheck = self.recheckInterval
        throttle = ProgressThrottle(total: total, interval: ModelDownloader.progressInterval)
    }

    /// Decides what a reply's status means for the bytes already on disk.
    mutating func accept(_ head: ResponseHead, isResume: Bool, sink: any ModelArchiveSink) throws {
        lastContentLength = head.contentLength
        switch head.status {
        case 200:
            if received > 0 {
                // The server ignored the range: start over, hasher and file both.
                hasher = SHA256()
                received = 0
                nextDiskCheck = recheckInterval
                do { try sink.truncate() } catch { throw ModelDownloadError.other(.file) }
            }
            strongETag = head.etag.flatMap { $0.hasPrefix("W/") ? nil : $0 }
        case 206:
            guard isResume, let range = head.contentRange.flatMap(ContentRange.init),
                  range.start == received, range.total == nil || range.total == total else {
                throw ModelDownloadError.integrity(.contentRange)
            }
        case 404, 410:
            throw ModelDownloadError.withdrawn
        default:
            throw ModelDownloadError.other(.http(status: head.status))
        }
    }

    /// Caps, hashes and writes one chunk, calling `checkDisk` with the bytes
    /// received so far each time another `recheckInterval` of them is written.
    ///
    /// Inside the chunk, not after it: the loading system joins bytes that
    /// arrive while the reader is busy into one `Data` of any size, so a check
    /// per chunk could come after the disk is already full.
    mutating func append(_ data: Data, sink: any ModelArchiveSink,
                         fileFailure: (any Error) -> ModelDownloadError,
                         checkDisk: (_ received: Int64) throws -> Void) throws {
        // Checked before anything is written, so the file never exceeds the
        // pinned size, whatever the server sends.
        guard Int64(data.count) <= total - received else {
            throw ModelDownloadError.integrity(.oversize)
        }
        var offset = data.startIndex
        while offset < data.endIndex {
            let untilCheck = Int(max(1, min(nextDiskCheck - received, Int64(ModelDownloader.maximumWriteBytes))))
            let end = min(offset + untilCheck, data.endIndex)
            let piece = data[offset..<end]
            do { try sink.append(piece) } catch { throw fileFailure(error) }
            hasher.update(data: piece)
            received += Int64(piece.count)
            offset = end
            if received >= nextDiskCheck {
                nextDiskCheck += recheckInterval
                try checkDisk(received)
            }
        }
    }
}

/// Coalesces progress to at most one report per interval, plus the last one,
/// and never reports less than it already has.
nonisolated struct ProgressThrottle: Sendable {
    let total: Int64
    let interval: Duration
    private var reported: Int64 = -1
    private var lastReport: Duration?

    init(total: Int64, interval: Duration) {
        self.total = total
        self.interval = interval
    }

    mutating func next(received: Int64, now: Duration) -> ModelDownloadProgress? {
        // Only new ground is reported: after a restart from zero the count
        // stays silent until it passes what was already shown.
        guard received > reported else { return nil }
        if received < total, let lastReport, now - lastReport < interval { return nil }
        reported = received
        lastReport = now
        return ModelDownloadProgress(received: received, total: total)
    }
}

/// `Content-Range: bytes <start>-<end>/<total or *>`.
nonisolated struct ContentRange: Equatable, Sendable {
    let start: Int64
    let end: Int64
    let total: Int64?

    init(start: Int64, end: Int64, total: Int64?) {
        self.start = start
        self.end = end
        self.total = total
    }

    init?(_ header: String) {
        let value = header.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = value.dropFirst(6).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let bounds = parts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]), start <= end else { return nil }
        if parts[1] == "*" {
            total = nil
        } else {
            guard let total = Int64(parts[1]), end < total else { return nil }
            self.total = total
        }
        self.start = start
        self.end = end
    }
}

// MARK: - URLSession bridge

/// The parts of a reply the transfer looks at.
private nonisolated struct ResponseHead: Sendable {
    let status: Int
    let contentRange: String?
    let etag: String?
    let contentLength: Int64?
}

private nonisolated enum TransferEvent: Sendable {
    case response(ResponseHead)
    case data(Data)
    case insecureRedirect
}

/// Holds the network back while the disk is behind.
///
/// The task is suspended and resumed inside the lock, so the two can never
/// reach it in the wrong order (a late suspend after its resume would leave the
/// transfer stopped with nothing left to restart it). Neither call waits or
/// calls back.
private nonisolated final class TransferFlow: Sendable {
    private struct State {
        var buffered = 0
        var isHeldBack = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `count` bytes arrived and are waiting to be written.
    func received(_ count: Int, by task: URLSessionTask) {
        state.withLock { state in
            state.buffered += count
            guard !state.isHeldBack, state.buffered >= ModelDownloader.maximumBufferedBytes else { return }
            state.isHeldBack = true
            task.suspend()
        }
    }

    /// `count` of those bytes are on disk.
    func wrote(_ count: Int, of task: URLSessionTask) {
        state.withLock { state in
            state.buffered -= count
            guard state.isHeldBack, state.buffered <= ModelDownloader.resumeBufferedBytes else { return }
            state.isHeldBack = false
            task.resume()
        }
    }
}

/// Forwards one task's callbacks, in order, into a stream. Holds nothing
/// mutable of its own; the session's serial delegate queue keeps the events
/// ordered.
private nonisolated final class TransferDelegate: NSObject, URLSessionDataDelegate, Sendable {
    let continuation: AsyncThrowingStream<TransferEvent, any Error>.Continuation
    let flow: TransferFlow

    init(continuation: AsyncThrowingStream<TransferEvent, any Error>.Continuation, flow: TransferFlow) {
        self.continuation = continuation
        self.flow = flow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        continuation.yield(.response(ResponseHead(
            status: http?.statusCode ?? 0,
            contentRange: http?.value(forHTTPHeaderField: "Content-Range"),
            etag: http?.value(forHTTPHeaderField: "ETag"),
            contentLength: response.expectedContentLength >= 0 ? response.expectedContentLength : nil
        )))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // Counted before it is yielded, so the reader can never count it out first.
        flow.received(data.count, by: dataTask)
        continuation.yield(.data(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard request.url?.scheme?.lowercased() == "https" else {
            continuation.yield(.insecureRedirect)
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }
}

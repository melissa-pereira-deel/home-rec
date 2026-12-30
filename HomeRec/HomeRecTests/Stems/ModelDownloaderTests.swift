//
//  ModelDownloaderTests.swift
//  HomeRecTests
//
//  The model downloader against a stub server: what it sends, what it
//  accepts, and that every way a download can go wrong leaves no file behind
//  and maps to the failure the install row shows. No test reaches the network.
//

import Testing
import Foundation
import os
@testable import HomeRec

@MainActor
struct ModelDownloaderTests {

    // MARK: - Happy path

    @Test func aGoodDownloadVerifiesAndLeavesOnlyTheArchiveInStaging() async throws {
        let h = DownloadHarness()
        defer { h.cleanup() }

        let archive = try await h.download()

        #expect(archive.entry == h.entry)
        #expect(archive.archive == archive.staging.appending(path: "archive.aar"))
        #expect(archive.staging.deletingLastPathComponent().standardizedFileURL == h.store.root.standardizedFileURL)
        #expect(archive.staging.lastPathComponent.hasPrefix(ModelStore.stagingPrefix))
        #expect(try Data(contentsOf: archive.archive) == h.payload)
        #expect(try FileManager.default.contentsOfDirectory(atPath: archive.staging.path) == ["archive.aar"])
        #expect(h.server.requests.count == 1)
    }

    @Test func progressIsMonotonicAtMostFourTimesASecondAndEndsAtTheTotal() async throws {
        let h = DownloadHarness(payload: syntheticArchive(3 << 20))
        defer { h.cleanup() }
        let written = h.largestFile
        let payload = h.payload
        h.server.setHandler { _, _ in
            var reply = StubReply.ok(payload)
            reply.clientWritten = { written.withLock { $0 } }
            return reply
        }
        let log = ProgressLog()

        _ = try await h.download(log: log)

        let total = Int64(h.payload.count)
        #expect(log.reports.last == ModelDownloadProgress(received: total, total: total))
        #expect(log.reports.allSatisfy { $0.total == total })
        #expect(zip(log.reports, log.reports.dropFirst()).allSatisfy { $0.received < $1.received })
        // 48 chunks at 10 ms each: well under one report per chunk.
        #expect(log.reports.count >= 2 && log.reports.count < 10)
        // Every gap but the last (the final report is never held back) is at least 250 ms.
        let gaps = zip(log.times, log.times.dropFirst()).map { $1 - $0 }
        #expect(gaps.dropLast().allSatisfy { $0 >= .milliseconds(250) }, "gaps: \(gaps)")
        #expect(log.reports.last?.installState == .downloading(received: total, total: total))
    }

    // MARK: - The request

    @Test func theRequestIsOneGetToThePinnedURLWithOnlyTheDocumentedHeaders() async throws {
        let h = DownloadHarness()
        defer { h.cleanup() }

        _ = try await h.download()

        let requests = h.server.requests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.url == h.entry.url)
        #expect(request.url?.scheme == "https")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
        // Exactly the set the downloader documents, so a header added (or one
        // the system would fill from the user's settings left unpinned) fails.
        // `Accept-Language` is pinned so every Mac sends the same request.
        let headers = request.allHTTPHeaderFields ?? [:]
        #expect(headers == [
            "User-Agent": ModelDownloader.userAgent(bundle: .main),
            "Accept-Encoding": "identity",
            "Accept-Language": "en",
        ], "headers: \(headers)")
    }

    @Test func theUserAgentNamesOnlyTheAppAndItsVersion() {
        let agent = ModelDownloader.userAgent(bundle: .main)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        #expect(agent == "Home Rec/\(version ?? "0")")
    }

    /// A stub sees requests before the system's HTTP layer adds cookies, so
    /// "no cookie" is proven here, on the settings, rather than on the wire.
    @Test func theSessionIsEphemeralWithNoCookiesCacheOrCredentials() {
        let configuration = ModelDownloader.liveConfiguration()
        #expect(configuration.identifier == nil, "a background session outlives Quit")
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.urlCache == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(configuration.httpAdditionalHeaders == nil)
        #expect(configuration.waitsForConnectivity == false)
        #expect(configuration.timeoutIntervalForRequest == 30)
        #expect(configuration.timeoutIntervalForResource == 1800)
        #expect(configuration.tlsMinimumSupportedProtocolVersion == .TLSv12)
    }

    @Test func aPinnedURLThatIsNotHTTPSIsRefusedWithNoRequestAndNoFile() async throws {
        let h = DownloadHarness(urlScheme: "http")
        defer { h.cleanup() }
        try h.store.recordAcknowledgment(of: h.entry)
        let before = try h.temp.contents()

        let result = await h.outcome()

        #expect(result.failure == .integrity(.insecureURL))
        #expect(h.server.requests.isEmpty)
        #expect(h.configurations.value == 0)
        #expect(try h.temp.contents() == before)
    }

    // MARK: - Redirects

    @Test func anHTTPSRedirectIsFollowedAndCountsAsOneMoreRequest() async throws {
        let payload = syntheticArchive(256 << 10)
        let cdn = StubServer.register { _, _ in .ok(payload) }
        defer { cdn.unregister() }
        let h = DownloadHarness(payload: payload) { _, _ in
            var reply = StubReply()
            reply.redirect = cdn.url("/asset/123")
            return reply
        }
        defer { h.cleanup() }

        let archive = try await h.download()

        #expect(try Data(contentsOf: archive.archive) == payload)
        #expect(h.server.requests.count == 1)
        #expect(cdn.requests.count == 1)
        #expect(cdn.requests.first?.url == cdn.url("/asset/123"))
        #expect(cdn.requests.first?.value(forHTTPHeaderField: "Cookie") == nil)
    }

    @Test func aRedirectToPlainHTTPIsAnIntegrityFailureAndLeavesNothing() async throws {
        let h = DownloadHarness(payload: syntheticArchive(256 << 10)) { _, _ in
            var reply = StubReply()
            reply.redirect = URL(string: "http://downgrade.stub.invalid/asset")!
            return reply
        }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .integrity(.insecureRedirect))
        #expect(result.failure?.installFailure == .integrity)
        #expect(h.stagingLeft().isEmpty)
    }

    // MARK: - Integrity

    @Test func aFlippedByteIsAnIntegrityFailureAndNoArchiveOrPartialRemains() async throws {
        var tampered = syntheticArchive(1 << 20)
        let pinned = tampered
        tampered[654_321] ^= 0x01
        let body = tampered
        let h = DownloadHarness(payload: pinned) { _, _ in .ok(body) }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .integrity(.hash))
        #expect(result.failure?.installFailure == .integrity)
        #expect(h.stagingLeft().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.store.root.appending(path: "archive.aar").path))
        #expect(h.server.requests.count == 1, "a hash mismatch is not retried")
    }

    @Test func oneByteTooManyAbortsAndTheFileNeverExceedsThePinnedSize() async throws {
        let pinned = syntheticArchive(1 << 20)
        let body = pinned + Data([0x42])
        let h = DownloadHarness(payload: pinned) { _, _ in .ok(body) }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .integrity(.oversize))
        #expect(h.largestFile.withLock { $0 } <= Int64(pinned.count))
        #expect(h.stagingLeft().isEmpty)
    }

    @Test func aHugeBodyIsCutOffAtThePinnedSizeWhateverContentLengthSays() async throws {
        let pinned = syntheticArchive(128 << 10)
        let body = syntheticArchive(4 << 20, seed: 9)
        let h = DownloadHarness(payload: pinned) { _, _ in
            var reply = StubReply.ok(body)
            reply.headers["Content-Length"] = String(pinned.count)
            return reply
        }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .integrity(.oversize))
        #expect(h.largestFile.withLock { $0 } <= Int64(pinned.count))
    }

    @Test func aShortReplyUnderOneMegabyteIsARetryableOtherNotIntegrity() async throws {
        let pinned = syntheticArchive(512 << 10)
        let short = pinned.prefix(pinned.count - 1)
        let h = DownloadHarness(payload: pinned) { _, _ in .ok(Data(short)) }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .other(.truncated))
        #expect(result.failure?.installFailure == .other)
        #expect(h.server.requests.count == 1)
        #expect(h.stagingLeft().isEmpty)
    }

    // MARK: - Resume

    /// The first reply drops at 40 %, once those bytes are on disk; the
    /// second must ask for the rest.
    nonisolated private func resumeHarness(second: @escaping @Sendable (URLRequest, Data, Int) -> StubReply,
                                           firstHeaders: [String: String] = ["ETag": "\"v1\""],
                                           firstEnd: URLError.Code? = .networkConnectionLost) -> DownloadHarness {
        let payload = syntheticArchive(3 << 20)
        let cut = payload.count * 4 / 10
        let h = DownloadHarness(payload: payload)
        let written = h.largestFile
        h.server.setHandler { request, index in
            if index == 0 {
                var reply = StubReply.ok(payload, headers: firstHeaders)
                reply.cutAfter = cut
                reply.endError = firstEnd
                reply.holdEndUntil = { written.withLock { $0 } >= Int64(cut) }
                return reply
            }
            return second(request, payload, cut)
        }
        return h
    }

    /// `N` of the request's `Range: bytes=N-`, or 0.
    nonisolated private static func requestedStart(_ request: URLRequest) -> Int {
        guard let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes="), range.hasSuffix("-")
        else { return 0 }
        return Int(range.dropFirst(6).dropLast()) ?? 0
    }

    /// A 206 for exactly what the request asked.
    nonisolated private static func partialContent(_ payload: Data, for request: URLRequest) -> StubReply {
        partialContent(payload, from: requestedStart(request))
    }

    nonisolated private static func partialContent(_ payload: Data, from start: Int) -> StubReply {
        var reply = StubReply.ok(payload.subdata(in: start..<payload.count))
        reply.status = 206
        reply.headers["Content-Range"] = "bytes \(start)-\(payload.count - 1)/\(payload.count)"
        return reply
    }

    @Test func aDroppedConnectionResumesWithRangeAndIfRangeAndA206Completes() async throws {
        let h = resumeHarness { request, payload, _ in Self.partialContent(payload, for: request) }
        defer { h.cleanup() }
        let log = ProgressLog()

        let archive = try await h.download(log: log)

        #expect(try Data(contentsOf: archive.archive) == h.payload)
        let requests = h.server.requests
        #expect(requests.count == 2)
        let cut = h.payload.count * 4 / 10
        #expect(requests[0].value(forHTTPHeaderField: "Range") == nil)
        #expect(requests[1].value(forHTTPHeaderField: "Range") == "bytes=\(cut)-")
        #expect(requests[1].value(forHTTPHeaderField: "If-Range") == "\"v1\"")
        #expect(requests[1].allHTTPHeaderFields == [
            "User-Agent": ModelDownloader.userAgent(bundle: .main),
            "Accept-Encoding": "identity",
            "Accept-Language": "en",
            "Range": "bytes=\(cut)-",
            "If-Range": "\"v1\"",
        ], "a resume adds only Range and If-Range")
        #expect(h.sleeps.recorded == [.seconds(1)])
        #expect(zip(log.reports, log.reports.dropFirst()).allSatisfy { $0.received < $1.received })
    }

    @Test func aWeakETagIsNotSentAsIfRange() async throws {
        let h = resumeHarness(second: { request, payload, _ in Self.partialContent(payload, for: request) },
                              firstHeaders: ["ETag": "W/\"v1\""])
        defer { h.cleanup() }

        _ = try await h.download()

        #expect(h.server.requests[1].value(forHTTPHeaderField: "If-Range") == nil)
        #expect(h.server.requests[1].value(forHTTPHeaderField: "Range") != nil)
    }

    @Test func aServerThatIgnoresRangeAndSends200IsRestartedFromZero() async throws {
        let h = resumeHarness { _, payload, _ in .ok(payload) }
        defer { h.cleanup() }
        let log = ProgressLog()

        let archive = try await h.download(log: log)

        #expect(try Data(contentsOf: archive.archive) == h.payload)
        #expect(h.server.requests.count == 2)
        #expect(h.largestFile.withLock { $0 } == Int64(h.payload.count))
        // Progress holds rather than going back while the restart catches up.
        #expect(zip(log.reports, log.reports.dropFirst()).allSatisfy { $0.received < $1.received })
    }

    /// The bytes written again are as many as the first time, and need the
    /// same checks.
    @Test func aRestartFromZeroStartsTheDiskChecksOverToo() async throws {
        let h = resumeHarness { _, payload, _ in .ok(payload) }
        defer { h.cleanup() }
        let checks = CallCounter()
        let interval: Int64 = 512 << 10

        _ = try await h.download(with: h.downloader(h.environment(available: { _ in
            checks.increment()
            return 1 << 50
        }, diskRecheckInterval: interval)))

        // Before the transfer, twice in the 40 % that arrived first, and at
        // every interval of the whole archive.
        #expect(checks.value == 1 + 2 + h.payload.count / Int(interval))
    }

    @Test func aShortReplyOverOneMegabyteResumes() async throws {
        let h = resumeHarness(second: { request, payload, _ in Self.partialContent(payload, for: request) },
                              firstEnd: nil)
        defer { h.cleanup() }

        let archive = try await h.download()

        #expect(try Data(contentsOf: archive.archive) == h.payload)
        #expect(h.server.requests.count == 2)
    }

    @Test func a206ThatDoesNotContinueWhereTheFileEndsIsAnIntegrityFailure() async throws {
        let h = resumeHarness { request, payload, _ in
            Self.partialContent(payload, from: Self.requestedStart(request) - 1)
        }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .integrity(.contentRange))
        #expect(h.stagingLeft().isEmpty)
    }

    @Test func aTimeoutResumesToo() async throws {
        let h = resumeHarness(second: { request, payload, _ in Self.partialContent(payload, for: request) },
                              firstEnd: .timedOut)
        defer { h.cleanup() }

        _ = try await h.download()

        #expect(h.server.requests.count == 2)
    }

    @Test func threeFailedResumesWithBackoffThenOffline() async throws {
        let h = resumeHarness { request, payload, _ in
            var reply = Self.partialContent(payload, for: request)
            reply.cutAfter = 0
            reply.endError = .networkConnectionLost
            return reply
        }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .offline)
        #expect(h.sleeps.recorded == [.seconds(1), .seconds(4), .seconds(16)])
        #expect(h.server.requests.count == 4)
        #expect(h.stagingLeft().isEmpty)
    }

    @Test func aConnectionLostBeforeOneMegabyteIsOfflineWithoutRetrying() async throws {
        let payload = syntheticArchive(3 << 20)
        let h = DownloadHarness(payload: payload) { _, _ in
            var reply = StubReply.ok(payload)
            reply.cutAfter = (1 << 20) - 1
            reply.endError = .networkConnectionLost
            return reply
        }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .offline)
        #expect(h.sleeps.recorded.isEmpty)
        #expect(h.server.requests.count == 1)
    }

    // MARK: - Resume through a redirect

    /// GitHub's shape: the pinned address only ever answers 302, each time to
    /// another address, because the CDN's are signed and expire. The first
    /// one's connection drops at 40 %, once those bytes are on disk;
    /// `second` answers for the other.
    nonisolated private func redirectedResume(second: @escaping @Sendable (URLRequest, Data) -> StubReply)
        -> (harness: DownloadHarness, dropped: StubServer, resumed: StubServer) {
        let payload = syntheticArchive(3 << 20)
        let cut = payload.count * 4 / 10
        let h = DownloadHarness(payload: payload)
        let written = h.largestFile
        let dropped = StubServer.register { _, _ in
            var reply = StubReply.ok(payload, headers: ["ETag": "\"v1\""])
            reply.cutAfter = cut
            reply.endError = .networkConnectionLost
            reply.holdEndUntil = { written.withLock { $0 } >= Int64(cut) }
            return reply
        }
        let resumed = StubServer.register { request, _ in second(request, payload) }
        h.server.setHandler { _, index in
            var reply = StubReply()
            reply.redirect = index == 0 ? dropped.url("/asset?signature=1") : resumed.url("/asset?signature=2")
            return reply
        }
        return (h, dropped, resumed)
    }

    /// The headers a resume carries, at the pinned address and past it.
    nonisolated private static func resumeHeaders(from start: Int) -> [String: String] {
        ["User-Agent": ModelDownloader.userAgent(bundle: .main), "Accept-Encoding": "identity",
         "Accept-Language": "en", "Range": "bytes=\(start)-", "If-Range": "\"v1\""]
    }

    @Test func aResumeAsksThePinnedAddressAgainAndFollowsItsNewRedirect() async throws {
        let (h, dropped, resumed) = redirectedResume { request, payload in Self.partialContent(payload, for: request) }
        defer { h.cleanup(); dropped.unregister(); resumed.unregister() }
        let cut = h.payload.count * 4 / 10

        let archive = try await h.download()

        #expect(try Data(contentsOf: archive.archive) == h.payload)
        // Twice to the pinned address, and once to each it named: never again
        // to the first of those, whose signature may be over by then.
        #expect(h.server.requests.map(\.url) == [h.entry.url, h.entry.url])
        #expect(dropped.requests.map(\.url) == [dropped.url("/asset?signature=1")])
        #expect(resumed.requests.map(\.url) == [resumed.url("/asset?signature=2")])
        #expect(h.server.requests.last?.allHTTPHeaderFields == Self.resumeHeaders(from: cut))
        #expect(resumed.requests.last?.allHTTPHeaderFields == Self.resumeHeaders(from: cut))
        // Nothing is downloaded twice.
        #expect(dropped.bytesSent == Int64(cut))
        #expect(resumed.bytesSent == Int64(h.payload.count - cut))
        #expect(h.sleeps.recorded == [.seconds(1)])
    }

    @Test func aRedirectedServerThatSends200InsteadIsRestartedFromZero() async throws {
        let (h, dropped, resumed) = redirectedResume { _, payload in .ok(payload, headers: ["ETag": "\"v2\""]) }
        defer { h.cleanup(); dropped.unregister(); resumed.unregister() }
        let log = ProgressLog()

        let archive = try await h.download(log: log)

        #expect(try Data(contentsOf: archive.archive) == h.payload)
        #expect(try FileManager.default.contentsOfDirectory(atPath: archive.staging.path) == [ModelDownloader.archiveName])
        #expect(h.server.requests.count == 2)
        #expect(resumed.requests.map { $0.value(forHTTPHeaderField: "Range") } == ["bytes=\(h.payload.count * 4 / 10)-"])
        // All of it once more, over the bytes of the first try, not after them.
        #expect(resumed.bytesSent == Int64(h.payload.count))
        #expect(h.largestFile.withLock { $0 } == Int64(h.payload.count))
        #expect(zip(log.reports, log.reports.dropFirst()).allSatisfy { $0.received < $1.received })
    }

    // MARK: - Status and network errors

    @Test(arguments: [404, 410])
    func aWithdrawnAssetMapsToWithdrawnAndIsNotAvailable(status: Int) async throws {
        let h = DownloadHarness(payload: syntheticArchive(1024)) { _, _ in
            var reply = StubReply.ok(Data("Not Found".utf8))
            reply.status = status
            return reply
        }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .withdrawn)
        #expect(result.failure?.installFailure == .downloadNotAvailable)
        #expect(result.failure?.logReason == "withdrawn")
        #expect(h.stagingLeft().isEmpty)
        #expect(h.server.requests.count == 1)
    }

    @Test(arguments: [403, 416, 500, 503, 301])
    func anyOtherStatusIsOther(status: Int) async throws {
        let h = DownloadHarness(payload: syntheticArchive(1024)) { _, _ in
            var reply = StubReply.ok(Data("nope".utf8))
            reply.status = status
            return reply
        }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .other(.http(status: status)))
        #expect(result.failure?.installFailure == .other)
        #expect(h.stagingLeft().isEmpty)
    }

    @Test(arguments: [URLError.Code.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
                      .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff, .networkConnectionLost])
    func noNetworkIsOfflineWithNoRetry(code: URLError.Code) async throws {
        let h = DownloadHarness(payload: syntheticArchive(1024)) { _, _ in
            var reply = StubReply()
            reply.failure = code
            return reply
        }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == .offline)
        #expect(result.failure?.installFailure == .offline)
        #expect(h.sleeps.recorded.isEmpty)
        #expect(h.server.requests.count == 1)
        #expect(h.stagingLeft().isEmpty)
    }

    @Test(arguments: [(URLError.Code.timedOut, ModelDownloadError.other(.timeout)),
                      (.secureConnectionFailed, .other(.tls)),
                      (.serverCertificateUntrusted, .other(.tls)),
                      (.badServerResponse, .other(.network))])
    func otherNetworkErrorsAreOther(code: URLError.Code, expected: ModelDownloadError) async throws {
        let h = DownloadHarness(payload: syntheticArchive(1024)) { _, _ in
            var reply = StubReply()
            reply.failure = code
            return reply
        }
        defer { h.cleanup() }

        let result = await h.outcome()

        #expect(result.failure == expected)
        #expect(result.failure?.installFailure == .other)
    }

    // MARK: - Disk

    @Test func aPreflightOneByteShortRefusesBeforeAnyRequestOrFile() async throws {
        let h = DownloadHarness(payload: syntheticArchive(1024))
        defer { h.cleanup() }
        let need = h.entry.archiveBytes + h.entry.installedBytes
        let reserve = ModelDownloadEnvironment.live.reserveBytes
        let probed = OSAllocatedUnfairLockBox<[URL]>([])
        let downloader = h.downloader(h.environment(available: { url in
            probed.mutate { $0.append(url) }
            return reserve + need - 1
        }))
        try h.store.recordAcknowledgment(of: h.entry)
        let before = try h.temp.contents()

        let result = await h.outcome(with: downloader)

        #expect(result.failure == .noSpace(requiredBytes: need))
        #expect(result.failure?.installFailure == .noSpace(requiredBytes: need))
        #expect(h.server.requests.isEmpty)
        #expect(h.configurations.value == 0)
        #expect(try h.temp.contents() == before, "nothing created")
        #expect(probed.value.map { $0.deletingLastPathComponent().standardizedFileURL } == [h.store.root.standardizedFileURL])
    }

    @Test func aPreflightWithExactlyEnoughSpaceProceeds() async throws {
        let h = DownloadHarness(payload: syntheticArchive(1024))
        defer { h.cleanup() }
        let need = h.entry.archiveBytes + h.entry.installedBytes
        let reserve = ModelDownloadEnvironment.live.reserveBytes
        let downloader = h.downloader(h.environment(available: { _ in reserve + need }))

        _ = try await h.download(with: downloader)

        #expect(h.server.requests.count == 1)
    }

    @Test func spaceIsCheckedAgainMidStreamAndAShortfallDeletesThePartial() async throws {
        // One chunk, as a busy machine delivers it: the check must come
        // inside it, not after the whole archive is on disk.
        let payload = syntheticArchive(1 << 20)
        let h = DownloadHarness(payload: payload) { _, _ in
            var reply = StubReply.ok(payload)
            reply.chunkSize = payload.count
            return reply
        }
        defer { h.cleanup() }
        let calls = CallCounter()
        let downloader = h.downloader(h.environment(available: { _ in
            calls.increment()
            return calls.value == 1 ? 1 << 50 : 0
        }, diskRecheckInterval: 256 << 10))

        let result = await h.outcome(with: downloader)

        #expect(result.failure == .noSpace(requiredBytes: h.entry.archiveBytes + h.entry.installedBytes))
        #expect(calls.value == 2)
        #expect(h.largestFile.withLock { $0 } < Int64(h.payload.count))
        #expect(h.stagingLeft().isEmpty)
    }

    @Test(arguments: [0, 1, 2])
    func aFullDiskMidStreamIsNoSpaceAndDeletesThePartial(errorKind: Int) async throws {
        let h = DownloadHarness()
        defer { h.cleanup() }
        let error: any Error & Sendable = switch errorKind {
        case 0: POSIXError(.ENOSPC)
        case 1: CocoaError(.fileWriteOutOfSpace)
        default: NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                         userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        }
        let downloader = h.downloader(h.environment(sinkFailure: (Int64(h.payload.count / 2), error)))

        let result = await h.outcome(with: downloader)

        #expect(result.failure == .noSpace(requiredBytes: h.entry.archiveBytes + h.entry.installedBytes))
        #expect(h.stagingLeft().isEmpty)
    }

    @Test func anyOtherWriteErrorIsAFileFailure() async throws {
        let h = DownloadHarness()
        defer { h.cleanup() }
        let downloader = h.downloader(h.environment(sinkFailure: (1000, CocoaError(.fileWriteNoPermission))))

        let result = await h.outcome(with: downloader)

        #expect(result.failure == .other(.file))
        #expect(h.stagingLeft().isEmpty)
    }

    // MARK: - Cancellation

    @Test func cancellingTheCallerMidTransferEndsPromptlyWithNoPartial() async throws {
        let payload = syntheticArchive(512 << 10)
        let h = DownloadHarness(payload: payload) { _, _ in
            var reply = StubReply.ok(payload)
            reply.pauseAfter = 128 << 10
            return reply
        }
        defer { h.cleanup() }
        let log = ProgressLog()

        let task = Task { await h.outcome(log: log) }
        await waitUntil("the transfer to reach the pause") { h.server.pauses == 1 && !log.reports.isEmpty }
        task.cancel()
        let result = await task.value

        #expect(result.failure == .cancelled)
        #expect(result.failure?.installFailure == nil)
        #expect(h.stagingLeft().isEmpty)
    }

    @Test func cancelStopsEveryDownloadInFlight() async throws {
        let payload = syntheticArchive(512 << 10)
        let h = DownloadHarness(payload: payload) { _, _ in
            var reply = StubReply.ok(payload)
            reply.pauseAfter = 128 << 10
            return reply
        }
        defer { h.cleanup() }
        let downloader = h.downloader()
        let permit = try h.permit()

        let first = Task { () -> ModelDownloadError? in
            do throws(ModelDownloadError) { _ = try await downloader.download(permit) { _ in }; return nil } catch { return error }
        }
        let second = Task { () -> ModelDownloadError? in
            do throws(ModelDownloadError) { _ = try await downloader.download(permit) { _ in }; return nil } catch { return error }
        }
        await waitUntil("both transfers to pause") { h.server.pauses == 2 }
        downloader.cancel()
        downloader.cancel()

        #expect(await first.value == .cancelled)
        #expect(await second.value == .cancelled)
        #expect(h.stagingLeft().isEmpty)
    }

    @Test func cancellingDuringTheBackoffEndsWithoutWaitingItOut() async throws {
        let h = resumeHarness { request, payload, _ in Self.partialContent(payload, for: request) }
        defer { h.cleanup() }
        let sleeping = CallCounter()
        let downloader = h.downloader(h.environment(sleep: { duration in
            sleeping.increment()
            try await Task.sleep(for: .seconds(3600))
        }))

        let task = Task { await h.outcome(with: downloader) }
        await waitUntil("the backoff to begin") { sleeping.value == 1 }
        task.cancel()
        let result = await task.value

        #expect(result.failure == .cancelled)
        #expect(h.server.requests.count == 1)
        #expect(h.stagingLeft().isEmpty)
    }

    @Test func aCallerAlreadyCancelledMakesNoRequestAndNoFile() async throws {
        let h = DownloadHarness(payload: syntheticArchive(1024))
        defer { h.cleanup() }
        try h.store.recordAcknowledgment(of: h.entry)
        let before = try h.temp.contents()

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await h.outcome()
        }
        let result = await task.value

        #expect(result.failure == .cancelled)
        #expect(h.server.requests.isEmpty)
        #expect(try h.temp.contents() == before)
    }
}

/// A tiny lock box for values a `@Sendable` closure records.
nonisolated final class OSAllocatedUnfairLockBox<Value: Sendable>: Sendable {
    private let lock: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { lock = OSAllocatedUnfairLock(initialState: value) }
    var value: Value { lock.withLock { $0 } }
    func mutate(_ body: @Sendable (inout Value) -> Void) { lock.withLock { body(&$0) } }
}

//
//  ModelDownloaderConsentTests.swift
//  HomeRecTests
//
//  The privacy promise: no request until the user presses Download. Building
//  a downloader, holding the catalog, reading the store, recording the
//  acknowledgment and holding a permit make no request and create no session
//  and no staging; only `download` does, and it makes exactly one request.
//  With the feature dark nothing is built at all.
//
//  Two observers watch. The stub server records every request a downloader's
//  sessions send, and the environment counts every session configuration
//  made, which is the only way a downloader can reach the network. A
//  protocol registered with the URL loading system also watches the test's
//  host, so a request through `URLSession.shared` would be caught too; it
//  answers with an error, so nothing ever leaves the process.
//

import Combine
import Testing
import Foundation
import os
@testable import HomeRec

/// Answers, with an error, any `URLSession.shared` request for a watched host,
/// and counts them.
nonisolated final class SharedSessionWatcher: URLProtocol, @unchecked Sendable {
    // `@unchecked`: test-only; `URLProtocol` is not annotated, and this adds
    // no instance state.
    private static let watched = OSAllocatedUnfairLock(initialState: [String: Int]())

    static func watch(_ host: String) { watched.withLock { $0[host] = 0 } }
    static func unwatch(_ host: String) { _ = watched.withLock { $0.removeValue(forKey: host) } }
    static func count(_ host: String) -> Int { watched.withLock { $0[host] ?? 0 } }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host() else { return false }
        return watched.withLock { watched in
            guard watched[host] != nil else { return false }
            watched[host, default: 0] += 1
            return true
        }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
    }

    override func stopLoading() {}
}

@MainActor
@Suite(.serialized)
struct ModelDownloaderConsentTests {

    @Test func theWatcherCatchesASharedSessionRequest() async {
        // The watcher would see a regression that used the shared session.
        let host = "\(UUID().uuidString.lowercased()).watch.invalid"
        URLProtocol.registerClass(SharedSessionWatcher.self)
        SharedSessionWatcher.watch(host)
        defer {
            SharedSessionWatcher.unwatch(host)
            URLProtocol.unregisterClass(SharedSessionWatcher.self)
        }

        _ = try? await URLSession.shared.data(from: URL(string: "https://\(host)/x")!)

        #expect(SharedSessionWatcher.count(host) >= 1)
    }

    @Test func nothingBeforeDownloadMakesARequestASessionOrAFile() async throws {
        let h = DownloadHarness(payload: syntheticArchive(64 << 10))
        defer { h.cleanup() }
        URLProtocol.registerClass(SharedSessionWatcher.self)
        SharedSessionWatcher.watch(h.server.host)
        defer {
            SharedSessionWatcher.unwatch(h.server.host)
            URLProtocol.unregisterClass(SharedSessionWatcher.self)
        }

        // Launch-time and Settings-time work, in the order the app would do it.
        let downloader = h.downloader()
        let live = ModelDownloader(store: h.store)
        _ = ModelCatalog.shipped.bundledDownloadBytes
        _ = h.catalog.bundledDownloadBytes
        _ = h.catalog.launchState(installed: try h.store.installedModels(in: h.catalog).first)
        try h.store.performLaunchMaintenance(revoked: h.catalog.revokedModelIDs)
        _ = h.store.mustAskForAcknowledgment(of: h.entry)
        // The user acknowledges the terms; the installer takes a permit and
        // still has not called `download`.
        let permit = try h.permit()
        _ = ModelInstallSource.download(permit)
        await settle()

        #expect(h.server.requests.isEmpty)
        #expect(h.configurations.value == 0)
        #expect(SharedSessionWatcher.count(h.server.host) == 0)
        #expect(h.stagingLeft().isEmpty)
        withExtendedLifetime(live) {}

        // Pressing Download: exactly one request.
        _ = try await downloader.download(permit) { _ in }

        #expect(h.server.requests.count == 1)
        #expect(h.configurations.value == 1)
        #expect(SharedSessionWatcher.count(h.server.host) == 0)
    }

    @Test func withoutAcknowledgedTermsNoPermitAndSoNoDownloadExists() throws {
        let h = DownloadHarness(payload: syntheticArchive(1024))
        defer { h.cleanup() }

        #expect(throws: ModelDownloadRefusal.termsNotAcknowledged) {
            try h.store.downloadPermit(for: h.entry, in: h.catalog)
        }
        #expect(h.server.requests.isEmpty)
    }

    @Test("Download gets the model whose terms were on show, and no other")
    func downloadsOnlyWhatWasShown() async throws {
        let h = DownloadHarness(payload: syntheticArchive(1024))
        defer { h.cleanup() }
        let models = ModelManager(store: h.store, catalog: h.catalog, downloader: h.downloader(),
                                  notificationCenter: NotificationCenter(), wantsModel: false, clock: ManualPollClock())
        models.bind(downloadGate: Just(true).eraseToAnyPublisher(), isQuitting: { false })
        models.start()
        await waitUntil("the store to be read") { models.isStateKnown }
        let changedTerms = ModelFixtures.entry(archiveBytes: h.entry.archiveBytes, sha256: h.entry.archiveSHA256,
                                               termsHash: "terms-2", url: h.entry.url.absoluteString)
        #expect(changedTerms.reference == h.entry.reference)

        // Neither starts, and neither is written down as agreed to.
        for refused in [ModelFixtures.entry(id: "another", url: h.entry.url.absoluteString), changedTerms] {
            models.startDownload(refused)
            #expect(models.state == .notInstalled)
        }
        await settle()
        #expect(h.server.requests.isEmpty)
        #expect(h.store.acknowledgment(for: h.entry.id) == nil && h.store.acknowledgment(for: "another") == nil)

        models.startDownload(h.entry)
        await waitUntil("the request") { h.server.requests.count == 1 }
        #expect(h.store.acknowledgment(for: h.entry.id)?.termsHash == h.entry.licence.termsHash)
        models.cancel()

        // Agreed to, and the app is updated: the new terms were never on show.
        #expect(throws: ModelDownloadRefusal.termsNotAcknowledged) {
            try h.store.downloadPermit(for: changedTerms, in: ModelCatalog(entries: [changedTerms]))
        }
    }

    @Test func theShippedCatalogOffersNothingSoNothingCanBeDownloaded() throws {
        let h = DownloadHarness(payload: syntheticArchive(1024))
        defer { h.cleanup() }
        try h.store.recordAcknowledgment(of: h.entry)

        #expect(ModelCatalog.shipped.entries.isEmpty)
        #expect(throws: ModelDownloadRefusal.notOffered) {
            try h.store.downloadPermit(for: h.entry, in: .shipped)
        }
    }

    @Test func theDarkCompositionBuildsNothingThatCouldDownload() throws {
        let appSupport = FileManager.default.temporaryDirectory
            .appending(path: "stems-e2-dark-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupport) }

        let components = StemsComposition.make(isEnabled: StemsFeature.isShipping,
                                               applicationSupportDirectory: appSupport,
                                               fileManager: .default)

        #expect(StemsFeature.isShipping == false)
        #expect(components == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: appSupport.path).isEmpty)
    }
}

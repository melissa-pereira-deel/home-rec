//
//  ModelTermsAcknowledgmentTests.swift
//  HomeRecTests
//
//  The record of which model terms the user acknowledged, and the permit that
//  makes "no download without acknowledged terms" hold by construction: asked
//  once, asked again only when the terms change, and a damaged or newer
//  record never counts as consent and never crashes.
//

import Testing
import Foundation
@testable import HomeRec

struct ModelTermsAcknowledgmentTests {
    private typealias F = ModelFixtures

    // MARK: Asking

    @Test func neverAcknowledgedTermsMustBeAsked() {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        #expect(temp.store.mustAskForAcknowledgment(of: F.entry()))
    }

    @Test func acknowledgedTermsAreRecordedAndNotAskedAgain() throws {
        let temp = TemporaryModelStore(now: { F.fixedDate })
        defer { temp.cleanup() }
        let entry = F.entry(termsHash: "terms-1")

        let recorded = try temp.store.recordAcknowledgment(of: entry)

        #expect(recorded == ModelTermsAcknowledgment(modelID: "htdemucs-4s", version: "1.0.0",
                                                     termsHash: "terms-1", acknowledgedAt: F.fixedDate))
        // A later launch reads it back from disk.
        let relaunched = ModelStore(root: temp.root)
        #expect(relaunched.acknowledgment(for: "htdemucs-4s") == recorded)
        #expect(!relaunched.mustAskForAcknowledgment(of: entry))
    }

    @Test func changedTermsAreAskedAgain() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.recordAcknowledgment(of: F.entry(termsHash: "terms-1"))
        #expect(temp.store.mustAskForAcknowledgment(of: F.entry(termsHash: "terms-2")))
    }

    @Test func aNewVersionUnderTheSameTermsIsNotAskedAgain() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.recordAcknowledgment(of: F.entry(version: "1.0.0", termsHash: "terms-1"))
        #expect(!temp.store.mustAskForAcknowledgment(of: F.entry(version: "1.1.0", termsHash: "terms-1")))
    }

    @Test func acknowledgmentsAreKeptPerModel() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.recordAcknowledgment(of: F.entry(id: "a", termsHash: "terms-a"))
        try temp.store.recordAcknowledgment(of: F.entry(id: "b", termsHash: "terms-b"))
        #expect(!temp.store.mustAskForAcknowledgment(of: F.entry(id: "a", termsHash: "terms-a")))
        #expect(!temp.store.mustAskForAcknowledgment(of: F.entry(id: "b", termsHash: "terms-b")))
        #expect(temp.store.mustAskForAcknowledgment(of: F.entry(id: "c", termsHash: "terms-a")))
    }

    // MARK: A damaged or newer file

    @Test func aCorruptFileReadsAsNothingAcknowledgedAndIsReplacedOnTheNextRecord() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.prepareRoot()
        try Data([0xFF, 0x00, 0x7B]).write(to: acknowledgmentsURL(temp))

        #expect(temp.store.mustAskForAcknowledgment(of: F.entry()))
        try temp.store.recordAcknowledgment(of: F.entry())
        #expect(!temp.store.mustAskForAcknowledgment(of: F.entry()))
    }

    @Test func aFutureSchemaReadsAsNothingAcknowledged() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.recordAcknowledgment(of: F.entry())
        try rewriteFile(temp) { $0["schema"] = 2 }
        #expect(temp.store.mustAskForAcknowledgment(of: F.entry()))
    }

    @Test func aFutureSchemaWithAnUnreadableShapeReadsAsNothingAcknowledged() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.prepareRoot()
        try Data(#"{"schema": 7, "acknowledgments": ["a", "list", "now"]}"#.utf8).write(to: acknowledgmentsURL(temp))
        #expect(temp.store.mustAskForAcknowledgment(of: F.entry()))
    }

    @Test func unknownFieldsAreIgnored() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.recordAcknowledgment(of: F.entry())
        try rewriteFile(temp) { file in
            file["writtenBy"] = "a later build"
            var records = file["acknowledgments"] as? [String: Any] ?? [:]
            var record = records["htdemucs-4s"] as? [String: Any] ?? [:]
            record["region"] = "EU"
            records["htdemucs-4s"] = record
            file["acknowledgments"] = records
        }
        #expect(!temp.store.mustAskForAcknowledgment(of: F.entry()))
    }

    @Test func oneUnreadableOrMisfiledRecordIsDroppedAlone() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.recordAcknowledgment(of: F.entry(id: "good"))
        try temp.store.recordAcknowledgment(of: F.entry(id: "bad"))
        try temp.store.recordAcknowledgment(of: F.entry(id: "misfiled"))
        try rewriteFile(temp) { file in
            var records = file["acknowledgments"] as? [String: Any] ?? [:]
            records["bad"] = ["modelID": "bad"]
            records["misfiled"] = records["good"]
            file["acknowledgments"] = records
        }
        #expect(!temp.store.mustAskForAcknowledgment(of: F.entry(id: "good")))
        #expect(temp.store.mustAskForAcknowledgment(of: F.entry(id: "bad")))
        #expect(temp.store.mustAskForAcknowledgment(of: F.entry(id: "misfiled")))
    }

    // MARK: The download precondition

    @Test func noPermitWithoutAcknowledgedTerms() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let entry = F.entry()
        let catalog = ModelCatalog(entries: [entry])
        #expect(throws: ModelDownloadRefusal.termsNotAcknowledged) {
            try temp.store.downloadPermit(for: entry, in: catalog, supported: F.supported)
        }
    }

    @Test func aPermitAfterAcknowledgmentCarriesTheEntryAndTheTermsSeen() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let entry = F.entry()
        let catalog = ModelCatalog(entries: [entry])
        let acknowledgment = try temp.store.recordAcknowledgment(of: entry)

        let permit = try temp.store.downloadPermit(for: entry, in: catalog, supported: F.supported)

        #expect(permit.entry == entry)
        #expect(permit.acknowledgment == acknowledgment)
        #expect(ModelInstallSource.download(permit).receiptSource == .catalog)
    }

    @Test func noPermitOnceTheTermsHaveChanged() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.recordAcknowledgment(of: F.entry(termsHash: "terms-1"))
        let updated = F.entry(termsHash: "terms-2")
        #expect(throws: ModelDownloadRefusal.termsNotAcknowledged) {
            try temp.store.downloadPermit(for: updated, in: ModelCatalog(entries: [updated]), supported: F.supported)
        }
    }

    @Test func noPermitForARevokedOrUnofferedEntryEvenWhenAcknowledged() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let entry = F.entry()
        try temp.store.recordAcknowledgment(of: entry)

        #expect(throws: ModelDownloadRefusal.revoked) {
            try temp.store.downloadPermit(for: entry, in: ModelCatalog(entries: [entry], revokedModelIDs: [entry.id]),
                                          supported: F.supported)
        }
        #expect(throws: ModelDownloadRefusal.notOffered) {
            try temp.store.downloadPermit(for: entry, in: ModelCatalog(entries: []), supported: F.supported)
        }
        // Same id and version, different pinned digest: not the entry offered.
        let tampered = F.entry(sha256: F.sha("f"))
        #expect(throws: ModelDownloadRefusal.notOffered) {
            try temp.store.downloadPermit(for: tampered, in: ModelCatalog(entries: [entry]), supported: F.supported)
        }
        #expect(throws: ModelDownloadRefusal.notOffered) {
            try temp.store.downloadPermit(for: entry, in: ModelCatalog(entries: [entry]), supported: [])
        }
    }

    // MARK: Helpers

    private func acknowledgmentsURL(_ temp: TemporaryModelStore) -> URL {
        temp.root.appending(path: ModelStore.acknowledgmentsName)
    }

    private func rewriteFile(_ temp: TemporaryModelStore, mutate: (inout [String: Any]) -> Void) throws {
        let url = acknowledgmentsURL(temp)
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        mutate(&object)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }
}

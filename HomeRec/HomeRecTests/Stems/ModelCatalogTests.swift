//
//  ModelCatalogTests.swift
//  HomeRecTests
//
//  The pinned model catalog: what it offers with zero, one or several
//  entries, which entry is the default, how revocation and unsupported
//  contracts remove an offer, and the check that keeps a pinning mistake from
//  shipping.
//

import Testing
import Foundation
@testable import HomeRec

struct ModelCatalogTests {
    private typealias F = ModelFixtures

    // MARK: The shipped catalog

    /// Every pinned entry's contract is one this build can run. Vacuous while
    /// the shipped catalog is empty; `problemsReportAnUnsupportedContract`
    /// proves the same check fails on a bad entry.
    @Test func shippedCatalogIsWellFormed() {
        for entry in ModelCatalog.shipped.entries {
            #expect(ModelContract.supported.contains(entry.contract), "\(entry.reference)")
        }
        #expect(ModelCatalog.shipped.problems() == [])
    }

    @Test func staticAccessorsReadTheShippedCatalog() {
        #expect(ModelCatalog.revokedModelIDs == ModelCatalog.shipped.revokedModelIDs)
        #expect(ModelCatalog.bundledDownloadBytes == ModelCatalog.shipped.bundledDownloadBytes)
        #expect(ModelCatalog.bundledDownloadBytes == ModelCatalog.shipped.recommended()?.archiveBytes)
    }

    @Test func referenceModelContractIsSupported() {
        #expect(ModelContract.supported.contains("cac-stft-htdemucs-v1"))
    }

    // MARK: Problems

    @Test func problemsReportAnUnsupportedContract() {
        let catalog = ModelCatalog(entries: [F.entry(), F.entry(id: "other", contract: "unknown-v9")])
        let problems = catalog.problems(supported: F.supported)
        #expect(problems == ["other@1.0.0: contract unknown-v9 is not supported"])
    }

    @Test func problemsReportEveryMalformedField() {
        let bad = ModelEntry(
            id: "../Escape", version: "1.0.0", contract: F.contract, displayName: "",
            url: URL(string: "http://example.com/a.aar")!, archiveBytes: 0, archiveSHA256: "ABC",
            installedBytes: 0,
            licence: ModelLicence(statement: "", url: URL(string: "http://example.com/t")!, termsHash: ""),
            publisher: "", trainingData: ""
        )
        let catalog = ModelCatalog(entries: [bad, bad], recommendedModelID: "missing")
        let problems = Set(catalog.problems(supported: F.supported))
        let ref = "../Escape@1.0.0"
        #expect(problems == [
            "\(ref): pinned twice",
            "\(ref): id is not a safe directory name",
            "\(ref): URL is not https",
            "\(ref): SHA-256 is not 64 lowercase hex digits",
            "\(ref): archive size is not positive",
            "\(ref): installed size is not positive",
            "\(ref): display name is empty",
            "\(ref): licence statement is empty",
            "\(ref): terms hash is empty",
            "\(ref): licence URL is not https",
            "\(ref): publisher is empty",
            "\(ref): training data is empty",
            "recommended model missing is not pinned",
        ])
    }

    /// The panel adds ", stated by the publisher" to it.
    @Test(arguments: [
        ("MIT license.", "ends in a full stop"),
        ("MIT license, stated by the publisher", "says \"stated by\""),
        ("MIT license, Stated by its maker", "says \"stated by\""),
    ])
    func problemsReportALicenceStatementThatIsNotABareName(statement: String, problem: String) {
        let good = F.entry()
        let entry = ModelEntry(
            id: good.id, version: good.version, contract: good.contract, displayName: good.displayName,
            url: good.url, archiveBytes: good.archiveBytes, archiveSHA256: good.archiveSHA256,
            installedBytes: good.installedBytes,
            licence: ModelLicence(statement: statement, url: good.licence.url, termsHash: good.licence.termsHash),
            publisher: good.publisher, trainingData: good.trainingData
        )
        #expect(ModelCatalog(entries: [entry]).problems(supported: F.supported)
            == ["\(entry.reference): licence statement \(problem)"])
    }

    @Test func wellFormedCatalogOfSeveralHasNoProblems() {
        let catalog = ModelCatalog(
            entries: [F.entry(id: "a"), F.entry(id: "b", sha256: F.sha("b"))], recommendedModelID: "b"
        )
        #expect(catalog.problems(supported: F.supported) == [])
    }

    // MARK: Empty, one, many

    @Test func emptyCatalogOffersNothingAndIsUnavailable() {
        let catalog = ModelCatalog(entries: [])
        #expect(catalog.offerable(supported: F.supported) == [])
        #expect(catalog.recommended(supported: F.supported) == nil)
        #expect(catalog.bundledDownloadBytes == nil)
        #expect(catalog.launchState(installed: nil, supported: F.supported) == .unavailable)
    }

    @Test func singleEntryIsTheDefaultOffer() {
        let entry = F.entry(archiveBytes: 1234)
        let catalog = ModelCatalog(entries: [entry])
        #expect(catalog.recommended(supported: F.supported) == entry)
        #expect(catalog.bundledDownloadBytes == 1234)
        #expect(catalog.launchState(installed: nil, supported: F.supported) == .notInstalled)
    }

    @Test func severalEntriesOfferTheRecommendedOneByDefault() {
        let first = F.entry(id: "first", archiveBytes: 100)
        let second = F.entry(id: "second", archiveBytes: 200)
        let third = F.entry(id: "third", archiveBytes: 300)
        let catalog = ModelCatalog(entries: [first, second, third], recommendedModelID: "second")
        #expect(catalog.offerable(supported: F.supported) == [first, second, third])
        #expect(catalog.recommended(supported: F.supported) == second)
        #expect(catalog.bundledDownloadBytes == 200)
    }

    @Test func withoutARecommendationTheFirstEntryIsTheDefault() {
        let catalog = ModelCatalog(entries: [F.entry(id: "first"), F.entry(id: "second")])
        #expect(catalog.recommended(supported: F.supported)?.id == "first")
    }

    // MARK: Revoked and unsupported

    @Test func revokedEntriesAreNeverOffered() {
        let catalog = ModelCatalog(
            entries: [F.entry(id: "old"), F.entry(id: "new")], revokedModelIDs: ["old"], recommendedModelID: "old"
        )
        #expect(catalog.offerable(supported: F.supported).map(\.id) == ["new"])
        // The recommended model was revoked: the replacement is offered, so
        // existing users are asked to consent to it.
        #expect(catalog.recommended(supported: F.supported)?.id == "new")
        #expect(catalog.entry(id: "old", version: "1.0.0", supported: F.supported) == nil)
    }

    @Test func everyEntryRevokedIsUnavailable() {
        let catalog = ModelCatalog(entries: [F.entry(id: "old")], revokedModelIDs: ["old"])
        #expect(catalog.recommended(supported: F.supported) == nil)
        #expect(catalog.bundledDownloadBytes == nil)
        #expect(catalog.launchState(installed: nil, supported: F.supported) == .unavailable)
    }

    @Test func entriesWithAnUnsupportedContractAreNeverOffered() {
        let catalog = ModelCatalog(entries: [F.entry(id: "future", contract: "next-v2"), F.entry(id: "now")])
        #expect(catalog.offerable(supported: F.supported).map(\.id) == ["now"])
        #expect(ModelCatalog(entries: [F.entry(contract: "next-v2")])
            .launchState(installed: nil, supported: F.supported) == .unavailable)
    }

    // MARK: Launch state

    @Test func aValidInstalledModelIsInstalledEvenWithNothingOffered() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let model = try temp.install(F.receipt(for: F.entry(version: "0.9.0")))
        #expect(ModelCatalog(entries: []).launchState(installed: model, supported: F.supported) == .installed(version: "0.9.0"))
    }
}

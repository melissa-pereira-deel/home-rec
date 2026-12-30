//
//  ShippedModelsTests.swift
//  HomeRecTests
//
//  The app's catalog against the list of what has shipped, and that check itself
//  on made-up lists: the real one is empty until a model has been chosen.
//

import Foundation
import Testing
@testable import HomeRec

struct ShippedModelsTests {
    private typealias F = ModelFixtures

    /// If this fails, the message says what to do. Don't change a line of
    /// `ShippedModels.all` to make it pass, or remove one that a published release has.
    @Test("The app's catalog keeps every promise that a release has made")
    func theAppsCatalog() {
        let problems = ShippedModels.problems(in: .shipped, shipped: ShippedModels.all, supported: ModelContract.supported,
                                              isShipping: StemsFeature.isShipping)
        #expect(problems.isEmpty, "\n\(problems.joined(separator: "\n\n"))")
    }

    // MARK: - Made-up lists

    private static let entry = F.entry(id: "first")
    private static let shipped = [ShippedModel(entry)]

    private func problems(_ entries: [ModelEntry], revoked: Set<String> = [], shipped: [ShippedModel] = shipped,
                          supported: Set<String> = F.supported, isShipping: Bool = true) -> [String] {
        ShippedModels.problems(in: ModelCatalog(entries: entries, revokedModelIDs: revoked),
                               shipped: shipped, supported: supported, isShipping: isShipping)
    }

    @Test("Nothing shipped, or an entry offered as it shipped, is fine")
    func unchanged() {
        #expect(problems([], shipped: []) == [])
        #expect(problems([Self.entry]) == [])
    }

    struct Change: Sendable, CustomTestStringConvertible {
        let what: String
        let entry: ModelEntry
        var testDescription: String { what }
    }

    private nonisolated static func changed(contract: String? = nil, url: String? = nil, bytes: Int64? = nil,
                                            sha256: String? = nil, licence: ModelLicence? = nil) -> ModelEntry {
        ModelEntry(id: entry.id, version: entry.version, contract: contract ?? entry.contract,
                   displayName: entry.displayName, url: url.flatMap(URL.init(string:)) ?? entry.url,
                   archiveBytes: bytes ?? entry.archiveBytes, archiveSHA256: sha256 ?? entry.archiveSHA256,
                   installedBytes: entry.installedBytes, licence: licence ?? entry.licence,
                   publisher: entry.publisher, trainingData: entry.trainingData)
    }

    static let changes: [Change] = {
        let terms = entry.licence
        let elsewhere = URL(string: "https://example.com/other-terms")!
        return [
            Change(what: "contract", entry: changed(contract: "another-v1")),
            Change(what: "terms (statement)",
                   entry: changed(licence: ModelLicence(statement: "Other terms", url: terms.url, termsHash: terms.termsHash))),
            Change(what: "terms (url)",
                   entry: changed(licence: ModelLicence(statement: terms.statement, url: elsewhere, termsHash: terms.termsHash))),
            Change(what: "terms (termsHash)",
                   entry: changed(licence: ModelLicence(statement: terms.statement, url: terms.url, termsHash: "terms-2"))),
            Change(what: "address (url)", entry: changed(url: "https://example.com/moved.aar")),
            Change(what: "size (archiveBytes)", entry: changed(bytes: entry.archiveBytes + 1)),
            Change(what: "hash (archiveSHA256)", entry: changed(sha256: F.sha("b"))),
        ]
    }()

    @Test("A shipped entry that was changed is a problem, named with what changed", arguments: changes)
    func changedEntry(_ change: Change) throws {
        let found = problems([change.entry], supported: F.supported.union(["another-v1"]))
        #expect(found.count == 1)
        #expect(try #require(found.first).hasPrefix("first@1.0.0 has shipped, and its \(change.what) was changed from "))
    }

    @Test("An entry that was removed must be withdrawn")
    func removedEntry() throws {
        let found = problems([])
        #expect(found.count == 1)
        #expect(try #require(found.first).contains("is not withdrawn"))
        #expect(try #require(found.first).contains(#"Add "first" to revokedModelIDs"#))
        #expect(problems([], revoked: ["first"]) == [], "the way to turn Stems back")
    }

    @Test("Only a model that has shipped can be withdrawn, so a mistyped id is a problem", arguments: [false, true])
    func withdrawnButNeverShipped(isShipping: Bool) throws {
        let found = problems([], revoked: ["frist"], shipped: [], isShipping: isShipping)
        #expect(found.count == 1)
        #expect(try #require(found.first).hasPrefix(#""frist" is in revokedModelIDs, but no model with that id is in the list"#))
        #expect(problems([], revoked: ["first", "frist"]).count == 1)
        #expect(problems([], revoked: ["frist"]).count == 2, "and the one that was meant is still not withdrawn")
    }

    @Test("A second entry is a problem, also when it is in the list")
    func secondEntry() throws {
        let second = F.entry(id: "second")
        let found = problems([Self.entry, second], shipped: Self.shipped + [ShippedModel(second)])
        #expect(found.count == 1)
        #expect(try #require(found.first).hasPrefix("The catalog has 2 entries: first@1.0.0, second@1.0.0."))
    }

    @Test("The contract of a shipped model stays one that this build can run, until the model is withdrawn")
    func missingContract() throws {
        let found = problems([Self.entry], supported: ["another-v1"])
        #expect(found.count == 1)
        #expect(try #require(found.first).contains(#"its contract "cac-stft-htdemucs-v1" is not in supportedIDs any more"#))
        #expect(problems([], revoked: ["first"], supported: ["another-v1"]) == [], "it is deleted by its id")
    }

    @Test("A model that is in the catalog alone is a problem, and the message has the line to add")
    func entryNotInTheList() throws {
        let found = problems([Self.entry], shipped: [])
        #expect(found.count == 1)
        #expect(try #require(found.first).hasSuffix("""
            ShippedModel(id: "first", version: "1.0.0", contract: "cac-stft-htdemucs-v1",
                         terms: "License of first", termsAddress: "https://example.com/terms", termsHash: "terms-1",
                         address: "https://example.com/first-1.0.0.aar", bytes: 84123456,
                         sha256: "\(F.sha("a"))"),
            """))
    }

    /// The model would stay on people's disks, and Stems On in their preferences.
    @Test("Once a model has shipped, switching Stems off is a problem, however the catalog looks", arguments: [false, true])
    func switchedOffAfterShipping(isWithdrawn: Bool) throws {
        let found = isWithdrawn ? problems([], revoked: ["first"], isShipping: false)
                                : problems([Self.entry], isShipping: false)
        #expect(found.count == 1)
        let problem = try #require(found.first)
        #expect(problem.hasPrefix("StemsFeature.isShipping is false, but first@1.0.0 is in the list of what has shipped."))
        let never = try #require(problem.range(of: "If no release with it was ever published, remove its line from ShippedModels.all."))
        let once = try #require(problem.range(of: "If one was, even for an hour,"))
        #expect(never.upperBound < once.lowerBound)
        #expect(problem.contains(#"add "first" to revokedModelIDs"#))
        #expect(problem.contains(#""Turning Stems back" in docs/distribution/releasing.md"#))
    }

    @Test("Before the first release Stems is dark, with or without a model in the catalog; after it, all may be withdrawn")
    func allowedStates() {
        #expect(problems([], shipped: [], isShipping: false) == [], "today")
        #expect(problems([Self.entry], shipped: [], isShipping: false) == [], "a model chosen before Stems is switched on")
        #expect(problems([], revoked: ["first"], isShipping: true) == [], "turned back")
    }

    @Test("A model may be replaced by one with an id of its own, and the old one withdrawn")
    func replacedModel() throws {
        let next = F.entry(id: "second")
        #expect(problems([next], revoked: ["first"], shipped: Self.shipped + [ShippedModel(next)]) == [])

        let sameID = F.entry(id: "first", version: "2.0.0")
        let found = problems([sameID], revoked: ["first"], shipped: Self.shipped + [ShippedModel(sameID)])
        #expect(found.count == 1)
        #expect(try #require(found.first).hasPrefix(#""first" is the id of 2 lines"#))
    }
}

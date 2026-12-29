//
//  ShippedModels.swift
//  HomeRecTests
//
//  What released versions of Home Rec have offered for download, and the check
//  that the catalog still honours it.
//
//  Whoever has a model keeps it, and agreed to its terms once. No update asks them
//  again or replaces the file. So an entry that has shipped is a promise: it stays
//  as it was, or its id is withdrawn. The catalog alone can't show that it was
//  changed; this list, kept beside it, can.
//
//  Nobody has to remember the list: with Stems shipping, a model in
//  `ModelCatalog.shipped` that isn't in it fails `ShippedModelsTests`, which prints
//  the line to add. While Stems is dark no release offers a model, so none is due.
//
//  Nor can this list see that a line of its own was taken out, as happens when the
//  commit that switched Stems on is reverted. scripts/check-docs.sh compares it with
//  the last release's when a release is made.
//
//  Two promises about the file's address can't be checked from here. They are in
//  docs/distribution/releasing.md.
//

import Foundation
@testable import HomeRec

/// A model as a released version offered it.
nonisolated struct ShippedModel: Equatable, Sendable {
    let id: String
    let version: String
    let contract: String
    /// The name of the terms, where they can be read, and `ModelLicence.termsHash`.
    let terms: String
    let termsAddress: String
    let termsHash: String
    let address: String
    let bytes: Int64
    let sha256: String

    var reference: String { "\(id)@\(version)" }
}

nonisolated enum ShippedModels {

    /// ONLY EVER ADD A LINE. Never change or remove one after a release has offered
    /// the model, not even when it is withdrawn: people may still have it. A line may
    /// go only if no release with it was ever published.
    static let all: [ShippedModel] = []

    /// What breaks a promise, and what to do about it; empty when all are kept.
    /// - Parameter isShipping: `StemsFeature.isShipping`.
    static func problems(in catalog: ModelCatalog, shipped: [ShippedModel], supported: Set<String>,
                         isShipping: Bool) -> [String] {
        var problems: [String] = []

        for model in shipped {
            let name = model.reference
            let isWithdrawn = catalog.revokedModelIDs.contains(model.id)
            // A withdrawn model is never run again, and deleted by its id alone.
            if !isWithdrawn, !supported.contains(model.contract) {
                problems.append("""
                    \(name) has shipped, but its contract "\(model.contract)" is not in supportedIDs any more. Stems \
                    would turn itself Off for everyone who has the model, and recordings that wait would not be split. \
                    Put the contract back.
                    """)
            }
            guard let entry = catalog.entries.first(where: { $0.reference == name }) else {
                if !isWithdrawn {
                    problems.append("""
                        \(name) has shipped, but it is not in the catalog any more and is not withdrawn. Whoever has \
                        it would keep using it. Add "\(model.id)" to revokedModelIDs, or put the entry back.
                        """)
                }
                continue
            }
            let now = ShippedModel(entry)
            for (what, was, now) in [
                ("contract", model.contract, now.contract),
                ("terms (statement)", model.terms, now.terms),
                ("terms (url)", model.termsAddress, now.termsAddress),
                ("terms (termsHash)", model.termsHash, now.termsHash),
                ("address (url)", model.address, now.address),
                ("size (archiveBytes)", String(model.bytes), String(now.bytes)),
                ("hash (archiveSHA256)", model.sha256, now.sha256),
            ] where was != now {
                problems.append("""
                    \(name) has shipped, and its \(what) was changed from "\(was)" to "\(now)". Whoever has the model \
                    has the old one and is not asked again. Put "\(was)" back in ModelCatalog.swift. For a new file or \
                    new terms, add an entry with a new id in its place, and add "\(model.id)" to revokedModelIDs.
                    """)
            }
        }

        if catalog.entries.count > 1 {
            problems.append("""
                The catalog has \(catalog.entries.count) entries: \(catalog.entries.map(\.reference).joined(separator: ", ")). \
                It may have one: with two models installed, the app would change from one to the other without asking. \
                Keep one entry, and add the id of a shipped one that goes to revokedModelIDs.
                """)
        }

        for (id, models) in Dictionary(grouping: shipped, by: \.id).sorted(by: { $0.key < $1.key }) where models.count > 1 {
            problems.append("""
                "\(id)" is the id of \(models.count) lines in ShippedModels.swift. Models are withdrawn by id, so each \
                file needs an id of its own. Give the new one a new id.
                """)
        }

        for id in catalog.revokedModelIDs.sorted() where !shipped.contains(where: { $0.id == id }) {
            problems.append("""
                "\(id)" is in revokedModelIDs, but no model with that id is in the list of what has shipped. Is it \
                mistyped? Then the model that was meant would stay on people's Macs. Only a shipped model has to be \
                withdrawn.
                """)
        }

        if !isShipping, !shipped.isEmpty {
            let names = shipped.map(\.reference).joined(separator: ", ")
            let ids = Set(shipped.map(\.id)).sorted().map { "\"\($0)\"" }.joined(separator: ", ")
            problems.append("""
                StemsFeature.isShipping is false, but \(names) is in the list of what has shipped. If no release with it \
                was ever published, remove its line from ShippedModels.all. If one was, even for an hour, set isShipping \
                back to true, take the entry out of the catalog and add \(ids) to revokedModelIDs: with Stems switched \
                off the app never deletes the model, and whoever has it keeps it, with Stems still On in their \
                preferences. See "Turning Stems back" in docs/distribution/releasing.md.
                """)
        }

        for entry in catalog.entries where isShipping && !shipped.contains(where: { $0.reference == entry.reference }) {
            problems.append("""
                \(entry.reference) is in the catalog, but not in the list of what has shipped. Add this line to `all` \
                in HomeRecTests/Stems/ShippedModels.swift, below the others, and change none of them:
                \(ShippedModel(entry).line)
                """)
        }
        return problems
    }
}

nonisolated extension ShippedModel {
    init(_ entry: ModelEntry) {
        self.init(id: entry.id, version: entry.version, contract: entry.contract, terms: entry.licence.statement,
                  termsAddress: entry.licence.url.absoluteString, termsHash: entry.licence.termsHash,
                  address: entry.url.absoluteString, bytes: entry.archiveBytes, sha256: entry.archiveSHA256)
    }

    /// The line for `ShippedModels.all`.
    var line: String {
        """
        ShippedModel(id: \(quoted(id)), version: \(quoted(version)), contract: \(quoted(contract)),
                     terms: \(quoted(terms)), termsAddress: \(quoted(termsAddress)), termsHash: \(quoted(termsHash)),
                     address: \(quoted(address)), bytes: \(bytes),
                     sha256: \(quoted(sha256))),
        """
    }

    private func quoted(_ text: String) -> String { "\"\(text)\"" }
}

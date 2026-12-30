//
//  ModelCatalog.swift
//  HomeRec
//
//  The separation models this build can offer for download, compiled in.
//
//  The catalog is pinned in the app rather than fetched: the consent row must
//  show the exact download size before any request is made, and pinning the
//  URL, size and SHA-256 lets the app's own code signature (and Sparkle's
//  signature on the update that carried it) vouch for the model, with no
//  second signing key to keep safe. A model also cannot change without an app
//  release anyway, because the engine's input and output contract is code.
//
//  Everything here is `nonisolated` on the type: the target's default
//  isolation is the main actor, and these are plain values read from the
//  downloader, the installer and the UI alike.
//

import Foundation

// MARK: - Contract registry

/// The model I/O contracts this build's separation engine can drive.
///
/// A contract id names the input and output tensors, their shapes and the
/// framing the engine wraps around them. The engine's validator checks the
/// details against the model's embedded metadata; this set only answers
/// whether an id is one the app knows how to run, so a catalog entry or an
/// installed model naming any other id is never offered or used.
nonisolated enum ModelContract {
    /// The reference model's contract: complex-as-channels STFT framing around
    /// an HTDemucs-shaped network.
    static let cacSTFTHTDemucsV1 = "cac-stft-htdemucs-v1"

    /// Every contract id this build can run: the engine's own list, so the
    /// catalog, the store and the engine's validator cannot disagree.
    static var supported: Set<String> { StemModelContract.supportedIDs }
}

// MARK: - Entries

/// The terms a model is offered under, as shown at the moment of consent.
nonisolated struct ModelLicence: Codable, Equatable, Hashable, Sendable {
    /// The licence's bare name, such as "MIT license": no sentence, no full
    /// stop and no "stated by", which the panel adds itself.
    let statement: String
    /// Where the full terms can be read, opened by the user in the browser.
    let url: URL
    /// A stable identifier for this wording of the terms.
    ///
    /// Recorded with the user's acknowledgment and compared on every later
    /// offer: when the terms change, this changes, and the user is asked again.
    /// It is pinned rather than computed from `statement` so that a typo fix
    /// in the sentence does not re-ask everyone, while a real change in the
    /// terms always does.
    let termsHash: String

    /// An HTTPS scheme alone also accepts addresses like “https:terms”.
    static func canOpen(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host()?.isEmpty == false
    }
}

/// One downloadable model, pinned in the app.
nonisolated struct ModelEntry: Codable, Equatable, Hashable, Sendable {
    /// Stable identifier, also the directory name under the model store.
    let id: String
    /// The model's own version, also a directory name under its id.
    let version: String
    /// One of `ModelContract.supported` for the entry to be offered.
    let contract: String
    /// Name shown to the user.
    let displayName: String
    /// The archive's version-pinned HTTPS URL.
    let url: URL
    /// The archive's exact size, which the consent row shows and the
    /// downloader enforces as a hard cap.
    let archiveBytes: Int64
    /// Lowercase hex SHA-256 of the archive, checked before anything is
    /// extracted.
    let archiveSHA256: String
    /// Space the extracted and compiled model takes, for the disk preflight.
    let installedBytes: Int64
    let licence: ModelLicence
    /// Who made the model, as named on screen.
    let publisher: String
    /// The songs it learned from, as named on screen.
    let trainingData: String

    /// `"<id>@<version>"`, the form logs and support reports use.
    var reference: String { "\(id)@\(version)" }
}

// MARK: - Catalog

/// A set of offerable models plus the ids the app has withdrawn.
///
/// A value rather than a set of statics so tests can inject a catalog with
/// zero, one or several entries; `ModelCatalog.shipped` is the one compiled
/// into the app.
nonisolated struct ModelCatalog: Equatable, Sendable {
    /// Every pinned entry, in display order.
    let entries: [ModelEntry]
    /// Model ids withdrawn from use.
    ///
    /// An installed model with one of these ids is deleted at launch, and an
    /// entry with one of them is never offered. A model fix that must reach
    /// existing users ships by adding the old id here, which forces consent
    /// for its replacement.
    let revokedModelIDs: Set<String>
    /// The entry offered first when several are offerable.
    let recommendedModelID: String?

    init(entries: [ModelEntry], revokedModelIDs: Set<String> = [], recommendedModelID: String? = nil) {
        self.entries = entries
        self.revokedModelIDs = revokedModelIDs
        self.recommendedModelID = recommendedModelID
    }

    /// The catalog this build ships.
    ///
    /// Empty until a model's licence has been decided: with nothing pinned,
    /// the install state is `.unavailable` and no download can be offered.
    ///
    /// Write an entry here in place, in plain values, because the release checks
    /// read this line. Once a release has offered it, never change it: people have
    /// that file. `ShippedModelsTests` keeps the list, and with Stems shipping it
    /// fails until an entry is in it.
    static let shipped = ModelCatalog(entries: [], revokedModelIDs: [], recommendedModelID: nil)

    /// `shipped.revokedModelIDs`.
    static var revokedModelIDs: Set<String> { shipped.revokedModelIDs }

    /// `shipped.bundledDownloadBytes`: the consent size, known with no network.
    static var bundledDownloadBytes: Int64? { shipped.bundledDownloadBytes }

    /// Entries the app can actually offer: not revoked, and with a contract
    /// this build can run. Display order is kept.
    func offerable(supported: Set<String> = ModelContract.supported) -> [ModelEntry] {
        entries.filter { !revokedModelIDs.contains($0.id) && supported.contains($0.contract) }
    }

    /// The default offer: the recommended entry if it is offerable, otherwise
    /// the first offerable entry, otherwise nothing.
    ///
    /// Falling back rather than offering nothing keeps the feature available
    /// when the recommended model is revoked and a replacement is pinned.
    func recommended(supported: Set<String> = ModelContract.supported) -> ModelEntry? {
        let candidates = offerable(supported: supported)
        if let recommendedModelID, let match = candidates.first(where: { $0.id == recommendedModelID }) {
            return match
        }
        return candidates.first
    }

    /// The size the consent row shows for the default offer, or `nil` when
    /// there is nothing to offer.
    var bundledDownloadBytes: Int64? { recommended()?.archiveBytes }

    /// The offerable entry with this id and version, if any.
    func entry(id: String, version: String, supported: Set<String> = ModelContract.supported) -> ModelEntry? {
        offerable(supported: supported).first { $0.id == id && $0.version == version }
    }

    /// The install state before anything is installed or downloaded.
    ///
    /// `installed` is the model the store reports as valid after the launch
    /// sweep (which has already deleted revoked models). A valid installed
    /// model wins even when the catalog no longer offers it: an older
    /// compatible model stays usable, and a locally installed one has no
    /// catalog entry at all. With nothing installed, the state is
    /// `.notInstalled` only if there is something to offer.
    func launchState(installed: InstalledModel?, supported: Set<String> = ModelContract.supported) -> ModelInstallState {
        if let installed { return .installed(version: installed.version) }
        return recommended(supported: supported) == nil ? .unavailable : .notInstalled
    }

    /// Everything wrong with this catalog, as human-readable lines; empty
    /// when it is well formed.
    ///
    /// The shipped catalog is checked by a test, so a pinning mistake fails
    /// CI rather than reaching users as a download that can never verify.
    func problems(supported: Set<String> = ModelContract.supported) -> [String] {
        var problems: [String] = []
        var seen = Set<String>()
        for entry in entries {
            let ref = entry.reference
            if !seen.insert(ref).inserted { problems.append("\(ref): pinned twice") }
            if !ModelStore.isSafePathComponent(entry.id) { problems.append("\(ref): id is not a safe directory name") }
            if !ModelStore.isSafePathComponent(entry.version) { problems.append("\(ref): version is not a safe directory name") }
            if !supported.contains(entry.contract) { problems.append("\(ref): contract \(entry.contract) is not supported") }
            if entry.url.scheme?.lowercased() != "https" { problems.append("\(ref): URL is not https") }
            if !Self.isSHA256Hex(entry.archiveSHA256) { problems.append("\(ref): SHA-256 is not 64 lowercase hex digits") }
            if entry.archiveBytes <= 0 { problems.append("\(ref): archive size is not positive") }
            if entry.installedBytes <= 0 { problems.append("\(ref): installed size is not positive") }
            if entry.displayName.isEmpty { problems.append("\(ref): display name is empty") }
            if entry.licence.statement.isEmpty { problems.append("\(ref): licence statement is empty") }
            if entry.licence.statement.hasSuffix(".") { problems.append("\(ref): licence statement ends in a full stop") }
            if entry.licence.statement.localizedCaseInsensitiveContains("stated by") {
                problems.append("\(ref): licence statement says \"stated by\"")
            }
            if entry.licence.termsHash.isEmpty { problems.append("\(ref): terms hash is empty") }
            if !ModelLicence.canOpen(entry.licence.url) { problems.append("\(ref): licence URL is not https") }
            if entry.publisher.isEmpty { problems.append("\(ref): publisher is empty") }
            if entry.trainingData.isEmpty { problems.append("\(ref): training data is empty") }
        }
        if let recommendedModelID, !entries.contains(where: { $0.id == recommendedModelID }) {
            problems.append("recommended model \(recommendedModelID) is not pinned")
        }
        return problems
    }

    static func isSHA256Hex(_ string: String) -> Bool {
        string.utf8.count == 64 && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

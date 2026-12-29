//
//  ModelStoreTests.swift
//  HomeRecTests
//
//  Where installed models live: nothing on disk until an install begins,
//  backup exclusion, atomic commits, the launch sweep, and which installed
//  models are usable and in what order.
//

import Testing
import Foundation
@testable import HomeRec

struct ModelStoreTests {
    private typealias F = ModelFixtures

    // MARK: Nothing on disk until an install

    @Test func constructingAndQueryingCreatesNothingOnDisk() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let store = temp.store
        let catalog = ModelCatalog(entries: [F.entry()])

        #expect(try store.installedModels(in: catalog, supported: F.supported) == [])
        #expect(try store.installedModels(in: catalog, supported: F.supported).first == nil)
        #expect(store.acknowledgment(for: "htdemucs-4s") == nil)
        #expect(store.mustAskForAcknowledgment(of: F.entry()))
        #expect(throws: ModelDownloadRefusal.termsNotAcknowledged) {
            try store.downloadPermit(for: F.entry(), in: catalog, supported: F.supported)
        }
        try store.performLaunchMaintenance(revoked: ["htdemucs-4s"])
        try store.sweep(revoked: [])
        _ = catalog.launchState(installed: nil, supported: F.supported)

        // Not even the temporary parent: no `Home Rec` folder was made.
        #expect(!FileManager.default.fileExists(atPath: temp.base.path))
    }

    @Test func rootIsModelsUnderThePerBuildAppDataFolder() {
        let base = URL(fileURLWithPath: "/tmp/does-not-exist-\(UUID().uuidString)", isDirectory: true)
        let root = ModelStore.root(inAppDataFolder: base)
        #expect(root.path == base.path + "/Models")
        // The test host is a Debug build, so its models live apart from the installed app's.
        #expect(ModelStore.defaultRoot.path.hasSuffix("/Library/Application Support/Home Rec Debug/Models"))
        #expect(!FileManager.default.fileExists(atPath: base.path))
    }

    // MARK: Backup exclusion

    @Test func preparedRootIsExcludedFromBackup() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.store.prepareRoot()
        #expect(try isExcludedFromBackup(temp.root))
    }

    @Test func launchMaintenanceReExcludesARootThatLostTheFlag() throws {
        // A restore or a migration to a new Mac brings the folder back without
        // the flag, written by another process. It is made here the same way:
        // a folder this process never flagged. Clearing the flag in-process
        // with `setResourceValues` would not model that and would race, since
        // the system repeats every such write a moment later on a background
        // queue: `prepareRoot`'s late write can undo the clear, or the clear's
        // late write can remove the flag the launch just set.
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try FileManager.default.createDirectory(at: temp.root, withIntermediateDirectories: true)
        #expect(try !isExcludedFromBackup(temp.root))

        try temp.store.performLaunchMaintenance(revoked: [])
        #expect(try isExcludedFromBackup(temp.root))
    }

    @Test func stagingCreatesTheRootExcludedFromBackup() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let staging = try temp.store.makeStaging()
        #expect(staging.deletingLastPathComponent().standardizedFileURL == temp.root.standardizedFileURL)
        #expect(staging.lastPathComponent.hasPrefix(".staging-"))
        #expect(try isExcludedFromBackup(temp.root))
    }

    private func isExcludedFromBackup(_ url: URL) throws -> Bool {
        // A fresh URL, so no cached resource value answers for the disk.
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }

    // MARK: Commit

    @Test func commitMovesACompleteStagingIntoPlace() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let receipt = F.receipt(for: F.entry())
        let model = try temp.install(receipt)

        #expect(model.directory.standardizedFileURL == temp.root.appending(path: "htdemucs-4s/1.0.0").standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: model.compiledURL.path))
        #expect(FileManager.default.fileExists(atPath: model.packageURL.path))
        #expect(ModelStore.readReceipt(in: model.directory) == receipt)
        #expect(try temp.contents() == ["htdemucs-4s"])
    }

    @Test func aCommitInterruptedBeforeTheRenameLeavesNoVersionAndOnlySweepableStaging() throws {
        var operations = ModelStoreFileOperations.system
        operations.renamex = { _, _, _ in throw POSIXError(.EIO) }
        let temp = TemporaryModelStore(fileOperations: operations)
        defer { temp.cleanup() }

        #expect(throws: POSIXError.self) { try temp.install(F.receipt(for: F.entry())) }
        #expect(!temp.exists("htdemucs-4s/1.0.0"))
        #expect(try temp.store.installedModels(in: ModelCatalog(entries: [F.entry()]), supported: F.supported) == [])
        let leftovers = try temp.contents().filter { $0.hasPrefix(".staging-") }
        #expect(leftovers.count == 1)

        try temp.store.performLaunchMaintenance(revoked: [])
        #expect(try temp.contents().filter { $0.hasPrefix(".staging-") }.isEmpty)
    }

    @Test func aFailedReplaceRestoresTheVersionItWasReplacing() throws {
        let failNext = FailSwitch()
        var operations = ModelStoreFileOperations.system
        operations.renamex = { _, _, _ in throw POSIXError(.ENOTSUP) }
        operations.move = { from, to in
            if from.lastPathComponent.hasPrefix(".staging-"), failNext.isOn { throw CocoaError(.fileWriteUnknown) }
            try FileManager.default.moveItem(at: from, to: to)
        }
        let temp = TemporaryModelStore(fileOperations: operations)
        defer { temp.cleanup() }
        let original = try temp.install(F.receipt(for: F.entry(), installedAt: F.fixedDate))
        let before = try temp.snapshot(of: original.directory)

        failNext.isOn = true
        #expect(throws: CocoaError.self) {
            try temp.install(F.receipt(for: F.entry(), installedAt: F.fixedDate.addingTimeInterval(60)))
        }
        #expect(try temp.snapshot(of: original.directory) == before)
        #expect(try temp.contents().filter { $0.hasPrefix(".trash-") }.isEmpty)
    }

    @Test func committingTheSameVersionAgainReplacesItAndLeavesNoTrash() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.install(F.receipt(for: F.entry(), source: .localArchive))
        let replacement = F.receipt(for: F.entry(), source: .catalog, installedAt: F.fixedDate.addingTimeInterval(60))
        let model = try temp.install(replacement)
        #expect(ModelStore.readReceipt(in: model.directory) == replacement)
        #expect(try temp.contents() == ["htdemucs-4s"])
    }

    @Test func commitRefusesUnsafeNamesForeignDirectoriesAndIncompleteStaging() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let staging = try temp.store.makeStaging()

        for name in ["..", "../x", "a/b", ".hidden", "Upper", "", String(repeating: "a", count: 65)] {
            let receipt = F.receipt(for: F.entry(id: name))
            #expect(throws: ModelStoreError.unsafeName(name)) { try temp.store.commit(staging: staging, receipt: receipt) }
        }
        let foreign = temp.base.appending(path: ".staging-elsewhere", directoryHint: .isDirectory)
        #expect(throws: ModelStoreError.notAStagingDirectory) {
            try temp.store.commit(staging: foreign, receipt: F.receipt(for: F.entry()))
        }
        #expect(throws: ModelStoreError.missingCompiledModel) {
            try temp.store.commit(staging: staging, receipt: F.receipt(for: F.entry()))
        }
        #expect(!temp.exists("htdemucs-4s"))
    }

    // MARK: Sweep

    @Test func sweepDeletesLeftoversAndRevokedModelsAndNothingElse() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let catalog = ModelCatalog(entries: [F.entry()])
        let kept = try temp.install(F.receipt(for: F.entry()))
        try temp.install(F.receipt(for: F.entry(id: "revoked-model")))
        try temp.store.recordAcknowledgment(of: F.entry())
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: temp.root.appending(path: ".staging-old/inner"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: temp.root.appending(path: ".trash-old"), withIntermediateDirectories: true)
        try Data("half".utf8).write(to: temp.root.appending(path: "archive.aar.partial"))
        let keptBefore = try temp.snapshot(of: kept.directory)
        let acknowledgmentsBefore = try Data(contentsOf: temp.root.appending(path: ModelStore.acknowledgmentsName))

        try temp.store.sweep(revoked: ["revoked-model"])

        #expect(try temp.contents() == ["htdemucs-4s", ModelStore.acknowledgmentsName])
        #expect(try temp.snapshot(of: kept.directory) == keptBefore)
        #expect(try Data(contentsOf: temp.root.appending(path: ModelStore.acknowledgmentsName)) == acknowledgmentsBefore)
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported).first == kept)
    }

    @Test func launchMaintenanceDeletesARevokedInstalledModel() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let old = F.entry(id: "old")
        try temp.install(F.receipt(for: old))
        let catalog = ModelCatalog(entries: [old], revokedModelIDs: ["old"])

        try temp.store.performLaunchMaintenance(revoked: catalog.revokedModelIDs)

        #expect(!temp.exists("old"))
        let active = try temp.store.installedModels(in: catalog, supported: F.supported).first
        #expect(catalog.launchState(installed: active, supported: F.supported) == .unavailable)
    }

    // MARK: Which installed models are usable

    @Test func anExactCatalogMatchIsUsable() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let entry = F.entry()
        let catalog = ModelCatalog(entries: [entry])
        let model = try temp.install(F.receipt(for: entry))
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported).first == model)
        #expect(temp.store.isExactCatalogMatch(model, in: catalog, supported: F.supported))
        #expect(catalog.launchState(installed: model, supported: F.supported) == .installed(version: "1.0.0"))
    }

    @Test func anOlderVersionWithASupportedContractStaysUsable() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let catalog = ModelCatalog(entries: [F.entry(version: "1.0.0")])
        let old = try temp.install(F.receipt(for: F.entry(version: "0.9.0", sha256: F.sha("9"))))
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported).first == old)
        #expect(!temp.store.isExactCatalogMatch(old, in: catalog, supported: F.supported))
    }

    @Test func anUnsupportedContractIsNotUsable() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.install(F.receipt(for: F.entry(contract: "retired-v0")))
        #expect(try temp.store.installedModels(in: ModelCatalog(entries: []), supported: F.supported) == [])
    }

    @Test func aMissingCompiledModelIsNotUsable() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.install(F.receipt(for: F.entry()), compiled: false)
        #expect(try temp.store.installedModels(in: ModelCatalog(entries: [F.entry()]), supported: F.supported) == [])
    }

    @Test func aRevokedIdIsNotUsableEvenBeforeTheSweep() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.install(F.receipt(for: F.entry()))
        let catalog = ModelCatalog(entries: [], revokedModelIDs: ["htdemucs-4s"])
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported) == [])
    }

    @Test func aCorruptFutureOrMisplacedReceiptIsNotUsable() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let catalog = ModelCatalog(entries: [])
        let model = try temp.install(F.receipt(for: F.entry()))
        let receiptURL = model.directory.appending(path: ModelStore.receiptName)

        try Data("{ not json".utf8).write(to: receiptURL)
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported) == [])

        try writeReceiptJSON(at: receiptURL, mutate: { $0["schema"] = 2 })
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported) == [])

        try writeReceiptJSON(at: receiptURL, mutate: { $0["version"] = "2.0.0" })
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported) == [])

        try FileManager.default.removeItem(at: receiptURL)
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported) == [])
    }

    enum Unreadable: String, CaseIterable, Sendable { case store, id, version, receipt }

    /// "Could not read" must never look like "there is no model": the queue
    /// drops its jobs on that.
    @Test(arguments: Unreadable.allCases)
    func aStoreThatCannotBeReadIsNotAnEmptyOne(_ what: Unreadable) throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let catalog = ModelCatalog(entries: [F.entry()])
        let model = try temp.install(F.receipt(for: F.entry()))
        let blocked = switch what {
        case .store: temp.root
        case .id: model.directory.deletingLastPathComponent()
        case .version: model.directory
        case .receipt: model.directory.appending(path: ModelStore.receiptName)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blocked.path) }

        #expect(throws: (any Error).self) { try temp.store.installedModels(in: catalog, supported: F.supported) }
        #expect(!temp.store.isGone(model))

        // One that can be read is found beside it, where it can be looked for.
        if what != .store {
            let other = try temp.install(F.receipt(for: F.entry(id: "other")))
            #expect(try temp.store.installedModels(in: catalog, supported: F.supported).first == other)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blocked.path)
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported).contains(model))
        try FileManager.default.removeItem(at: model.directory)
        #expect(temp.store.isGone(model))
        #expect(try !temp.store.installedModels(in: catalog, supported: F.supported).contains(model))
    }

    @Test func aReceiptWithUnknownFieldsAndSourceStillReads() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let catalog = ModelCatalog(entries: [F.entry()])
        let model = try temp.install(F.receipt(for: F.entry()))
        try writeReceiptJSON(at: model.directory.appending(path: ModelStore.receiptName)) {
            $0["addedInAFutureBuild"] = ["nested": true]
            $0["source"] = "importedFromSomewhereNew"
        }
        let read = try #require(try temp.store.installedModels(in: catalog, supported: F.supported).first)
        #expect(read.receipt.source == .localArchive)
        #expect(!temp.store.isExactCatalogMatch(read, in: catalog, supported: F.supported))
    }

    /// Byte for byte what a build without the facts wrote.
    private static let receiptFromBeforeTheFacts = """
    {
      "archiveSHA256" : "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "compiledOnOSBuild" : "25A100",
      "contract" : "cac-stft-htdemucs-v1",
      "contractMetadata" : {
        "homerec.framing" : "htdemucs",
        "homerec.hop" : "1024",
        "homerec.io" : "cac-stft-htdemucs-v1",
        "homerec.nfft" : "4096",
        "homerec.overlap" : "0.25",
        "homerec.sampleRate" : "44100",
        "homerec.segmentFrames" : "22050",
        "homerec.sources" : "drums,bass,other,vocals"
      },
      "id" : "htdemucs-4s",
      "installedAt" : "2027-01-15T08:00:00Z",
      "recompileCount" : 1,
      "recompiledOnOSBuild" : "25A100",
      "schema" : 1,
      "source" : "catalog",
      "version" : "1.0.0",
      "warmedOnOSBuild" : "25A100"
    }
    """

    @Test func aReceiptFromBeforeTheFactsStillLoadsAndIsKept() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let catalog = ModelCatalog(entries: [F.entry()])
        let installed = try temp.install(F.receipt(for: F.entry()))
        try Data(Self.receiptFromBeforeTheFacts.utf8)
            .write(to: installed.directory.appending(path: ModelStore.receiptName))

        try temp.store.performLaunchMaintenance(revoked: [])
        let model = try #require(try temp.store.installedModels(in: catalog, supported: F.supported).first)

        #expect(model.receipt.schema == 1)
        #expect(temp.store.isExactCatalogMatch(model, in: catalog, supported: F.supported))
        #expect(ReadyStemModel(model) != nil)
        #expect(model.receipt.displayName == nil && model.receipt.publisher == nil && model.receipt.trainingData == nil)
        #expect(model.receipt.termsURL == nil && model.receipt.termsHash == nil)
        // Writing it again adds nothing and loses nothing.
        try temp.store.updateReceipt(of: model) { _ in }
        #expect(try String(contentsOf: model.directory.appending(path: ModelStore.receiptName), encoding: .utf8)
            == Self.receiptFromBeforeTheFacts)
    }

    @Test func receiptKeepsTheFacts() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        var receipt = F.receipt(for: F.entry())
        receipt.publisher = "Maker"
        receipt.displayName = "Model"
        receipt.trainingData = "songs"
        receipt.termsURL = URL(string: "https://example.com/terms")
        receipt.termsHash = "terms-1"
        let model = try temp.install(receipt)
        #expect(ModelStore.readReceipt(in: model.directory) == receipt)
    }

    /// Rewrites the receipt as the default receipt's JSON with `mutate` applied.
    private func writeReceiptJSON(at url: URL, mutate: (inout [String: Any]) -> Void) throws {
        let data = try ModelStore.makeEncoder().encode(F.receipt(for: F.entry()))
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        mutate(&object)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    // MARK: Ordering, local installs, GC

    @Test func theRecommendedExactMatchComesFirstThenCatalogOrderThenNewest() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let a = F.entry(id: "a", sha256: F.sha("a"))
        let b = F.entry(id: "b", sha256: F.sha("b"))
        let c = F.entry(id: "c", sha256: F.sha("c"))
        let catalog = ModelCatalog(entries: [a, b, c], recommendedModelID: "c")
        let day: TimeInterval = 86_400
        try temp.install(F.receipt(for: F.entry(id: "older-local"), source: .localArchive,
                                   installedAt: F.fixedDate.addingTimeInterval(day)))
        try temp.install(F.receipt(for: F.entry(id: "newer-local"), source: .localArchive,
                                   installedAt: F.fixedDate.addingTimeInterval(2 * day)))
        try temp.install(F.receipt(for: b))
        try temp.install(F.receipt(for: a))
        try temp.install(F.receipt(for: c))

        let order = try temp.store.installedModels(in: catalog, supported: F.supported).map(\.id)
        #expect(order == ["c", "a", "b", "newer-local", "older-local"])
    }

    @Test func aLocalInstallIsRecordedAsLocalAndIsNotTheCatalogEntry() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let entry = F.entry()
        let catalog = ModelCatalog(entries: [entry])
        // Same id, version and even digest as the catalog entry, but sideloaded.
        let local = try temp.install(F.receipt(for: entry, source: ModelInstallSource.localArchive(temp.base).receiptSource))

        #expect(local.receipt.source == .localArchive)
        #expect(try temp.store.installedModels(in: catalog, supported: F.supported).first == local)
        #expect(!temp.store.isExactCatalogMatch(local, in: catalog, supported: F.supported))
    }

    @Test func garbageCollectionKeepsOnlyTheNewVersionOfThatId() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.install(F.receipt(for: F.entry(version: "0.8.0")))
        try temp.install(F.receipt(for: F.entry(version: "0.9.0")))
        let other = try temp.install(F.receipt(for: F.entry(id: "other")))
        let kept = try temp.install(F.receipt(for: F.entry(version: "1.0.0")))

        try temp.store.removeOtherVersions(keeping: kept)

        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: temp.root.appending(path: "htdemucs-4s").path)) == ["1.0.0"])
        #expect(FileManager.default.fileExists(atPath: other.compiledURL.path))
    }

    @Test func deletingTheLastVersionRemovesItsIdFolder() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let model = try temp.install(F.receipt(for: F.entry()))
        try temp.store.delete(model)
        #expect(!temp.exists("htdemucs-4s"))
    }
}

/// A flag a `@Sendable` move closure can read after the test flips it.
private final class FailSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isOn: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

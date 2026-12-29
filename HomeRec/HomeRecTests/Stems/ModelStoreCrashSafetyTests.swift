//
//  ModelStoreCrashSafetyTests.swift
//  HomeRecTests
//
//  A commit can die at any step (a crash, a power cut, a force quit) and the
//  next launch must still find a working model: the old one or the new one,
//  never neither. Also: the store only ever deletes its own directories, and
//  its contract list is the engine's.
//

import Testing
import Foundation
@testable import HomeRec

struct ModelStoreCrashSafetyTests {
    private typealias F = ModelFixtures

    private struct SimulatedCrash: Error {}

    private static let oldDate = F.fixedDate
    private static let newDate = F.fixedDate.addingTimeInterval(3_600)

    /// Operations that die at `step`, optionally on a volume without the
    /// atomic rename flags.
    private static func crashing(at step: ModelStore.CommitStep, flagsSupported: Bool) -> ModelStoreFileOperations {
        var operations = ModelStoreFileOperations.system
        if !flagsSupported { operations.renamex = { _, _, _ in throw POSIXError(.ENOTSUP) } }
        operations.checkpoint = { if $0 == step { throw SimulatedCrash() } }
        return operations
    }

    @Test(arguments: [
        (ModelStore.CommitStep.receiptWritten, true),
        (.swapped, true),
        (.committed, true),
        (.receiptWritten, false),
        (.oldVersionMovedAside, false),
        (.committed, false),
    ])
    func aReplaceThatDiesAtAnyStepLeavesAWorkingModelAfterRelaunch(step: ModelStore.CommitStep, flagsSupported: Bool) throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let catalog = ModelCatalog(entries: [F.entry()])
        try temp.install(F.receipt(for: F.entry(), installedAt: Self.oldDate))
        let crashing = ModelStore(root: temp.root, fileOperations: Self.crashing(at: step, flagsSupported: flagsSupported))

        #expect(throws: SimulatedCrash.self) {
            try temp.install(F.receipt(for: F.entry(), installedAt: Self.newDate), using: crashing)
        }
        try temp.relaunched.performLaunchMaintenance(revoked: [])

        let model = try #require(try temp.relaunched.installedModels(in: catalog, supported: F.supported).first)
        #expect([Self.oldDate, Self.newDate].contains(model.receipt.installedAt))
        #expect(FileManager.default.fileExists(atPath: model.compiledURL.path))
        #expect(try temp.contents() == ["htdemucs-4s"])
    }

    /// The one window where only trash holds the model: the sweep must put
    /// it back, not delete it.
    @Test func theSweepRestoresAVersionLeftOnlyInTrash() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.install(F.receipt(for: F.entry(), installedAt: Self.oldDate))
        let crashing = ModelStore(root: temp.root, fileOperations: Self.crashing(at: .oldVersionMovedAside, flagsSupported: false))
        #expect(throws: SimulatedCrash.self) {
            try temp.install(F.receipt(for: F.entry(), installedAt: Self.newDate), using: crashing)
        }
        #expect(!temp.exists("htdemucs-4s/1.0.0"))

        try temp.relaunched.sweep(revoked: [])

        #expect(ModelStore.readReceipt(in: temp.root.appending(path: "htdemucs-4s/1.0.0"))?.installedAt == Self.oldDate)
    }

    @Test func aTrashWhoseVersionIsInPlaceIsDeleted() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        try temp.install(F.receipt(for: F.entry(), installedAt: Self.oldDate))
        let crashing = ModelStore(root: temp.root, fileOperations: Self.crashing(at: .committed, flagsSupported: false))
        #expect(throws: SimulatedCrash.self) {
            try temp.install(F.receipt(for: F.entry(), installedAt: Self.newDate), using: crashing)
        }
        try temp.relaunched.sweep(revoked: [])
        #expect(ModelStore.readReceipt(in: temp.root.appending(path: "htdemucs-4s/1.0.0"))?.installedAt == Self.newDate)
        #expect(try temp.contents() == ["htdemucs-4s"])
    }

    @Test func aFirstInstallUsesAnExclusiveRenameAndAReplaceUsesASwap() throws {
        let calls = Recorder()
        var operations = ModelStoreFileOperations.system
        let system = ModelStoreFileOperations.system
        operations.renamex = { from, to, flags in calls.append(flags); try system.renamex(from, to, flags) }
        operations.move = { _, _ in Issue.record("no plain move when the flags work") }
        let temp = TemporaryModelStore(fileOperations: operations)
        defer { temp.cleanup() }

        try temp.install(F.receipt(for: F.entry(), installedAt: Self.oldDate))
        let replaced = try temp.install(F.receipt(for: F.entry(), installedAt: Self.newDate))

        #expect(calls.values == [UInt32(RENAME_EXCL), UInt32(RENAME_SWAP)])
        #expect(ModelStore.readReceipt(in: replaced.directory)?.installedAt == Self.newDate)
        #expect(try temp.contents() == ["htdemucs-4s"])
    }

    // MARK: Deleting only the store's own directories

    @Test func aModelReachedThroughASymbolicLinkIsNeitherListedNorDeleted() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let catalog = ModelCatalog(entries: [F.entry()])
        let model = try temp.install(F.receipt(for: F.entry()))
        let other = try temp.install(F.receipt(for: F.entry(version: "0.9.0")))

        // Swap the id folder for a link to a folder outside the store that
        // holds a lookalike model.
        let outside = temp.base.appending(path: "outside", directoryHint: .isDirectory)
        let fileManager = FileManager.default
        try fileManager.moveItem(at: temp.root.appending(path: "htdemucs-4s"), to: outside)
        try fileManager.createSymbolicLink(at: temp.root.appending(path: "htdemucs-4s"), withDestinationURL: outside)
        let before = try temp.snapshot(of: outside)

        #expect(try temp.store.installedModels(in: catalog, supported: F.supported) == [])
        #expect(throws: ModelStoreError.notInStore) { try temp.store.delete(model) }
        #expect(throws: ModelStoreError.notInStore) { try temp.store.removeOtherVersions(keeping: other) }
        #expect(try temp.snapshot(of: outside) == before)
    }

    @Test func aVersionFolderThatIsALinkIsNeitherListedNorDeleted() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let catalog = ModelCatalog(entries: [F.entry()])
        let model = try temp.install(F.receipt(for: F.entry()))
        let outside = temp.base.appending(path: "outside-version", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: model.directory, to: outside)
        try FileManager.default.createSymbolicLink(at: model.directory, withDestinationURL: outside)
        let before = try temp.snapshot(of: outside)

        #expect(try temp.store.installedModels(in: catalog, supported: F.supported) == [])
        #expect(throws: ModelStoreError.notInStore) { try temp.store.delete(model) }
        #expect(try temp.snapshot(of: outside) == before)
    }

    @Test func aModelFromAnotherStoreIsNotDeleted() throws {
        let mine = TemporaryModelStore()
        let theirs = TemporaryModelStore()
        defer { mine.cleanup(); theirs.cleanup() }
        let foreign = try theirs.install(F.receipt(for: F.entry()))
        #expect(throws: ModelStoreError.notInStore) { try mine.store.delete(foreign) }
        #expect(throws: ModelStoreError.notInStore) { try mine.store.removeOtherVersions(keeping: foreign) }
        #expect(FileManager.default.fileExists(atPath: foreign.compiledURL.path))
    }

    // MARK: One contract list

    @Test func theSupportedContractsAreTheEnginesOwn() {
        #expect(ModelContract.supported == StemModelContract.supportedIDs)
        #expect(ModelContract.supported.contains(ModelContract.cacSTFTHTDemucsV1))
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [UInt32] = []
    func append(_ value: UInt32) { lock.withLock { stored.append(value) } }
    var values: [UInt32] { lock.withLock { stored } }
}

//
//  ModelInstallPartsTests.swift
//  HomeRecTests
//
//  The pieces of an install that need no Core ML: what each failure shows and
//  logs, the receipt's added facts, and what an installed model must carry to
//  be used.
//

import Foundation
import Testing
@testable import HomeRec

struct ModelInstallPartsTests {
    private typealias F = ModelFixtures

    private static let failures: [(ModelInstallError, ModelInstallFailure?)] = [
        (.cancelled, nil),
        (.missing, nil),
        (.integrity(.hash), .integrity),
        (.integrity(.size), .integrity),
        (.integrity(.archive), .integrity),
        (.integrity(.layout), .integrity),
        (.noSpace(requiredBytes: 7), .noSpace(requiredBytes: 7)),
        (.unusable(.compile), .notWorking),
        (.unusable(.contract), .notWorking),
        (.unusable(.load), .notWorking),
        (.unusable(.predict), .notWorking),
        (.unusable(.nonFinite), .notWorking),
        (.terms, .other),
        (.file, .notWorking),
    ]

    @Test func everyFailureMapsToTheStateTheRowShows() {
        for (error, shown) in Self.failures { #expect(error.installFailure == shown, "\(error)") }
    }

    /// Before the download, and before a developer's archive is copied.
    @Test func withoutAnArchiveNoModelIsToBlame() {
        for (error, shown) in Self.failures {
            #expect(error.installFailureWithoutArchive == (shown == .notWorking ? .other : shown), "\(error)")
        }
    }

    @Test func everyLoggedReasonIsInTheDocumentedVocabulary() {
        let reasons = Self.failures.map(\.0).filter { $0 != .cancelled }.map(\.logReason)
        #expect(Set(reasons) == Set(StemsLogEvent.modelInstall.documentedReasons ?? []))
        for reason in reasons {
            var complaints: [String] = []
            let line = StemsLogEvent.modelInstall.line(token: "fail", ["reason": reason], onInvalid: { complaints.append($0) })
            #expect(line == "model.install fail reason=\(reason)")
            #expect(complaints.isEmpty)
        }
    }

    /// Deleting a user's download is only right on proof that its files are the
    /// problem. Not loading is no proof, and NaN is one only from a model that
    /// has never been warmed.
    @Test func onlyAModelProvedWrongIsCondemnedAndOneThatWillNotLoadIsSetAside() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let failures = Self.failures.map(\.0)

        let fresh = try temp.install(F.receipt(for: F.entry()))
        #expect(failures.filter { $0.condemns(fresh) } == [.unusable(.contract), .unusable(.nonFinite)])
        #expect(failures.filter { $0.setsAside(fresh) } == [.unusable(.compile), .unusable(.load)])

        let proven = try temp.store.updateReceipt(of: fresh) { $0.warmedOnOSBuild = "25A100" }
        #expect(failures.filter { $0.condemns(proven) } == [.unusable(.contract)])
        #expect(failures.filter { $0.setsAside(proven) } == [.unusable(.compile), .unusable(.load), .unusable(.nonFinite)])
    }

    // MARK: - Receipt

    private static let metadata = [
        "homerec.io": "cac-stft-htdemucs-v1", "homerec.sampleRate": "44100", "homerec.segmentFrames": "22050",
        "homerec.nfft": "4096", "homerec.hop": "1024", "homerec.overlap": "0.25",
        "homerec.sources": "drums,bass,other,vocals", "homerec.framing": "htdemucs",
    ]

    private func receipt(_ metadata: [String: String]?) -> ModelReceipt {
        let base = F.receipt(for: F.entry())
        return ModelReceipt(id: base.id, version: base.version, contract: base.contract,
                            archiveSHA256: base.archiveSHA256, source: base.source,
                            compiledOnOSBuild: base.compiledOnOSBuild, installedAt: base.installedAt,
                            contractMetadata: metadata)
    }

    @Test func anInstalledModelIsOnlyReadyWithAContractThatParses() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let ready = try #require(ReadyStemModel(temp.install(receipt(Self.metadata))))
        #expect(ready.contract.geometry.segmentFrames == 22_050)
        #expect(ready.contract.sources == [.drums, .bass, .other, .vocals])

        #expect(try ReadyStemModel(temp.install(receipt(nil))) == nil)
        var broken = Self.metadata
        broken["homerec.hop"] = "1000"
        #expect(try ReadyStemModel(temp.install(receipt(broken))) == nil)
    }

    @Test func theAddedFieldsSurviveTheReceiptsRoundTripAndMayBeAbsent() throws {
        var full = receipt(Self.metadata)
        full.warmedOnOSBuild = "25G83"
        let encoded = try ModelStore.makeEncoder().encode(full)
        #expect(try ModelStore.makeDecoder().decode(ModelReceipt.self, from: encoded) == full)

        var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        json["contractMetadata"] = nil
        json["warmedOnOSBuild"] = nil
        let older = try ModelStore.makeDecoder().decode(ModelReceipt.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(older.contractMetadata == nil && older.warmedOnOSBuild == nil)
        #expect(older.schema == ModelReceipt.currentSchema)
    }

    @Test func recompilesAreCountedPerOSBuildAndAnUncountedOneIsOne() throws {
        var receipt = receipt(Self.metadata)
        #expect(receipt.recompiles(on: "25G83") == 0)
        receipt.recompiledOnOSBuild = "25G83"
        #expect(receipt.recompiles(on: "25G83") == 1, "written before they were counted")
        receipt.countRecompile(on: "25G83")
        #expect(receipt.recompiles(on: "25G83") == 2)
        let decoded = try ModelStore.makeDecoder().decode(ModelReceipt.self, from: ModelStore.makeEncoder().encode(receipt))
        #expect(decoded.recompiles(on: "25G83") == 2)
        #expect(receipt.recompiles(on: "26B200") == 0, "a new macOS is a new chance")
        receipt.countRecompile(on: "26B200")
        #expect(receipt.recompiles(on: "26B200") == 1)
    }

    @Test func updatingAReceiptStartsFromTheOneOnDisk() throws {
        let temp = TemporaryModelStore()
        defer { temp.cleanup() }
        let stale = try temp.install(receipt(Self.metadata))
        try temp.store.updateReceipt(of: stale) { $0.recompiledOnOSBuild = "25G83" }

        let updated = try temp.store.updateReceipt(of: stale) { $0.warmedOnOSBuild = "25G83" }

        #expect(updated.receipt.recompiledOnOSBuild == "25G83", "the earlier change was lost")
        #expect(ModelStore.readReceipt(in: stale.directory) == updated.receipt)
        #expect(updated.directory == stale.directory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: stale.directory.path).count == 3)
    }

    @Test func aReceiptOutsideTheStoreIsNotWritten() throws {
        let mine = TemporaryModelStore()
        let theirs = TemporaryModelStore()
        defer { mine.cleanup(); theirs.cleanup() }
        let foreign = try theirs.install(receipt(Self.metadata))
        #expect(throws: ModelStoreError.notInStore) {
            try mine.store.updateReceipt(of: foreign) { $0.warmedOnOSBuild = "x" }
        }
        #expect(ModelStore.readReceipt(in: foreign.directory) == foreign.receipt)
    }
}

//
//  ModelManagerInstallTests.swift
//  HomeRecTests
//
//  An install end to end: a stand-in archive through the real downloader,
//  extractor, Core ML compiler and store, and every way it can fail. Each
//  failure must leave no model, no staging and nothing outside the store, and
//  show the state the Settings row expects.
//

import Combine
import CoreML
import CoreML
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct ModelManagerInstallTests {

    // MARK: - Success

    @Test func aDownloadedModelIsInstalledWarmedAndReady() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let log = StateLog(rig.manager)

        await rig.install()

        #expect(log.phases == ["notInstalled", "downloading", "preparing", "installed"])
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.manager.lastInstallFailure == nil)
        // Only what belongs there, and nothing left of the work.
        #expect(rig.names("\(rig.entry.id)/1.0.0") == ["model.mlpackage", "model.mlmodelc", "receipt.json"])
        #expect(rig.names() == [rig.entry.id, ModelStore.acknowledgmentsName])
        let receipt = try #require(rig.receipt())
        #expect(receipt.source == .catalog)
        #expect(receipt.archiveSHA256 == rig.entry.archiveSHA256)
        #expect(receipt.compiledOnOSBuild == "25A100")
        #expect(receipt.warmedOnOSBuild == "25A100")
        #expect(rig.store.acknowledgment(for: rig.entry.id)?.termsHash == rig.entry.licence.termsHash)
        #expect(rig.harness.server.requests.count == 1)

        // What g4 needs to build an engine.
        let ready = try #require(rig.manager.readyModel)
        #expect(ready.reference == "htdemucs-4s@1.0.0")
        #expect(ready.modelID == SeparationModelID(id: "htdemucs-4s", version: "1.0.0"))
        #expect(ready.compiledURL == rig.versionDirectory.appending(path: "model.mlmodelc", directoryHint: .isDirectory))
        #expect(try await ready.contract == EngineFixtures.contract("identity"))
        #expect(rig.manager.modelReference == ready.reference)
    }

    /// Core ML's specialised copy follows the path: a load anywhere else is
    /// paid for twice.
    @Test func theModelIsOnlyEverLoadedAtItsInstalledPath() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        #expect(rig.spy.loads.map(\.url.path) == [rig.manager.readyModel?.compiledURL.path])
    }

    @Test func theInstalledModelDrivesTheRealEngine() async throws {
        let rig = try ModelInstallRig("gains")
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        let engine = try CoreMLSeparationEngine(model: ready.modelID, contract: ready.contract,
                                                loadModel: rig.manager.loader(for: ready))
        let directory = try StemFixtures.makeTemporaryDirectory("e3-engine")
        defer { try? FileManager.default.removeItem(at: directory) }
        let mix = try await EngineFixtures.writeMix(.wav, sampleRate: 48_000, frames: 48_000, in: directory,
                                              signal: EngineFixtures.musicLike(sampleRate: 48_000, frames: 48_000))
        let request = try EngineFixtures.request(for: mix)

        let result = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request)

        #expect(result.frames == 48_000)
        #expect(rig.spy.loadCount == 2, "the warm-up and the run")
    }

    @Test func nothingIsRequestedBeforeDownloadIsPressed() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.launch()
        await rig.manager.refresh()
        rig.manager.cancel()
        _ = (rig.manager.offeredEntry, rig.manager.modelReference, rig.manager.readyModel)
        await settle()
        #expect(rig.harness.server.requests.isEmpty)
        #expect(rig.harness.configurations.value == 0)
        // Nothing on disk either: the store is first created by a download.
        #expect(rig.names() == nil)
    }

    // MARK: - Failure

    @Test(arguments: [
        ("corrupt", ModelInstallFailure.notWorking, 1, 0),   // Core ML refuses to compile it
        ("shapeMismatch", .notWorking, 1, 0),                 // compiles, breaks the contract
        ("nan", .notWorking, 1, 1),                           // meets it, and returns NaN
        ("traversal", .integrity, 0, 0),                      // writes outside its folder
    ])
    func aBadModelIsNotInstalled(standIn: String, failure: ModelInstallFailure, compiles: Int, loads: Int) async throws {
        let rig = try ModelInstallRig(standIn)
        defer { rig.cleanup() }
        let log = StateLog(rig.manager)

        await rig.install()

        #expect(rig.manager.state == .failed(failure))
        #expect(rig.manager.lastInstallFailure == failure)
        #expect(log.phases == ["notInstalled", "downloading", "preparing", "failed"])
        #expect(rig.manager.readyModel == nil)
        #expect(rig.names() == [ModelStore.acknowledgmentsName], "no version folder and no staging")
        #expect(rig.spy.compileCount == compiles)
        #expect(rig.spy.loadCount == loads)
        #expect(!FileManager.default.fileExists(atPath: rig.store.root.appending(path: "escape.txt").path))

        // And nothing of it is found at the next launch.
        await rig.relaunch()
        #expect(rig.manager.state == .notInstalled)
    }

    /// Core ML failing once says nothing about files whose hash was right. The
    /// model is kept, like one whose later warm-up fails; the engine checks
    /// every segment it gets.
    @Test func aFirstPredictionThatMerelyFailsKeepsTheDownload() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        rig.spy.set { $0.predictionCall = PredictionHold(failAt: 0).call }
        await rig.relaunch()

        rig.manager.startDownload(rig.entry)
        await rig.settled()

        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.manager.isModelReady)
        #expect(rig.manager.lastInstallFailure == .notWorking, "and the support report says so")
        #expect(rig.names() == [rig.entry.id, ModelStore.acknowledgmentsName])
    }

    @Test func aModelThatWillNotLoadWhenInstalledFailsButKeepsTheDownload() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        rig.spy.set { $0.beforeLoad = { _ in throw SeparationError.modelUnavailable } }
        await rig.install()
        #expect(rig.manager.state == .failed(.notWorking))
        #expect(!rig.manager.isModelInstalled)
        #expect(rig.receipt() != nil)

        rig.spy.set { $0.beforeLoad = nil }
        await rig.relaunch()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.harness.server.requests.count == 1, "downloaded again for nothing")
    }

    /// A model that answers with something other than it declares can't be
    /// used, however often it is tried.
    @Test func aFirstPredictionThatContradictsTheContractDeletesTheModel() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        rig.spy.set { $0.predictionCall = { _, _ in try MLDictionaryFeatureProvider(dictionary: [:]) } }
        await rig.relaunch()
        rig.manager.startDownload(rig.entry)
        await rig.settled()
        #expect(rig.manager.state == .failed(.notWorking))
        #expect(rig.names() == [ModelStore.acknowledgmentsName])
    }

    @Test func aFailedDownloadShowsTheDownloadersFailure() async throws {
        let rig = try ModelInstallRig { _, _ in
            var reply = StubReply()
            reply.failure = .notConnectedToInternet
            return reply
        }
        defer { rig.cleanup() }
        await rig.install()
        #expect(rig.manager.state == .failed(.offline))
        #expect(rig.manager.lastInstallFailure == .offline)
        #expect(rig.spy.compileCount == 0)
    }

    /// The agreement can't be written down, so nothing is asked for.
    @Test func aStoreThatCannotBeWrittenToBeforeTheDownloadIsNoBrokenModel() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.relaunch()
        let root = rig.store.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        rig.manager.startDownload(rig.entry)
        await rig.settled()
        #expect(rig.manager.state == .failed(.other))
        #expect(rig.harness.server.requests.isEmpty)
    }

    @Test func tryingAgainAfterAFailureWorksAndTheFailureIsStillReported() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        rig.spy.set { $0.beforeCompile = { throw SeparationError.modelUnavailable } }
        await rig.install()
        #expect(rig.manager.state == .failed(.notWorking))

        rig.spy.set { $0.beforeCompile = nil }
        rig.manager.startDownload(rig.entry)
        await rig.settled()

        #expect(rig.manager.state == .installed(version: "1.0.0"))
        let snapshot = StemsDiagnosticsSnapshot(
            modelReference: rig.manager.modelReference, installState: rig.manager.state,
            lastInstallFailure: rig.manager.lastInstallFailure)
        let lines = StemsDiagnostics.lines(for: snapshot)
        #expect(lines.contains("Model: htdemucs-4s@1.0.0, installed 1.0.0"))
        #expect(lines.contains("Last install failure: not working"))
    }

    @Test func aFullDiskBeforeUnpackingIsNoSpaceWithTheTotalNeeded() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        // Exactly one byte short of what is still to be written.
        let remaining = rig.entry.installedBytes
        rig.spy.set { $0.available = { DiskSpace.stemsReserveBytes + remaining - 1 } }

        await rig.install()

        let needed = rig.entry.archiveBytes + rig.entry.installedBytes
        #expect(rig.manager.state == .failed(.noSpace(requiredBytes: needed)))
        #expect(rig.names() == [ModelStore.acknowledgmentsName])
        #expect(rig.spy.compileCount == 0)

        rig.spy.set { $0.available = { DiskSpace.stemsReserveBytes + remaining } }
        rig.manager.startDownload(rig.entry)
        await rig.settled()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
    }

    /// Core ML doesn't say that the disk filled up; the free space does.
    @Test func aDiskThatFillsWhileCompilingIsNoSpaceNotABadModel() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let spy = rig.spy
        rig.spy.set { state in
            state.beforeCompile = {
                spy.set { $0.available = { DiskSpace.stemsReserveBytes } }
                throw SeparationError.modelUnavailable
            }
        }
        await rig.install()
        #expect(rig.manager.state == .failed(.noSpace(requiredBytes: rig.entry.archiveBytes + rig.entry.installedBytes)))
        #expect(rig.names() == [ModelStore.acknowledgmentsName])
    }

    // MARK: - What may be started

    @Test func anEntryTheCatalogDoesNotOfferIsIgnored() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.launch()
        rig.manager.startDownload(ModelFixtures.entry(termsHash: "other terms"))
        await settle()
        #expect(rig.manager.state == .notInstalled)
        #expect(rig.names() == nil, "terms of an entry that isn't offered were acknowledged")
    }

    @Test func aSecondPressWhileDownloadingOrInstalledDoesNothing() async throws {
        let payload = try Data(contentsOf: StemFixtures.url(of: "standin-identity.aar"))
        let rig = try ModelInstallRig { _, _ in
            var reply = StubReply.ok(payload)
            reply.pauseAfter = 1000
            return reply
        }
        defer { rig.cleanup() }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the transfer") { rig.harness.server.pauses == 1 }
        rig.manager.startDownload(rig.entry)
        rig.harness.server.release()
        await rig.settled()
        rig.manager.startDownload(rig.entry)
        await settle()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.harness.server.requests.count == 1)
    }

    // MARK: - Where it runs

    @Test func coreMLIsCalledOffTheMainThreadOnTheInstallersQueueAtUtilityPriority() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        for call in rig.spy.compiles + rig.spy.loads {
            #expect(!call.isMainThread)
            #expect(call.queue == ModelInstaller.executorLabel)
            #expect(call.priority <= .utility, "\(call.priority)")
        }
        #expect(rig.spy.compileCount == 1 && rig.spy.loadCount == 1)
    }

    @Test func theNeuralEngineIsNeverAskedFor() {
        #expect(ModelInstallEnvironment.live.computeUnits == .cpuAndGPU)
        #expect(ModelInstallEnvironment.currentOSBuild.count > 3)
    }
}

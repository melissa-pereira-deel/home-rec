//
//  ModelManagerLifecycleTests.swift
//  HomeRecTests
//
//  Everything that happens around an install: cancelling at any point, what a
//  launch finds (a newer catalog, a revoked model, a crash half-way, an OS
//  update), a model that stops loading or disappears, and quitting.
//

import AppKit
import Combine
import CoreML
import Foundation
import os
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct ModelManagerLifecycleTests {

    // MARK: - Cancelling

    @Test func cancellingADownloadReturnsToNotInstalledAtOnce() async throws {
        let payload = try Data(contentsOf: StemFixtures.url(of: "standin-identity.aar"))
        let rig = try ModelInstallRig { _, _ in
            var reply = StubReply.ok(payload)
            reply.pauseAfter = 1000
            return reply
        }
        defer { rig.cleanup() }
        await rig.launch()
        let log = StateLog(rig.manager)
        rig.manager.startDownload(rig.entry)
        await waitUntil("the transfer") { rig.harness.server.pauses == 1 }

        rig.manager.cancel()

        #expect(rig.manager.state == .notInstalled)
        rig.harness.server.release()
        await waitUntil("the staging folder to go") { rig.names() == [ModelStore.acknowledgmentsName] }
        await settle()
        #expect(log.phases == ["notInstalled", "downloading", "notInstalled"], "late progress was shown")
        #expect(rig.manager.lastInstallFailure == nil, "a cancel is not a failure")
        #expect(rig.spy.compileCount == 0)
    }

    @Test func cancellingDuringACompileShowsAtOnceAndDiscardsItsResult() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let compile = HoldPoint()
        rig.spy.set { $0.beforeCompile = { await compile.pass() } }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the compile") { compile.arrivals == 1 }

        rig.manager.cancel()
        #expect(rig.manager.state == .notInstalled)

        compile.open()
        await waitUntil("the cleanup", timeout: ModelInstallRig.coreMLTimeout) { rig.names() == [ModelStore.acknowledgmentsName] }
        await settle()
        #expect(rig.manager.state == .notInstalled)
        #expect(rig.spy.loadCount == 0)
        #expect(rig.manager.lastInstallFailure == nil)
    }

    /// The commit is done and only the warm-up is left: the model must go.
    @Test func cancellingDuringTheWarmUpRemovesTheCommittedModel() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let load = HoldPoint()
        rig.spy.set { $0.beforeLoad = { _ in await load.pass() } }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the warm-up", timeout: ModelInstallRig.coreMLTimeout) { load.arrivals == 1 }
        #expect(rig.receipt() != nil)
        #expect(rig.manager.state == .preparing, "not ready before it is warm")

        rig.manager.cancel()
        load.open()

        await waitUntil("the model to go", timeout: ModelInstallRig.coreMLTimeout) { rig.names() == [ModelStore.acknowledgmentsName] }
        #expect(rig.manager.state == .notInstalled)
    }

    /// The cancelled model is still on disk until its work has cleaned up, and
    /// must not be found there meanwhile.
    @Test func aRefreshWhileACancelledInstallCleansUpDoesNotFindItsModel() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let load = HoldPoint()
        rig.spy.set { $0.beforeLoad = { _ in await load.pass() } }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the warm-up", timeout: ModelInstallRig.coreMLTimeout) { load.arrivals == 1 }
        rig.manager.cancel()
        let log = StateLog(rig.manager)

        let refresh = Task { await rig.manager.refresh() }
        await settle()
        load.open()
        await refresh.value

        #expect(log.phases == ["notInstalled"])
        #expect(rig.names() == [ModelStore.acknowledgmentsName])
    }

    enum BriefDownload: CaseIterable, Sendable { case fails, isCancelled, isCancelledWhileHeld }

    /// A download that ends before it needs Core ML waits for nothing, so its
    /// own end says nothing about the install before it.
    @Test(arguments: BriefDownload.allCases)
    func aRefreshAfterABriefDownloadStillWaitsForTheCancelledInstallBeforeIt(download: BriefDownload) async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let load = HoldPoint()
        defer { load.open() }
        rig.spy.set { $0.beforeLoad = { _ in await load.pass() } }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the warm-up", timeout: ModelInstallRig.coreMLTimeout) { load.arrivals == 1 }
        rig.manager.cancel()

        let (server, payload) = (rig.harness.server, rig.harness.payload)
        server.setHandler { _, _ in
            var reply = StubReply.ok(payload)
            if download == .fails { reply.failure = .notConnectedToInternet } else { reply.pauseAfter = 1000 }
            return reply
        }
        if download == .isCancelledWhileHeld { rig.downloadGate.send(false) }
        rig.manager.startDownload(rig.entry)
        switch download {
        case .fails: await waitUntil("the failure") { rig.manager.state == .failed(.offline) }
        case .isCancelled:
            await waitUntil("the transfer") { server.pauses == 1 }
            rig.manager.cancel()
            server.release()
        case .isCancelledWhileHeld:
            #expect(rig.manager.state == .waitingForRecording)
            await settle()
            rig.manager.cancel()
            await settle()
        }
        // Until the brief one has returned, a refresh waits for that anyway.
        await waitUntil("its files to go") { rig.names() == [rig.entry.id, ModelStore.acknowledgmentsName] }
        let ended = rig.manager.state
        let log = StateLog(rig.manager)

        let refresh = Task { await rig.manager.refresh() }
        await settle()
        #expect(rig.manager.state == ended && !rig.manager.isModelInstalled, "the declined model was found")
        load.open()
        await refresh.value
        await waitUntil("the declined model to go", timeout: ModelInstallRig.coreMLTimeout) {
            rig.names() == [ModelStore.acknowledgmentsName]
        }
        await settle()
        #expect(log.states == [ended])
        #expect(!rig.manager.isModelInstalled)
    }

    /// The cancelled install deletes the folder that the last one's model is in.
    @Test func aDownloadAfterAFailedOneWaitsForTheCancelledInstallBeforeBoth() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let load = HoldPoint()
        defer { load.open() }
        rig.spy.set { $0.beforeLoad = { _ in await load.pass() } }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the warm-up", timeout: ModelInstallRig.coreMLTimeout) { load.arrivals == 1 }
        rig.manager.cancel()
        rig.spy.set { $0.beforeLoad = nil }

        let payload = rig.harness.payload
        rig.harness.server.setHandler { _, _ in
            var reply = StubReply()
            reply.failure = .notConnectedToInternet
            return reply
        }
        rig.manager.startDownload(rig.entry)
        await waitUntil("the failure") { rig.manager.state == .failed(.offline) }
        await settle()
        rig.harness.server.setHandler { _, _ in .ok(payload) }
        rig.manager.startDownload(rig.entry)
        // The request and the transfer wait for nothing.
        await waitUntil("the archive") { rig.manager.state == .preparing }
        await settle()
        #expect(rig.spy.compileCount == 1, "two installs prepared at once")
        // Only if that went wrong: lets it go on to what it does to the user.
        if rig.spy.compileCount > 1 { await rig.settled() }

        load.open()
        await rig.settled()
        await waitUntil("both to have loaded", timeout: ModelInstallRig.coreMLTimeout) {
            rig.spy.state.withLock { $0.loaded.count } == 2
        }
        await settle()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.receipt() != nil, "the new model was deleted with the declined one")
    }

    /// A compile can't be stopped, so a new install may begin under it. It
    /// must not prepare until the old one has cleaned up.
    @Test func downloadingAgainWhileACancelledCompileIsStillRunning() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let first = HoldPoint()
        rig.spy.set { $0.beforeCompile = { await first.pass() } }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the first compile") { first.arrivals == 1 }
        rig.manager.cancel()

        rig.spy.set { $0.beforeCompile = nil }
        rig.manager.startDownload(rig.entry)
        await waitUntil("the second download") { rig.manager.state == .preparing }
        await settle()
        #expect(rig.spy.compileCount == 1, "two installs prepared at once")

        first.open()
        await rig.settled()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.spy.compileCount == 2)
        #expect(rig.names() == [rig.entry.id, ModelStore.acknowledgmentsName])
    }

    // MARK: - Launch

    @Test func anInstalledModelIsReadyAtTheNextLaunchWithoutBeingLoaded() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let installed = rig.manager.readyModel

        await rig.relaunch()

        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.manager.readyModel == installed)
        #expect(rig.spy.loadCount == 1, "only the install's own warm-up")
    }

    /// "Not read yet" must never look like "no model": the queue clears its
    /// jobs on that.
    @Test func nothingIsPublishedBeforeTheStoreHasBeenRead() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let next = rig.makeManager()
        let log = StateLog(next)
        await settle()
        #expect(log.states.isEmpty)
        #expect(!next.isStateKnown)
        await rig.launch(next)
        #expect(log.states == [.installed(version: "1.0.0")])
    }

    @Test func aNewerCatalogKeepsTheInstalledModelAndDownloadsNothing() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()

        await rig.relaunch(catalog: ModelCatalog(entries: [ModelFixtures.entry(version: "2.0.0")]))

        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.harness.server.requests.count == 1)
    }

    @Test func anInstalledModelWhoseContractIsNoLongerSupportedAsksForConsentAgain() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let next = ModelFixtures.entry(version: "2.0.0", contract: "cac-stft-htdemucs-v2")

        let htdemucs = StemModelFamily.htdemucs
        rig.spy.set {
            $0.families = [StemModelFamily(id: next.contract, framing: htdemucs.framing, hasWaveform: htdemucs.hasWaveform,
                                           hasLoudnessTarget: htdemucs.hasLoudnessTarget)]
        }
        await rig.relaunch(catalog: ModelCatalog(entries: [next]))

        #expect(rig.manager.state == .notInstalled)
        #expect(rig.manager.offeredEntry == next)
        #expect(rig.harness.server.requests.count == 1)
    }

    @Test func aRevokedModelIsDeletedAtLaunchAndNoLongerOffered() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()

        await rig.relaunch(catalog: ModelCatalog(entries: [rig.entry], revokedModelIDs: [rig.entry.id]))

        #expect(rig.manager.state == .unavailable)
        #expect(rig.manager.offeredEntry == nil)
        #expect(rig.names() == [ModelStore.acknowledgmentsName])
        rig.manager.startDownload(rig.entry)
        await settle()
        #expect(rig.manager.state == .unavailable)
        #expect(rig.harness.server.requests.count == 1)
    }

    /// The exact bytes on disk at each step of the commit, opened by a fresh
    /// manager as if the app had died there.
    @Test(arguments: [(ModelStore.CommitStep.receiptWritten, "notInstalled"), (.committed, "installed")])
    func aCrashDuringTheCommitLeavesNoModelOrAWholeOne(step: ModelStore.CommitStep, expected: String) async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let crashed = rig.harness.temp.base.appending(path: "crashed", directoryHint: .isDirectory)
        let root = rig.store.root
        var operations = ModelStoreFileOperations.system
        operations.checkpoint = { if $0 == step { try FileManager.default.copyItem(at: root, to: crashed) } }
        let dying = rig.makeManager(store: ModelStore(root: root, fileOperations: operations))
        await rig.launch(dying)
        dying.startDownload(rig.entry)
        await rig.settled(dying)
        #expect(FileManager.default.fileExists(atPath: crashed.path))
        let loadsBefore = rig.spy.loadCount

        let next = rig.makeManager(store: ModelStore(root: crashed))
        let log = StateLog(next)
        await rig.launch(next)
        await rig.settled(next)

        #expect(log.phases.last == expected)
        let left = try FileManager.default.contentsOfDirectory(atPath: crashed.path)
        #expect(!left.contains { $0.hasPrefix(ModelStore.stagingPrefix) })
        // The crash came before the warm-up, so the next launch does it.
        #expect(rig.spy.loadCount - loadsBefore == (expected == "installed" ? 1 : 0))
    }

    // MARK: - OS updates

    @Test func anOSUpdateWarmsTheModelOnceAtLaunchAndNotAgain() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.spy.set { $0.osBuild = "26B200" }
        let load = HoldPoint()
        rig.spy.set { $0.beforeLoad = { _ in await load.pass() } }

        let next = rig.makeManager()
        let log = StateLog(next)
        await rig.launch(next)
        await waitUntil("the warm-up", timeout: ModelInstallRig.coreMLTimeout) { load.arrivals == 1 }
        #expect(next.state == .preparing)
        #expect(!next.isModelReady, "jobs wait for the warm-up")
        // Recorded before the load: a load that kills the app is not repeated.
        #expect(rig.receipt()?.warmedOnOSBuild == "26B200")
        load.open()
        await rig.settled(next)
        #expect(log.phases == ["preparing", "installed"])
        #expect(rig.spy.compileCount == 1, "a model that still loads is not recompiled")

        await rig.relaunch()
        #expect(rig.spy.loadCount == 2)
    }

    @Test func aModelThatNoLongerLoadsAfterAnOSUpdateIsRecompiledOnce() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        try rig.damageCompiledModel()
        rig.spy.set { $0.osBuild = "26B200" }

        await rig.relaunch()

        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.spy.compileCount == 2)
        #expect(rig.receipt()?.recompiledOnOSBuild == "26B200")
        #expect(rig.receipt()?.compiledOnOSBuild == "26B200")
        #expect(rig.names() == [rig.entry.id, ModelStore.acknowledgmentsName])
    }

    @Test func factsSurviveRecompiling() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let before = try #require(rig.receipt())
        // Written at install, from the entry that was downloaded.
        #expect(before.publisher == rig.entry.publisher)
        #expect(before.displayName == rig.entry.displayName)
        #expect(before.trainingData == rig.entry.trainingData)
        #expect(before.termsURL == rig.entry.licence.url)
        #expect(before.termsHash == rig.entry.licence.termsHash)
        try rig.damageCompiledModel()
        rig.spy.set { $0.osBuild = "26B200" }

        await rig.relaunch()

        #expect(rig.spy.compileCount == 2, "it was recompiled")
        let after = try #require(rig.receipt())
        #expect(after.publisher == before.publisher)
        #expect(after.displayName == before.displayName)
        #expect(after.trainingData == before.trainingData)
        #expect(after.termsURL == before.termsURL)
        #expect(after.termsHash == before.termsHash)
        // And nothing else is lost, whatever a receipt comes to hold.
        var expected = before
        expected.compiledOnOSBuild = "26B200"
        expected.recompiledOnOSBuild = "26B200"
        expected.recompileCount = 1
        expected.warmedOnOSBuild = "26B200"
        #expect(after == expected)
    }

    /// A receipt without the facts is one from an earlier build. Its model is
    /// in use: nothing about it may change for want of them.
    @Test func aModelWithoutTheFactsIsKeptAndRecompiled() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let installed = try #require(try rig.store.installedModels(in: rig.harness.catalog).first)
        try rig.store.updateReceipt(of: installed) {
            ($0.displayName, $0.publisher, $0.trainingData, $0.termsURL, $0.termsHash) = (nil, nil, nil, nil, nil)
        }

        await rig.relaunch()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        try rig.damageCompiledModel()
        rig.spy.set { $0.osBuild = "26B200" }
        await rig.relaunch()

        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.manager.isModelReady)
        #expect(rig.manager.lastInstallFailure == nil)
        #expect(rig.receipt()?.compiledOnOSBuild == "26B200")
        #expect(rig.receipt()?.publisher == nil && rig.receipt()?.termsURL == nil)
    }

    /// The warm-up is an optimisation for a model that was already in use:
    /// stopping it must not cost the user the download.
    @Test func cancellingTheLaunchWarmUpKeepsTheModel() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.spy.set { $0.osBuild = "26B200" }
        let load = HoldPoint()
        rig.spy.set { $0.beforeLoad = { _ in await load.pass() } }
        let next = rig.makeManager()
        await rig.launch(next)
        await waitUntil("the warm-up", timeout: ModelInstallRig.coreMLTimeout) { load.arrivals == 1 }

        next.cancel()

        // The load can't be stopped. Until it has returned and its model is
        // gone, "installed" would let a job load a second one beside it.
        await settle()
        #expect(next.state == .preparing)
        #expect(!next.isModelReady && next.isModelInstalled)
        load.open()
        await waitUntil("the warm-up to end", timeout: ModelInstallRig.coreMLTimeout) { next.isModelReady }
        #expect(next.state == .installed(version: "1.0.0"))
        #expect(rig.spy.modelsAlive == 0)
        #expect(next.lastInstallFailure == nil, "a cancel is not a failure")
        #expect(rig.receipt() != nil)
    }

    /// A warm-up that only waits has nothing to let go of.
    @Test func cancellingAWarmUpThatHasNotBegunIsDoneAtOnceAndLeavesItForTheNextLaunch() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.spy.set { $0.osBuild = "26B200" }
        rig.policy = StemsRunPolicy()
        let next = rig.makeManager()
        await rig.launch(next)
        await waitUntil("the launch delay") { rig.clock.sleeperCount == 1 }

        next.cancel()

        await waitUntil("the model to be ready") { next.isModelReady }
        #expect(rig.spy.loadCount == 1, "only the install's own")
        #expect(rig.receipt()?.warmedOnOSBuild == "25A100")
    }

    /// Nobody waits for this warm-up, so it keeps out of the launch's way, and
    /// a take recorded meanwhile is worth queueing.
    @Test func theWarmUpAfterAnOSUpdateWaitsOutTheLaunchDelayAndATakesWithoutAddingThem() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.spy.set { $0.osBuild = "26B200" }
        rig.policy = StemsRunPolicy()
        let next = rig.makeManager()
        await rig.launch(next)
        await waitUntil("the launch delay") { rig.clock.nextDeadline == 10 }
        #expect(next.state == .preparing)
        #expect(next.isModelInstalled && !next.isModelReady)

        rig.takeGate.send(false)
        rig.clock.advance(by: 8)
        rig.takeGate.send(true)
        await waitUntil("the delay after the take beside the launch's") { rig.clock.sleeperCount == 2 }
        rig.clock.advance(by: 4.9)
        await settle()
        #expect(rig.spy.loadCount == 1, "started within five seconds of a take")
        rig.clock.advance(by: 0.1)
        await rig.settled(next)
        #expect(next.state == .installed(version: "1.0.0"))
        #expect(rig.spy.loadCount == 2)
        #expect(rig.clock.now == 13)
    }

    @Test func theWarmUpAfterAnOSUpdateStartsTenSecondsAfterLaunch() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.spy.set { $0.osBuild = "26B200" }
        rig.policy = StemsRunPolicy()
        let next = rig.makeManager()
        await rig.launch(next)
        await waitUntil("the launch delay") { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 9.9)
        await settle()
        #expect(rig.spy.loadCount == 1)
        rig.clock.advance(by: 0.1)
        await rig.settled(next)
        #expect(rig.spy.loadCount == 2)
    }

    /// Answers like a model whose every prediction is spoiled by one NaN.
    private nonisolated static let returnsNaN: CoreMLSeparationEngine.PredictionCall = { _, options in
        for case let array as MLMultiArray in options.outputBackings.values {
            array.withUnsafeMutableBufferPointer(ofType: Float.self) { values, _ in values[0] = .nan }
        }
        return try MLDictionaryFeatureProvider(dictionary: options.outputBackings)
    }

    @Test func aWarmUpThatMerelyFailsAfterAnOSUpdateKeepsTheModelInUse() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.spy.set {
            $0.osBuild = "26B200"
            $0.predictionCall = { _, _ in throw SeparationError.busy }
        }

        await rig.relaunch()

        #expect(rig.manager.lastInstallFailure == .other)
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.manager.isModelInstalled)
        #expect(rig.receipt() != nil)
    }

    /// The files were verified when they came in and have worked since, so NaN
    /// after an update points at the OS. Nothing is thrown away, and the next
    /// launch asks again with one prediction, rather than inside a job.
    @Test func NaNAfterAnOSUpdateSetsTheModelAsideUntilTheNextLaunchAndKeepsTheFiles() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.spy.set {
            $0.osBuild = "26B200"
            $0.predictionCall = Self.returnsNaN
        }

        await rig.relaunch()

        #expect(rig.manager.state == .failed(.other))
        #expect(rig.manager.lastInstallFailure == .other)
        #expect(!rig.manager.isModelInstalled)
        #expect(rig.names("\(rig.entry.id)/1.0.0") == ["model.mlpackage", "model.mlmodelc", "receipt.json"],
                "a verified download was thrown away")
        #expect(rig.receipt()?.warmedOnOSBuild == "25A100", "the next launch would hand it to a job unwarmed")
        // Coming back to the app doesn't bring it back in this launch.
        await rig.manager.refresh()
        #expect(rig.manager.state == .failed(.other))

        // Still broken at the next launch, then fixed by the one after.
        await rig.relaunch()
        #expect(rig.manager.state == .failed(.other))
        #expect(rig.receipt() != nil)
        rig.spy.set { $0.predictionCall = nil }
        await rig.relaunch()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.receipt()?.warmedOnOSBuild == "26B200")
    }

    /// The app quit between the commit and the first warm-up. This model has
    /// never shown that it works, so NaN condemns it like any fresh install.
    @Test func NaNFromAModelThatWasNeverWarmedDeletesIt() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let installed = try #require(rig.manager.readyModel?.installed)
        _ = try rig.store.updateReceipt(of: installed) { $0.warmedOnOSBuild = nil }
        rig.spy.set { $0.predictionCall = Self.returnsNaN }

        await rig.relaunch()

        #expect(rig.manager.state == .failed(.other))
        #expect(rig.receipt() == nil)
    }

    // MARK: - Loading for the engine

    @Test func aModelThatWillNotLoadIsRecompiledTwicePerOSBuildThenSetAsideButNeverDeleted() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)

        for recompile in 1...2 {
            try rig.damageCompiledModel()
            _ = try await rig.manager.loader(for: ready)()
            #expect(rig.spy.compileCount == 1 + recompile)
            #expect(rig.receipt()?.recompiles(on: "25A100") == recompile)
            #expect(rig.manager.state == .installed(version: "1.0.0"))
            #expect(rig.names() == [rig.entry.id, ModelStore.acknowledgmentsName])
        }

        try rig.damageCompiledModel()
        await #expect(throws: SeparationError.modelUnavailable) { _ = try await rig.manager.loader(for: ready)() }
        #expect(rig.spy.compileCount == 3)
        #expect(rig.manager.state == .failed(.other))
        #expect(rig.manager.lastInstallFailure == .other)
        #expect(!rig.manager.isModelInstalled)
        #expect(rig.names("\(rig.entry.id)/1.0.0") == ["model.mlpackage", "model.mlmodelc", "receipt.json"],
                "a download was thrown away")

        // The failure stays on show: looking at the store again doesn't bring
        // back a model that this launch has seen fail.
        await rig.manager.refresh()
        #expect(rig.manager.state == .failed(.other))

        // The next launch, or the next macOS, gives it another chance.
        rig.spy.set { $0.osBuild = "26B200" }
        await rig.relaunch()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.spy.compileCount == 4)
    }

    @Test func downloadingAgainReplacesAModelThatWasSetAside() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        try rig.damageCompiledModel()
        rig.spy.set { $0.beforeCompile = { throw SeparationError.modelUnavailable } }
        await #expect(throws: SeparationError.modelUnavailable) { _ = try await rig.manager.loader(for: ready)() }
        #expect(rig.manager.state == .failed(.other))

        rig.spy.set { $0.beforeCompile = nil }
        rig.manager.startDownload(rig.entry)
        await rig.settled()

        #expect(rig.manager.state == .installed(version: "1.0.0"))
        let again = try #require(rig.manager.readyModel)
        _ = try await rig.manager.loader(for: again)()
        await rig.manager.refresh()
        #expect(rig.manager.isModelReady)
    }

    @Test func aModelThatCannotBeRecompiledIsTriedOnceInALaunch() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        try rig.damageCompiledModel()
        rig.spy.set { $0.beforeCompile = { throw SeparationError.modelUnavailable } }
        let before = rig.spy.compileCount
        let log = StateLog(rig.manager)

        for _ in 0..<3 {
            await #expect(throws: SeparationError.modelUnavailable) { _ = try await rig.manager.loader(for: ready)() }
        }

        #expect(rig.spy.compileCount - before == 1)
        #expect(log.phases == ["installed", "failed"], "one change, with nothing in between")
        #expect(rig.receipt()?.recompiles(on: "25A100") == 1, "the next launch may try once more")
    }

    /// Even with no recompile left to try: what is wrong is the disk, and the
    /// user can do something about that.
    @Test func aFullDiskNeverReadsAsAModelThatWillNotLoad() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        try rig.store.updateReceipt(of: ready.installed) {
            for _ in 0..<ModelInstaller.maximumRecompiles { $0.countRecompile(on: "25A100") }
        }
        try rig.damageCompiledModel()
        rig.spy.set { $0.available = { DiskSpace.stemsReserveBytes } }

        await #expect(throws: SeparationError.modelUnavailable) { _ = try await rig.manager.loader(for: ready)() }

        guard case .noSpace = rig.manager.lastInstallFailure else {
            Issue.record("\(String(describing: rig.manager.lastInstallFailure))")
            return
        }
        #expect(rig.manager.state == .installed(version: "1.0.0"))
    }

    /// A pause (or a full disk) during the recompile is not the model's
    /// fault: the next run may try again, and nothing is deleted.
    @Test func aRecompileThatRunsOutOfSpaceKeepsTheModelAndMayBeRetried() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        try rig.damageCompiledModel()
        let spy = rig.spy
        spy.set { state in
            state.beforeCompile = {
                spy.set { $0.available = { DiskSpace.stemsReserveBytes } }
                throw SeparationError.modelUnavailable
            }
        }

        await #expect(throws: SeparationError.modelUnavailable) { _ = try await rig.manager.loader(for: ready)() }

        #expect(rig.manager.state == .installed(version: "1.0.0"))
        guard case .noSpace = rig.manager.lastInstallFailure else {
            Issue.record("\(String(describing: rig.manager.lastInstallFailure))")
            return
        }
        #expect(rig.receipt()?.recompiledOnOSBuild == nil)
        spy.set { $0.beforeCompile = nil; $0.available = { 1 << 50 } }
        _ = try await rig.manager.loader(for: ready)()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
    }

    @Test func aRunPausedDuringTheRecompileKeepsTheResultAndTheModel() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        try rig.damageCompiledModel()
        let compile = HoldPoint()
        rig.spy.set { $0.beforeCompile = { await compile.pass() } }
        let loadModel = rig.manager.loader(for: ready)
        let run = Task.detached { () -> Bool in
            do { _ = try await loadModel(); return false } catch { return error is CancellationError }
        }
        await waitUntil("the recompile") { compile.arrivals == 1 }

        // What the runner does when a take starts.
        rig.takeGate.send(false)
        run.cancel()
        compile.open()

        #expect(await run.value)
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        let loads = rig.spy.loadCount
        await settle()
        #expect(rig.spy.loadCount == loads, "a load started beside the take")
        #expect(rig.receipt()?.recompiles(on: "25A100") == 0, "the old copy was replaced, and deleted, beside the take")

        rig.takeGate.send(true)
        _ = try await loadModel()
        #expect(rig.spy.compileCount == 2, "compiled again for nothing")
        #expect(rig.receipt()?.recompiles(on: "25A100") == 1)
        #expect(rig.names() == [rig.entry.id, ModelStore.acknowledgmentsName])
    }

    // MARK: - Deleted by hand

    @Test func aModelFolderDeletedByHandIsNoticedOnRefresh() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        try FileManager.default.removeItem(at: rig.store.root)

        await rig.manager.refresh()

        #expect(rig.manager.state == .notInstalled)
        #expect(!rig.manager.isModelReady)
        #expect(rig.manager.lastInstallFailure == nil, "nothing failed")
    }

    @Test func aModelFolderDeletedByHandIsNoticedWhenAJobLoadsIt() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        try FileManager.default.removeItem(at: rig.store.root)

        await #expect(throws: SeparationError.modelUnavailable) { _ = try await rig.manager.loader(for: ready)() }

        #expect(rig.manager.state == .notInstalled)
        #expect(rig.spy.compileCount == 1, "nothing to recompile")
        rig.manager.startDownload(rig.entry)
        await rig.settled()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
    }

    // MARK: - A store that can't be read

    private func setReadable(_ isReadable: Bool, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o755 : 0], ofItemAtPath: url.path)
    }

    @Test func aStoreThatCannotBeReadOnRefreshChangesNothing() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let log = StateLog(rig.manager)
        try setReadable(false, rig.store.root)
        defer { try? setReadable(true, rig.store.root) }

        await rig.manager.refresh()

        #expect(log.states == [.installed(version: "1.0.0")])
        #expect(rig.manager.isModelReady)
    }

    /// Nothing is known, which is neither "no model" nor "a model": jobs wait
    /// on a failure, and the next look settles it either way.
    @Test(arguments: [true, false])
    func aStoreThatCannotBeReadAtLaunchIsAskedAgain(isStillThere: Bool) async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        try setReadable(false, rig.store.root)
        defer { try? setReadable(true, rig.store.root) }
        let next = rig.makeManager()
        let log = StateLog(next)

        await rig.launch(next)
        #expect(next.state == .failed(.other))
        #expect(next.lastInstallFailure == nil, "no install failed")
        await next.refresh()
        #expect(next.state == .failed(.other))

        try setReadable(true, rig.store.root)
        if !isStillThere { try FileManager.default.removeItem(at: rig.store.root) }
        await next.refresh()
        #expect(next.state == (isStillThere ? .installed(version: "1.0.0") : .notInstalled))
        #expect(log.phases == ["failed", isStillThere ? "installed" : "notInstalled"])
    }

    @Test func anInstallThatFailsAfterAnUnreadableLaunchStaysOnShow() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        try setReadable(false, rig.store.root)
        let next = rig.makeManager()
        await rig.launch(next)
        #expect(next.state == .failed(.other))
        try setReadable(true, rig.store.root)
        try FileManager.default.removeItem(at: rig.store.root)

        rig.spy.set { $0.beforeCompile = { throw SeparationError.modelUnavailable } }
        next.startDownload(rig.entry)
        await waitUntil("the install to fail", timeout: ModelInstallRig.coreMLTimeout) { next.lastInstallFailure != nil }
        await next.refresh()
        #expect(next.state == .failed(.other), "the failure the user just saw was taken away")
    }

    /// The load failed, and whether the folder is there can't be told: not
    /// "missing", which would clear the queue.
    @Test func aLoadThatFailsOnAnUnreadableStoreIsNotAMissingModel() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        rig.spy.set { $0.beforeLoad = { _ in throw SeparationError.modelUnavailable } }
        try setReadable(false, rig.store.root)
        defer { try? setReadable(true, rig.store.root) }

        await #expect(throws: SeparationError.modelUnavailable) { _ = try await rig.manager.loader(for: ready)() }

        #expect(rig.manager.state != .notInstalled)
    }

    // MARK: - Stems off

    @Test func aColdModelWaitsForStemsToBeOnAndIsNotReadyMeanwhile() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.spy.set { $0.osBuild = "26B200" }
        let next = rig.makeManager(wantsModel: false)
        let log = StateLog(next)
        await rig.launch(next)
        await settle()
        #expect(next.state == .installed(version: "1.0.0"))
        #expect(next.isModelInstalled && !next.isModelReady)
        #expect(next.readyModel == nil)
        await next.refresh()
        #expect(!next.isModelReady, "a look at the store handed it out cold")
        #expect(rig.spy.loadCount == 1, "only the install's own")

        next.setWantsModel(true)
        #expect(next.state == .preparing, "ready for an instant")
        await rig.settled(next)
        #expect(next.isModelReady)
        #expect(rig.spy.loadCount == 2)
        #expect(rig.receipt()?.warmedOnOSBuild == "26B200")
        #expect(log.phases == ["installed", "preparing", "installed"])

        // Warm now, so turning it off and on again costs nothing.
        next.setWantsModel(false)
        next.setWantsModel(true)
        #expect(next.isModelReady)
        #expect(rig.spy.loadCount == 2)
    }

    /// Put back in the Finder by a user who updated macOS meanwhile.
    @Test(arguments: [true, false])
    func aModelPutBackColdIsWarmedBeforeItIsReady(isOn: Bool) async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let aside = rig.harness.temp.base.appending(path: "aside", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: rig.store.root, to: aside)
        rig.spy.set { $0.osBuild = "26B200" }
        let next = rig.makeManager(wantsModel: isOn)
        await rig.launch(next)
        #expect(next.state == .notInstalled)

        try FileManager.default.moveItem(at: aside, to: rig.store.root)
        await next.refresh()
        #expect(next.state == (isOn ? .preparing : .installed(version: "1.0.0")))
        #expect(!next.isModelReady)
        next.setWantsModel(true)
        await rig.settled(next)
        #expect(next.isModelReady)
        #expect(rig.spy.loadCount == 2)
    }

    @Test func stemsTurnedOffBeforeTheWarmUpBeginsPutsItOff() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.spy.set { $0.osBuild = "26B200" }
        rig.policy = StemsRunPolicy()
        let next = rig.makeManager()
        await rig.launch(next)
        await waitUntil("the launch delay") { rig.clock.sleeperCount == 1 }

        next.setWantsModel(false)
        rig.clock.advance(by: 10)
        await waitUntil("the warm-up to be put off") { next.state == .installed(version: "1.0.0") }
        #expect(!next.isModelReady)
        #expect(rig.spy.loadCount == 1)

        next.setWantsModel(true)
        await rig.settled(next)
        #expect(next.isModelReady)
        #expect(rig.spy.loadCount == 2)
    }

    // MARK: - Quitting

    @Test func quittingStopsTheDownloadWithoutWaitingAndShowsNothing() async throws {
        let payload = try Data(contentsOf: StemFixtures.url(of: "standin-identity.aar"))
        let rig = try ModelInstallRig { _, _ in
            var reply = StubReply.ok(payload)
            reply.pauseAfter = 1000
            return reply
        }
        defer { rig.cleanup() }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the progress so far") {
            rig.manager.state == .downloading(received: 1000, total: rig.entry.archiveBytes)
        }
        let log = StateLog(rig.manager)
        let before = log.states

        rig.center.post(name: NSApplication.willTerminateNotification, object: nil)

        await waitUntil("the download to stop") { rig.names() == [ModelStore.acknowledgmentsName] }
        await settle()
        #expect(log.states == before)
        #expect(rig.spy.compileCount == 0)
    }

    @Test func quittingDuringACompileStartsNothingMore() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let compile = HoldPoint()
        rig.spy.set { $0.beforeCompile = { await compile.pass() } }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the compile") { compile.arrivals == 1 }

        rig.center.post(name: NSApplication.willTerminateNotification, object: nil)
        // The recorder's gate reports once more on the way out.
        rig.takeGate.send(true)
        compile.open()
        await settle()
        await settle()

        #expect(rig.spy.loadCount == 0)
        #expect(rig.receipt() == nil, "committed while quitting")
    }
}

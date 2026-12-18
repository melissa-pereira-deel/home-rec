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
        await waitUntil("the cleanup") { rig.names() == [ModelStore.acknowledgmentsName] }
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
        await waitUntil("the warm-up") { load.arrivals == 1 }
        #expect(rig.receipt() != nil)
        #expect(rig.manager.state == .preparing, "not ready before it is warm")

        rig.manager.cancel()
        load.open()

        await waitUntil("the model to go") { rig.names() == [ModelStore.acknowledgmentsName] }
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
        await waitUntil("the warm-up") { load.arrivals == 1 }
        rig.manager.cancel()
        let log = StateLog(rig.manager)

        let refresh = Task { await rig.manager.refresh() }
        await settle()
        load.open()
        await refresh.value

        #expect(log.phases == ["notInstalled"])
        #expect(rig.names() == [ModelStore.acknowledgmentsName])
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

        await rig.relaunch(catalog: ModelCatalog(entries: [next]), supported: ["cac-stft-htdemucs-v2"])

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
        await waitUntil("the warm-up") { load.arrivals == 1 }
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
        await waitUntil("the warm-up") { load.arrivals == 1 }

        next.cancel()

        #expect(next.state == .installed(version: "1.0.0"))
        load.open()
        await settle()
        #expect(next.state == .installed(version: "1.0.0"))
        #expect(rig.receipt() != nil)
    }

    // MARK: - Loading for the engine

    @Test func aDamagedCompiledModelIsRecompiledOnceAndLoads() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        try rig.damageCompiledModel()

        _ = try await rig.manager.loader(for: ready)()

        #expect(rig.spy.compileCount == 2)
        #expect(rig.receipt()?.recompiledOnOSBuild == "25A100")
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.names() == [rig.entry.id, ModelStore.acknowledgmentsName])

        // Damaged again on the same macOS: no second recompile, and the model
        // is given up.
        try rig.damageCompiledModel()
        await #expect(throws: SeparationError.modelUnavailable) { _ = try await rig.manager.loader(for: ready)() }
        #expect(rig.spy.compileCount == 2)
        #expect(rig.manager.state == .failed(.other))
        #expect(rig.manager.lastInstallFailure == .other)
        #expect(rig.names() == [ModelStore.acknowledgmentsName])
    }

    @Test func aModelThatCannotBeRecompiledIsTriedExactlyOnce() async throws {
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

        rig.takeGate.send(true)
        _ = try await loadModel()
        #expect(rig.spy.compileCount == 2, "compiled again for nothing")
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

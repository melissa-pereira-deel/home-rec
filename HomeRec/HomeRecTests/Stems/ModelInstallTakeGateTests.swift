//
//  ModelInstallTakeGateTests.swift
//  HomeRecTests
//
//  An install next to a take. No step may start while the recorder's gate is
//  closed; one that can be interrupted stops; one that can't finishes alone.
//

import Combine
import CoreML
import Foundation
import os
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct ModelInstallTakeGateTests {

    /// The archive alone, staged as the downloader leaves it.
    private func stage(_ rig: ModelInstallRig) throws -> URL {
        let staging = try rig.store.makeStaging()
        try rig.harness.payload.write(to: staging.appending(path: ModelDownloader.archiveName))
        return staging
    }

    @Test func aVerifiedArchiveWaitsForTheTakeToEnd() async throws {
        let rig = try ModelInstallRig(isGateOpen: false)
        defer { rig.cleanup() }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the download") { rig.manager.state == .preparing }
        await settle()

        #expect(rig.manager.state == .preparing)
        #expect(rig.spy.compileCount == 0 && rig.spy.loadCount == 0)
        let staging = try #require(rig.names()?.first { $0.hasPrefix(ModelStore.stagingPrefix) })
        #expect(rig.names(staging) == ["archive.aar"], "unpacked beside a take")

        rig.takeGate.send(true)
        await rig.settled()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
    }

    @Test func withNoGateBoundNothingStarts() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let manager = ModelManager(store: rig.store, catalog: rig.harness.catalog,
                                   downloader: rig.harness.downloader(), environment: rig.spy.environment,
                                   notificationCenter: rig.center)
        await rig.launch(manager)
        manager.startDownload(rig.entry)
        await settle()
        #expect(manager.state == .waitingForRecording)
        #expect(rig.harness.server.requests.isEmpty)

        manager.bind(downloadGate: Just(true).eraseToAnyPublisher(), isQuitting: { false })
        await waitUntil("the download") { manager.state == .preparing }
        await settle()
        #expect(rig.spy.compileCount == 0)
        manager.cancel()
    }

    /// The bytes come in beside the recording; what loads the Mac doesn't start.
    @Test("A download goes on when a recording starts, and the setting up waits until it is over")
    func recordingDuringADownload() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let (server, payload) = (rig.harness.server, rig.harness.payload)
        server.setHandler { _, _ in
            var reply = StubReply.ok(payload)
            reply.pauseAfter = payload.count / 2
            return reply
        }
        await rig.launch()
        let log = StateLog(rig.manager)
        rig.manager.startDownload(rig.entry)
        await waitUntil("the transfer to stop half-way") { server.pauses == 1 }

        rig.takeGate.send(false)
        rig.downloadGate.send(false)
        await settle()
        guard case .downloading = rig.manager.state else {
            Issue.record("the recording stopped the download: \(rig.manager.state)")
            return
        }
        server.release()
        await waitUntil("the archive") { rig.manager.state == .preparing }
        await settle()
        #expect(rig.spy.compileCount == 0 && rig.spy.loadCount == 0, "set up beside a recording")

        rig.downloadGate.send(true)
        rig.takeGate.send(true)
        await rig.settled()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(server.requests.count == 1)
        #expect(log.phases == ["notInstalled", "downloading", "preparing", "installed"])
    }

    @Test func aTakeThatStartsWhileUnpackingStopsItAndItStartsOverAfterwards() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let gate = ModelInstallGate()
        gate.set(isOpen: true)
        // The free-space check is the last thing before the first entry.
        let checks = OSAllocatedUnfairLock(initialState: 0)
        rig.spy.set {
            $0.available = {
                if checks.withLock({ $0 += 1; return $0 }) == 1 { gate.set(isOpen: false) }
                return 1 << 50
            }
        }
        let installer = ModelInstaller(store: rig.store, gate: gate, environment: rig.spy.environment)
        let staging = try stage(rig)
        let origin = ModelArchiveOrigin.catalog(rig.entry)

        let install = Task { try await installer.install(stagedIn: staging, from: origin) }
        await waitUntil("the unpacking to stop") { gate.waiterCount == 1 }

        #expect(rig.names(staging.lastPathComponent) == ["archive.aar"], "partial files left, or the archive lost")
        #expect(rig.spy.compileCount == 0)
        gate.set(isOpen: true)
        #expect(try await install.value.reference == rig.entry.reference)
        #expect(checks.withLock { $0 } == 3, "two attempts to unpack, one compile")
    }

    @Test func aTakeThatStartsJustBeforeTheCompileHoldsItBack() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let gate = ModelInstallGate()
        gate.set(isOpen: true)
        // The second free-space check belongs to the compile.
        let checks = OSAllocatedUnfairLock(initialState: 0)
        rig.spy.set {
            $0.available = {
                if checks.withLock({ $0 += 1; return $0 }) == 2 { gate.set(isOpen: false) }
                return 1 << 50
            }
        }
        let installer = ModelInstaller(store: rig.store, gate: gate, environment: rig.spy.environment)
        let staging = try stage(rig)
        let origin = ModelArchiveOrigin.catalog(rig.entry)

        let install = Task { try await installer.install(stagedIn: staging, from: origin) }
        await waitUntil("the compile to wait") { gate.waiterCount == 1 }
        #expect(rig.names(staging.lastPathComponent) == ["archive.aar", "model.mlpackage"])
        #expect(rig.spy.compileCount == 0)
        gate.set(isOpen: true)
        _ = try await install.value
        #expect(rig.spy.compileCount == 1)
    }

    /// Core ML can't be interrupted: the compile ends by itself, and nothing
    /// follows it until the take does.
    @Test func aTakeThatStartsDuringTheCompileStopsTheNextStep() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let compile = HoldPoint()
        rig.spy.set { $0.beforeCompile = { await compile.pass() } }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the compile") { compile.arrivals == 1 }

        rig.takeGate.send(false)
        compile.open()
        let staging = try #require(rig.names()?.first { $0.hasPrefix(ModelStore.stagingPrefix) })
        await waitUntil("the compile to finish", timeout: ModelInstallRig.coreMLTimeout) { rig.names(staging)?.contains("model.mlmodelc") == true }
        await settle()
        #expect(rig.receipt() == nil)
        #expect(rig.spy.loadCount == 0)
        #expect(rig.manager.state == .preparing)

        rig.takeGate.send(true)
        await rig.settled()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.spy.compileCount == 1, "the finished compile was thrown away")
    }

    @Test func aTakeThatStartsAfterTheCommitHoldsBackTheWarmUp() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let gate = ModelInstallGate()
        gate.set(isOpen: true)
        // The receipt's date is read inside the commit.
        rig.spy.set { $0.onNow = { gate.set(isOpen: false) } }
        let installer = ModelInstaller(store: rig.store, gate: gate, environment: rig.spy.environment)
        let staging = try stage(rig)
        let origin = ModelArchiveOrigin.catalog(rig.entry)

        let install = Task { try await installer.install(stagedIn: staging, from: origin) }
        await waitUntil("the commit", timeout: ModelInstallRig.coreMLTimeout) { gate.waiterCount == 1 }

        #expect(rig.receipt() != nil)
        #expect(rig.receipt()?.warmedOnOSBuild == nil, "quitting now would lose the warm-up for good")
        #expect(rig.spy.loadCount == 0)
        gate.set(isOpen: true)
        _ = try await install.value
        #expect(rig.spy.loadCount == 1)
    }

    /// The model is loaded, and the take starts before the first prediction.
    /// Holding the model until the take ended would keep all its memory beside
    /// the recording, however long that is.
    @Test func aTakeThatStartsDuringTheLoadReleasesTheModelAndLoadsAgainAfterwards() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let gate = ModelInstallGate()
        gate.set(isOpen: true)
        let predictions = PredictionHold()
        let spy = rig.spy
        spy.set {
            $0.predictionCall = predictions.call
            $0.beforeLoad = { _ in if spy.loadCount == 1 { gate.set(isOpen: false) } }
        }
        let installer = ModelInstaller(store: rig.store, gate: gate, environment: spy.environment)
        let staging = try stage(rig)
        let origin = ModelArchiveOrigin.catalog(rig.entry)

        let install = Task { try await installer.install(stagedIn: staging, from: origin) }
        await waitUntil("the step to wait for the take", timeout: ModelInstallRig.coreMLTimeout) {
            spy.loadCount == 1 && gate.waiterCount == 1
        }
        await waitUntil("the model to be released") { spy.modelsAlive == 0 }
        #expect(predictions.calls == 0, "a prediction ran beside the take")

        gate.set(isOpen: true)
        #expect(try await install.value.reference == rig.entry.reference)
        #expect(spy.loadCount == 2)
        #expect(predictions.calls == 1)
    }

    @Test func anInstallCancelledWhileItWaitsToLoadAgainKeepsNothing() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let gate = ModelInstallGate()
        gate.set(isOpen: true)
        rig.spy.set { $0.beforeLoad = { _ in gate.set(isOpen: false) } }
        let installer = ModelInstaller(store: rig.store, gate: gate, environment: rig.spy.environment)
        let staging = try stage(rig)
        let origin = ModelArchiveOrigin.catalog(rig.entry)

        let install = Task { try await installer.install(stagedIn: staging, from: origin) }
        await waitUntil("the load to finish", timeout: ModelInstallRig.coreMLTimeout) {
            rig.spy.loadCount == 1 && gate.waiterCount == 1
        }
        install.cancel()
        await #expect(throws: ModelInstallError.cancelled) { try await install.value }
        #expect(rig.receipt() == nil, "an unproven model was kept")
    }

    /// The last step of a replacement deletes the old version: a hundred
    /// megabytes or more, on the disk a take is being written to.
    @Test func theOldVersionIsDeletedOnlyOnceTheTakeIsOver() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let old = try rig.harness.temp.install(ModelFixtures.receipt(for: ModelFixtures.entry(version: "0.9.0")))
        let gate = ModelInstallGate()
        gate.set(isOpen: true)
        rig.spy.set {
            $0.predictionCall = { _, options in
                gate.set(isOpen: false)
                return try MLDictionaryFeatureProvider(dictionary: options.outputBackings)
            }
        }
        let installer = ModelInstaller(store: rig.store, gate: gate, environment: rig.spy.environment)
        let staging = try stage(rig)
        let origin = ModelArchiveOrigin.catalog(rig.entry)

        let install = Task { try await installer.install(stagedIn: staging, from: origin) }
        await waitUntil("the warm-up", timeout: ModelInstallRig.coreMLTimeout) { gate.waiterCount == 1 }
        #expect(FileManager.default.fileExists(atPath: old.directory.path))
        gate.set(isOpen: true)
        _ = try await install.value
        #expect(!FileManager.default.fileExists(atPath: old.directory.path))
    }

    // MARK: - Delays and machine conditions

    /// After a launch and with no take before it, nothing is owed.
    @Test func aDownloadTheUserStartsRightAfterLaunchIsNotDelayed() async throws {
        let rig = try ModelInstallRig(policy: StemsRunPolicy())
        defer { rig.cleanup() }
        await rig.install()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
        #expect(rig.clock.now == 0)
    }

    @Test func anInstallWaitsOutTheDelayAfterATake() async throws {
        let rig = try ModelInstallRig(isGateOpen: false, policy: StemsRunPolicy())
        defer { rig.cleanup() }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the download") { rig.manager.state == .preparing }

        rig.takeGate.send(true)
        await waitUntil("the delay to start") { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 4.9)
        await settle()
        #expect(rig.spy.compileCount == 0)
        #expect(rig.manager.state == .preparing)
        rig.clock.advance(by: 0.1)
        await rig.settled()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
    }

    @Test func memoryPressureHoldsAnInstallBackAndBatteryDoesNot() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.launch()
        rig.manager.setMachinePauseReasons([.memoryPressure, .battery])
        rig.manager.startDownload(rig.entry)
        await waitUntil("the download") { rig.manager.state == .preparing }
        await settle()
        #expect(rig.spy.compileCount == 0)

        rig.manager.setMachinePauseReasons([.battery, .lowPowerMode])
        await rig.settled()
        #expect(rig.manager.state == .installed(version: "1.0.0"))
    }

    @Test func noLoadStartsForAJobWhileTheGateIsClosed() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        let ready = try #require(rig.manager.readyModel)
        rig.takeGate.send(false)
        let loadModel = rig.manager.loader(for: ready)
        let run = Task.detached { () -> Bool in
            do { _ = try await loadModel(); return false } catch { return error is CancellationError }
        }
        await settle()
        #expect(rig.spy.loadCount == 1)
        run.cancel()
        #expect(await run.value)
    }

    /// The archive may wait on disk for hours; what is installed is what is
    /// there when the take ends, so that is what is checked.
    @Test func anArchiveChangedWhileItWaitedIsRefused() async throws {
        let rig = try ModelInstallRig(isGateOpen: false)
        defer { rig.cleanup() }
        await rig.launch()
        rig.manager.startDownload(rig.entry)
        await waitUntil("the download") { rig.manager.state == .preparing }
        let staging = try #require(rig.names()?.first { $0.hasPrefix(ModelStore.stagingPrefix) })
        var bytes = rig.harness.payload
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: rig.store.root.appending(path: "\(staging)/archive.aar"))

        rig.takeGate.send(true)
        await rig.settled()

        #expect(rig.manager.state == .failed(.integrity))
        #expect(rig.spy.compileCount == 0)
    }
}

/// The gate by itself.
@MainActor
struct ModelInstallGateTests {

    @Test func itIsClosedUntilToldOtherwiseAndReleasesEveryWaiter() async throws {
        let gate = ModelInstallGate()
        #expect(!gate.isOpen)
        let waits = (0..<5).map { _ in Task { try await gate.waitUntilOpen() } }
        await waitUntil("the waiters") { gate.waiterCount == 5 }
        gate.set(isOpen: false)
        #expect(gate.waiterCount == 5)
        gate.set(isOpen: true)
        for wait in waits { try await wait.value }
        try await gate.waitUntilOpen()
    }

    /// The take that ends and the next one that starts, before the installer's
    /// queue got round to the waiter. This test and the waiter share the main
    /// actor, so the waiter can't run between the two.
    @Test func anOpeningThatIsOverBeforeTheWaiterRunsLetsNothingThrough() async throws {
        let gate = ModelInstallGate()
        final class Passed { var value = false }
        let passed = Passed()
        let wait = Task {
            try await gate.waitUntilOpen()
            passed.value = true
        }
        await waitUntil("the waiter") { gate.waiterCount == 1 }

        for _ in 0..<3 {
            gate.set(isOpen: true)
            gate.set(isOpen: false)
            await waitUntil("the waiter to have run") { passed.value || gate.waiterCount == 1 }
            #expect(!passed.value, "a step started beside a take")
        }
        gate.set(isOpen: true)
        try await wait.value
    }

    @Test func aCancelledWaitEndsAndLeavesNoWaiter() async throws {
        let gate = ModelInstallGate()
        let wait = Task { try await gate.waitUntilOpen() }
        await waitUntil("the waiter") { gate.waiterCount == 1 }
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
        #expect(gate.waiterCount == 0)
        // Cancelled before it asks, with the gate open.
        gate.set(isOpen: true)
        let late = Task { withUnsafeCurrentTask { $0?.cancel() }; try await gate.waitUntilOpen() }
        await #expect(throws: CancellationError.self) { try await late.value }
    }

    @Test func afterShutDownItNeverOpens() {
        let gate = ModelInstallGate()
        gate.set(isOpen: true)
        gate.shutDown()
        gate.set(isOpen: true)
        #expect(!gate.isOpen)
    }

    /// Opening, closing and cancelling from different threads, for the Thread
    /// Sanitizer: every wait ends, exactly once.
    @Test func waitsCancellationsAndFlipsDoNotRace() async {
        let gate = ModelInstallGate()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for i in 0..<2000 { gate.set(isOpen: i.isMultiple(of: 2)) } }
            for i in 0..<200 {
                group.addTask {
                    let wait = Task { try? await gate.waitUntilOpen() }
                    if i.isMultiple(of: 2) { wait.cancel() }
                    if i.isMultiple(of: 5) { gate.set(isOpen: true) }
                    await wait.value
                }
            }
            group.addTask { for _ in 0..<200 { await Task.yield() }; gate.set(isOpen: true) }
            // The flipper may end closed after the last opening: keep opening
            // until every wait is through.
            group.addTask { while gate.waiterCount > 0 || !gate.isOpen { gate.set(isOpen: true); await Task.yield() } }
            await group.waitForAll()
        }
        #expect(gate.waiterCount == 0)
    }
}

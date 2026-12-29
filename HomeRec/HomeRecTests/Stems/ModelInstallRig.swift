//
//  ModelInstallRig.swift
//  HomeRecTests
//
//  The model manager over everything real that fits in a test: the real
//  downloader against the stub server, the real store in a temporary folder,
//  the real extractor, and Core ML itself on the committed stand-in models
//  (CPU only). Only the recorder's gate, the macOS build and the free space
//  are scripted; compiling and loading are real, and recorded, unless a test
//  replaces them.
//

import Combine
import CoreML
import Foundation
import os
import Testing
@testable import HomeRec

/// Records what the installer asked Core ML to do, and lets a test act at
/// those points or replace them.
nonisolated final class InstallSpy: Sendable {
    struct Call: Sendable, Equatable {
        var url: URL
        var isMainThread: Bool
        var queue: String
        var priority: TaskPriority
    }

    struct State {
        var compiles: [Call] = []
        var loads: [Call] = []
        var beforeCompile: (@Sendable () async throws -> Void)?
        var afterCompile: (@Sendable () async throws -> Void)?
        var beforeLoad: (@Sendable (URL) async throws -> Void)?
        var osBuild = "25A100"
        var families = StemModelFamily.shipped
        var available: @Sendable () -> Int64? = { 1 << 50 }
        var onNow: (@Sendable () -> Void)?
        /// Read when an environment is made. Nil: Core ML itself.
        var predictionCall: CoreMLSeparationEngine.PredictionCall?
        var loaded: [WeakModel] = []
    }

    /// A model handed out, without keeping it alive.
    final class WeakModel: @unchecked Sendable {
        private weak var model: MLModel?
        init(_ model: MLModel) { self.model = model }
        var isAlive: Bool { model != nil }
    }

    let state = OSAllocatedUnfairLock(uncheckedState: State())

    var compileCount: Int { state.withLock { $0.compiles.count } }
    var loadCount: Int { state.withLock { $0.loads.count } }
    /// Loaded models that still take up memory.
    var modelsAlive: Int { state.withLock { $0.loaded.filter(\.isAlive).count } }
    var compiles: [Call] { state.withLock { $0.compiles } }
    var loads: [Call] { state.withLock { $0.loads } }

    func set(_ change: @Sendable (inout State) -> Void) { state.withLock { change(&$0) } }

    private static func call(_ url: URL) -> Call {
        Call(url: url, isMainThread: pthread_main_np() != 0,
             queue: String(cString: __dispatch_queue_get_label(nil)), priority: Task.currentPriority)
    }

    // Methods, not closures: a closure literal would run on the concurrency
    // pool, and these record the queue they are called on.
    private func compile(_ package: URL, to destination: URL) async throws {
        let call = Self.call(package)
        let (before, after) = state.withLock { state in
            state.compiles.append(call)
            return (state.beforeCompile, state.afterCompile)
        }
        try await before?()
        try await ModelInstallEnvironment.compileWithCoreML(package, to: destination)
        try await after?()
    }

    private func load(_ compiled: URL, units: StemComputeUnits) async throws -> sending MLModel {
        let call = Self.call(compiled)
        let before = state.withLock { state in
            state.loads.append(call)
            return state.beforeLoad
        }
        try await before?(compiled)
        let model = try await ModelInstallEnvironment.loadWithCoreML(compiled, units: units)
        let reference = WeakModel(model)
        state.withLock { $0.loaded.append(reference) }
        return model
    }

    var environment: ModelInstallEnvironment {
        var environment = ModelInstallEnvironment.live
        environment.computeUnits = .cpuOnly
        environment.families = state.withLock { $0.families }
        environment.compile = compile
        environment.load = load
        environment.predictionCall = state.withLock { $0.predictionCall }
        environment.availableBytes = { [self] _ in state.withLock { $0.available }() }
        environment.osBuild = { [self] in state.withLock { $0.osBuild } }
        environment.now = { [self] in
            state.withLock { $0.onNow }?()
            return ModelFixtures.fixedDate
        }
        return environment
    }
}

/// Every state a manager published, in order.
@MainActor
final class StateLog {
    private(set) var states: [ModelInstallState] = []
    private var cancellable: AnyCancellable?

    init(_ manager: ModelManager) {
        cancellable = manager.statePublisher.sink { [weak self, weak manager] state in
            #expect(manager?.state == state, "the property lags the publisher")
            self?.states.append(state)
        }
    }

    /// The states with the download's byte counts folded into one.
    var phases: [String] {
        var result: [String] = []
        for state in states {
            let name = switch state {
            case .waitingForRecording: "waiting"
            case .downloading: "downloading"
            case .preparing: "preparing"
            case .installed: "installed"
            case .notInstalled: "notInstalled"
            case .unavailable: "unavailable"
            case .failed: "failed"
            }
            if result.last != name { result.append(name) }
        }
        return result
    }
}

@MainActor
final class ModelInstallRig {
    let harness: DownloadHarness
    let spy = InstallSpy()
    let takeGate: CurrentValueSubject<Bool, Never>
    /// Whether no recording's file is open, for the start of a download. Apart
    /// from `takeGate`, which holds the steps after it: most tests of those
    /// begin with a download that isn't in question.
    let downloadGate = CurrentValueSubject<Bool, Never>(true)
    let center = NotificationCenter()
    let clock = ManualPollClock()
    /// No delays unless a test is about them; the clock above never moves by
    /// itself.
    var policy = StemsRunPolicy(delayAtLaunch: 0, delayAfterTake: 0)
    var isModelInUse = false
    var manager: ModelManager!
    /// For any wait on a real compile or load: CI's runner has about three
    /// cores and takes many times longer over one than a developer's Mac.
    nonisolated static let coreMLTimeout: Duration = .seconds(30)

    /// - Parameters:
    ///   - standIn: the archive the server has and the catalog pins.
    ///   - handler: how the server answers; serves the archive by default.
    ///   - policy: the delays of the managers it makes.
    ///   - families: the kinds of model this build runs; the entry has the
    ///     contract of the first.
    init(_ standIn: String = "identity", isGateOpen: Bool = true, policy: StemsRunPolicy? = nil,
         families: [StemModelFamily] = StemModelFamily.shipped, handler: StubServer.Handler? = nil) throws {
        if let policy { self.policy = policy }
        let payload = try Data(contentsOf: StemFixtures.url(of: "standin-\(standIn).aar"))
        harness = DownloadHarness(payload: payload, contract: families[0].id, handler: handler)
        takeGate = CurrentValueSubject(isGateOpen)
        spy.set { $0.families = families }
        manager = makeManager(supported: Set(families.map(\.id)))
    }

    var store: ModelStore { harness.store }
    var entry: ModelEntry { harness.entry }
    var versionDirectory: URL { store.root.appending(path: "\(entry.id)/\(entry.version)") }

    /// A manager over the same store, as the next launch would build it.
    func makeManager(store: ModelStore? = nil, catalog: ModelCatalog? = nil,
                     supported: Set<String> = ModelContract.supported, wantsModel: Bool = true) -> ModelManager {
        let manager = ModelManager(
            store: store ?? harness.store, catalog: catalog ?? harness.catalog,
            downloader: harness.downloader(), supported: supported, environment: spy.environment,
            notificationCenter: center, wantsModel: wantsModel, policy: policy, clock: clock, uptime: { [clock] in clock.now },
            isModelInUse: { [weak self] in self?.isModelInUse ?? false })
        manager.bind(recordingGate: takeGate.eraseToAnyPublisher())
        manager.bind(downloadGate: downloadGate.eraseToAnyPublisher(), isQuitting: { false })
        return manager
    }

    /// Starts `manager` and waits until it knows what is installed.
    func launch(_ manager: ModelManager? = nil) async {
        let manager = manager ?? self.manager!
        manager.start()
        await waitUntil("the store to be read") { manager.isStateKnown }
    }

    /// Replaces the manager with one that has launched over the same store.
    func relaunch(catalog: ModelCatalog? = nil, supported: Set<String> = ModelContract.supported) async {
        manager = makeManager(catalog: catalog, supported: supported)
        await launch()
        await settled()
    }

    /// Launches, downloads and waits for the end.
    func install() async {
        await launch()
        manager.startDownload(entry)
        await settled()
    }

    func settled(_ manager: ModelManager? = nil) async {
        let manager = manager ?? self.manager!
        await waitUntil("the install to end", timeout: Self.coreMLTimeout) {
            switch manager.state {
            case .waitingForRecording, .downloading, .preparing: false
            default: true
            }
        }
    }

    /// Names under a directory of the store, or nil if it doesn't exist.
    func names(_ path: String = "") -> Set<String>? {
        let url = path.isEmpty ? store.root : store.root.appending(path: path)
        return (try? FileManager.default.contentsOfDirectory(atPath: url.path)).map(Set.init)
    }

    func receipt() -> ModelReceipt? { ModelStore.readReceipt(in: versionDirectory) }

    /// Makes the installed compiled model unloadable, as a bad disk block or
    /// an OS that no longer reads its format would.
    func damageCompiledModel(in directory: URL? = nil) throws {
        let compiled = (directory ?? versionDirectory).appending(path: ModelStore.compiledName)
        let files = FileManager.default.enumerator(at: compiled, includingPropertiesForKeys: [.isRegularFileKey])
        while let file = files?.nextObject() as? URL {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                try Data("damaged".utf8).write(to: file)
            }
        }
    }

    func cleanup() {
        manager.cancel()
        harness.cleanup()
    }
}

/// Holds whoever waits on it until it is opened, from any isolation, and
/// counts arrivals. Ignores cancellation, like the Core ML calls it stands in
/// for.
nonisolated final class HoldPoint: Sendable {
    private struct State {
        var isOpen = false
        var arrivals = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var arrivals: Int { state.withLock { $0.arrivals } }

    func pass() async {
        await withCheckedContinuation { continuation in
            let passes = state.withLock { state -> Bool in
                state.arrivals += 1
                if !state.isOpen { state.waiting.append(continuation) }
                return state.isOpen
            }
            if passes { continuation.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            state.isOpen = true
            defer { state.waiting.removeAll() }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }
}

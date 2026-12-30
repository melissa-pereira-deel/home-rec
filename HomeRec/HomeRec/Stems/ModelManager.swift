//
//  ModelManager.swift
//  HomeRec
//
//  The one owner of the separation model's state: what is installed, what an
//  install is doing, and why the last one failed. The Settings row binds to it,
//  the stems queue asks it whether a model is ready, and the engine loads
//  through it. `ModelInstaller` does the work; nothing here touches the disk.
//
//  Transitions:
//
//      launch            → installed(v)    a usable model is in the store
//                        → preparing       the same, not yet warmed on this
//                                          macOS build; then installed(v).
//                                          With Stems off it is `installed`
//                                          but not ready, and `preparing`
//                                          comes when Stems is turned on
//                        → notInstalled    nothing installed, something offered
//                        → unavailable     nothing installed, nothing offered
//                        → failed(other)   the store could not be read; asked
//                                          again at the next `refresh`
//      startDownload     → downloading → preparing → installed(v)
//                        → waitingForRecording, then the same: a take's file
//                          is open
//      a local archive   → preparing → installed(v)            (Debug only)
//      any step fails    → failed(reason)
//      cancel            → notInstalled, at once; or, if a usable model was
//                          there before, installed(v) as soon as the
//                          cancelled work has let go of Core ML
//      installed(v) whose model will not load, even recompiled, or that
//      returns NaN after an OS update
//                        → failed(other); the files stay, and are tried again
//                          at the next launch
//      installed(v) whose model is proved wrong (it breaks its contract, or
//      returns NaN the first time it runs)
//                        → failed(other), and the model is deleted
//      installed(v) whose folder was deleted by hand
//                        → notInstalled, or unavailable
//
//  A failure or a cancel never takes away a model that was already usable. If a
//  replacement for it fails, the state goes back to `installed`, and the
//  reason stays in `lastInstallFailure`.
//
//  Cancelling. A download stops promptly. A Core ML compile can't be stopped,
//  so the state changes at once and the compile finishes unseen; whatever it
//  produced is deleted. A new install may be started meanwhile: it downloads
//  straight away, and waits for the old one to clean up before it prepares.
//  With a usable model already there, `installed` would invite the next job to
//  load it beside the one the cancelled work still holds. The state then stays
//  `preparing` until that work has returned: at most one Core ML call, and
//  nothing at all while it only waits.
//
//  Timing. A download pressed while a take is open waits until the recorder
//  says that its file is closed, and for nothing else; one that has begun goes
//  on beside the next take. `ModelInstallGateKeeper` holds every step after it
//  back during a take, for a few seconds after it, and while the Mac is short of
//  memory, hot or asleep. The delay after launch applies only to the warm-up an
//  OS update makes necessary, which nobody is waiting for; a download the user
//  starts then isn't held up by it.
//
//  Quit and updates never wait for any of this: nothing here is registered
//  with either gate. On `willTerminate` the download is told to stop and no
//  further step may start; what is left on disk is swept at the next launch.
//  A quit that has a take to close announces it closed like any other, so
//  every download also asks whether the app is quitting, right before its
//  first request.
//

import AppKit
import Combine
import CoreML
import Foundation

@MainActor
final class ModelManager: ObservableObject, ModelInstalling {

    /// Nil until the store has been read at launch.
    private let subject = CurrentValueSubject<ModelInstallState?, Never>(nil)

    private let catalog: ModelCatalog
    private let supported: Set<String>
    private let downloader: any ModelDownloading
    private let gate: ModelInstallGate
    private let gateKeeper: ModelInstallGateKeeper
    /// Open while no take's file is, for the start of a download.
    private let downloadGate = ModelInstallGate()
    private var isQuitting: @MainActor () -> Bool = { false }
    private let installer: ModelInstaller
    private let isModelInUse: @MainActor () -> Bool
    private let notificationCenter: NotificationCenter

    private var gateCancellable: AnyCancellable?
    private var downloadGateCancellable: AnyCancellable?
    private var terminationObserver: (any NSObjectProtocol)?
    private var isStarted = false
    private var isTerminating = false

    private enum OperationKind {
        case install
        /// Warming a model that was already installed.
        case warmUp
    }

    private struct Operation {
        let id: UUID
        let kind: OperationKind
        let task: Task<Void, Never>
    }

    /// The operation the state describes. Work that outlives a cancel no
    /// longer matches it, and its results are dropped.
    private var current: Operation?
    /// The last operation begun and all before it, finished or not. The next one
    /// prepares only after them, so two never write the same folders.
    private var lastTask: Task<Void, Never>?
    /// The usable model on disk, whatever the state shows. During an install
    /// it is the one that was there before.
    private var usable: ReadyStemModel?
    private var pendingLocalArchive: LocalModelArchive?
    /// `usable` has not been warmed on this macOS build, and is kept from jobs
    /// until it is: the warm-up waits for Stems to be on.
    private var owesWarmUp = false
    /// The store could not be read at launch, so `.failed` stands for "not
    /// known" and gives way to whatever the next reading finds.
    private var isStoreUnread = false
    /// Whether Stems is on, so that the model is about to be used.
    private(set) var wantsModel: Bool

    /// The most recent install failure, kept after the state has moved on, for
    /// the support report. In memory only: it starts empty at each launch.
    private(set) var lastInstallFailure: ModelInstallFailure?

    /// Reads and creates nothing; `start()` does the first read.
    ///
    /// - Parameters:
    ///   - wantsModel: whether Stems is on; see `setWantsModel`.
    ///   - policy: the delays after launch and after a take.
    ///   - clock: waits out those delays. Must run on the same time as `uptime`.
    ///   - uptime: the runner's and the machine-state policy's own.
    ///   - isModelInUse: whether a separation may be using the installed model.
    ///     A local archive, which can replace it, is refused while it is.
    init(
        store: ModelStore,
        catalog: ModelCatalog,
        downloader: any ModelDownloading,
        supported: Set<String> = ModelContract.supported,
        environment: ModelInstallEnvironment = .live,
        notificationCenter: NotificationCenter = .default,
        wantsModel: Bool = true,
        policy: StemsRunPolicy = StemsRunPolicy(),
        clock: any PollClock = SystemPollClock(),
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        isModelInUse: @escaping @MainActor () -> Bool = { false }
    ) {
        self.catalog = catalog
        self.supported = supported
        self.downloader = downloader
        self.isModelInUse = isModelInUse
        self.notificationCenter = notificationCenter
        self.wantsModel = wantsModel
        gate = ModelInstallGate()
        gateKeeper = ModelInstallGateKeeper(gate: gate, policy: policy, clock: clock, uptime: uptime)
        installer = ModelInstaller(store: store, gate: gate, environment: environment)
        terminationObserver = notificationCenter.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            // AppKit posts it on the main thread, synchronously, before exit.
            MainActor.assumeIsolated { self?.applicationWillTerminate() }
        }
    }

    isolated deinit {
        if let terminationObserver { notificationCenter.removeObserver(terminationObserver) }
    }

    // MARK: - Wiring

    /// Subscribes to the recorder's gate: no step of an install, and no model
    /// load, starts while it is closed or within the policy's delay after it
    /// reopens. Pass
    /// `RecorderViewModel.allowsProcessTerminationPublisher` as it is, with no
    /// `receive(on:)`, which would let a step start after a take had. Until
    /// the first value the gate is closed.
    func bind(recordingGate: AnyPublisher<Bool, Never>) {
        gateCancellable = recordingGate.sink { [gateKeeper] isOpen in
            MainActor.assumeIsolated { gateKeeper.recordingGateChanged(isOpen: isOpen) }
        }
    }

    /// Subscribes the start of a download to the recorder's gate: a take's file
    /// closed is all it waits for. Pass the same publisher as to
    /// `bind(recordingGate:)`, as it is. Until the first value the gate is
    /// closed.
    ///
    /// - Parameter isQuitting: whether the app is quitting. A take that Quit
    ///   closes opens the gate too, and must not start anything.
    func bind(downloadGate publisher: AnyPublisher<Bool, Never>, isQuitting: @escaping @MainActor () -> Bool) {
        self.isQuitting = isQuitting
        downloadGateCancellable = publisher.sink { [downloadGate] in downloadGate.set(isOpen: $0) }
    }

    /// Every machine condition in force, as `StemsMachineStatePolicy` reports
    /// them to the runner. Memory pressure, heat and sleep hold every step of
    /// an install and every model load back, like a take does; the other
    /// reasons are ignored here.
    func setMachinePauseReasons(_ reasons: Set<StemsPauseReason>) {
        gateKeeper.setMachinePauseReasons(reasons)
    }

    /// Stems was turned on or off.
    ///
    /// While it is off, a model that an OS update left cold stays cold: the
    /// warm-up loads hundreds of megabytes, for nobody. It is done when Stems
    /// is turned on, and no job gets the model before that. An install isn't
    /// affected; the user asked for it.
    func setWantsModel(_ wanted: Bool) {
        wantsModel = wanted
        if current == nil, subject.value != nil { startOwedWarmUp() }
    }

    /// Whether a step of an install, or a model load, could start now: no take
    /// is open, none has just ended, and no machine state forbids it.
    var mayStartWork: Bool { gate.isOpen }

    /// Whether a download could start now: no take's file is open, and the app
    /// isn't quitting.
    var mayStartDownload: Bool { downloadGate.isOpen && !isQuitting() }

    /// Sweeps the store and reads what is installed, off the main actor. Call
    /// once, after `bind`.
    ///
    /// Until it has answered, `state` is `.unavailable`, `isModelInstalled` and
    /// `isModelReady` are false and `statePublisher` is silent, so nothing that reacts to a
    /// missing model (the queue clears itself) can mistake "not read yet" for
    /// it.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        gateKeeper.launched()
        let (installer, catalog, supported) = (installer, catalog, supported)
        lastTask = Task(priority: .utility) {
            do throws(ModelInstallError) {
                let found = try await installer.launch(catalog: catalog, supported: supported)
                guard !isTerminating else { return }
                adopt(found)
                settle()
            } catch {
                guard !isTerminating else { return }
                // Not `notInstalled`: that would drop the queue's jobs. The
                // next `refresh` asks again.
                isStoreUnread = true
                publish(.failed(.notWorking))
                startPendingLocalArchive()
            }
        }
    }

    // MARK: - State

    var state: ModelInstallState { subject.value ?? .unavailable }

    /// Whether the store has been read, so that `state` means something.
    var isStateKnown: Bool { subject.value != nil }

    /// The current state followed by every change, without repeats. Silent
    /// until the store has been read at launch. `state` already holds a value
    /// when it is delivered.
    var statePublisher: AnyPublisher<ModelInstallState, Never> {
        subject.compactMap { $0 }.removeDuplicates().eraseToAnyPublisher()
    }

    var offeredEntry: ModelEntry? { catalog.recommended(supported: supported) }

    /// The installed model and its contract: non-nil exactly while the state
    /// is `.installed` and the model is warm. Everything needed to build an
    /// engine.
    var readyModel: ReadyStemModel? {
        if case .installed = subject.value, !owesWarmUp { return usable }
        return nil
    }

    /// Whether an attempt may start now, for the queue's `isModelReady`.
    /// False beside `.installed` only while Stems is off and the model cold.
    var isModelReady: Bool { readyModel != nil }

    /// Whether a usable model is on this Mac. Also true while that model is
    /// being warmed after an OS update or a replacement for it is being
    /// prepared: it is not ready then, but it will be. False for a model that
    /// would not load in this launch.
    var isModelInstalled: Bool { usable != nil }

    /// Whether a recording that ends now is worth queueing: a model is here,
    /// or was asked for and is being set up, or failed to be and can be tried
    /// again. An in-memory read, made as a recording stops.
    var isModelInstalledOrAskedFor: Bool { isModelInstalled || state.isSetupUnfinished }

    /// For the support report: the installed model, or the one offered when
    /// none is.
    var modelReference: String? { usable?.reference ?? offeredEntry?.reference }

    private func publish(_ state: ModelInstallState) {
        guard subject.value != state else { return }
        objectWillChange.send()
        subject.send(state)
    }

    /// The state with nothing in progress.
    private var settledState: ModelInstallState { catalog.launchState(installed: usable?.installed, supported: supported) }

    private func settle(failure: ModelInstallFailure? = nil) {
        current = nil
        // From here on a failure is the operation's own, and stays on show.
        isStoreUnread = false
        if let failure { lastInstallFailure = failure }
        if startOwedWarmUp() { return }
        if let failure, usable == nil {
            publish(.failed(failure))
        } else {
            publish(settledState)
        }
        startPendingLocalArchive()
    }

    /// Makes what the store holds the usable model. One that turns up cold
    /// (at launch after an OS update, or put back in the Finder) owes its
    /// warm-up. One that was in use already keeps its standing, so a warm-up
    /// the user cancelled isn't started again by a look at the store.
    private func adopt(_ found: ReadyStemModel?) {
        if found?.compiledURL != usable?.compiledURL {
            owesWarmUp = found.map(installer.needsWarmUp) ?? false
        }
        usable = found
    }

    /// Returns false if there is nothing to warm, or nobody wants it.
    @discardableResult
    private func startOwedWarmUp() -> Bool {
        guard wantsModel, owesWarmUp, let usable, !isTerminating else { return false }
        owesWarmUp = false
        rewarm(usable)
        return true
    }

    // MARK: - Operations

    /// Starts an operation and makes it the current one. `body` gets its id,
    /// and the operation before it to wait for.
    private func begin(_ kind: OperationKind, showing initial: ModelInstallState,
                       _ body: @escaping @MainActor (_ id: UUID, _ previous: Task<Void, Never>?) async -> Void) {
        let id = UUID()
        let previous = lastTask
        // At `.utility`, never inherited from the click that started it: Core
        // ML would take that priority too, beside whatever take comes next.
        let task = Task(priority: .utility) { await body(id, previous) }
        current = Operation(id: id, kind: kind, task: task)
        // Both: a download that fails, or is cancelled, ends without waiting
        // for `previous`, which may still be in Core ML with a model to delete.
        lastTask = Task(priority: .utility) {
            await previous?.value
            await task.value
        }
        publish(initial)
    }

    private func isCurrent(_ id: UUID) -> Bool { current?.id == id }

    func startDownload(_ entry: ModelEntry) {
        guard !isTerminating, canStartDownload,
              catalog.entry(id: entry.id, version: entry.version, supported: supported) == entry else { return }
        let (installer, catalog, supported, downloader) = (installer, catalog, supported, downloader)
        let atStart = ModelInstallState.downloading(received: 0, total: entry.archiveBytes)
        // Decided at the click: one that finds no take open has begun, and a
        // take that starts next doesn't hold it.
        let waits = !mayStartDownload
        begin(.install, showing: waits ? .waitingForRecording : atStart) { id, previous in
            // Off can arrive in the same turn as Download, before this task
            // starts. Settled here too, because `cancel` leaves that to the
            // operation when there is a model to use.
            guard self.isCurrent(id), !Task.isCancelled else { return self.failed(id, nil) }
            let permit: ModelDownloadPermit
            do throws(ModelInstallError) {
                permit = try await installer.permit(for: entry, in: catalog, supported: supported)
            } catch {
                return self.failed(id, error.installFailureWithoutArchive)
            }
            if waits {
                do { try await self.downloadGate.waitUntilOpen() } catch { return self.failed(id, nil) }
            }
            guard self.isCurrent(id), !Task.isCancelled else { return self.failed(id, nil) }
            // Asked for a download that didn't wait as well: Quit may have come
            // while the agreement was written down, and `willTerminate` cancels
            // only what is in flight. The state stays as it is, and Off works.
            guard !self.isQuitting(), !self.isTerminating else { return }
            if waits {
                self.publish(atStart)
                // Publishing can synchronously trigger Off.
                guard self.isCurrent(id), !Task.isCancelled else { return self.failed(id, nil) }
            }
            let archive: DownloadedModelArchive
            do throws(ModelDownloadError) {
                archive = try await downloader.download(permit) { [weak self] progress in
                    guard let self, self.isCurrent(id) else { return }
                    self.publish(progress.installState)
                }
            } catch {
                // Logged, and its files deleted, by the downloader.
                return self.failed(id, error.installFailure)
            }
            if self.isCurrent(id) { self.publish(.preparing) }
            await previous?.value
            await self.install(stagedIn: archive.staging, from: .catalog(entry), as: id)
        }
    }

    private var canStartDownload: Bool {
        switch subject.value {
        case .notInstalled, .failed: true
        case .unavailable, .waitingForRecording, .downloading, .preparing, .installed, nil: false
        }
    }

    func cancel() {
        pendingLocalArchive = nil
        guard let current else { return }
        // Reaches a download too, through its caller's cancellation.
        current.task.cancel()
        // The cancelled work may be inside a Core ML call with a model in
        // memory. With one ready to use, a job would start on it now and
        // bring a second; the operation settles the state itself on its way
        // out.
        guard usable == nil else { return }
        settle()
    }

    private func install(stagedIn staging: URL, from origin: ModelArchiveOrigin, as id: UUID) async {
        do {
            let model = try await installer.install(stagedIn: staging, from: origin)
            guard isCurrent(id), !Task.isCancelled else {
                // Cancelled in the instant it finished.
                await installer.discard(model)
                await reread()
                return failed(id, nil)
            }
            usable = model
            owesWarmUp = false
            settle()
        } catch {
            // Read, not assumed: a model whose first prediction merely failed
            // was kept, and a replacement of the same version may have taken
            // the old model's place before it failed.
            await reread()
            failed(id, error.installFailure)
        }
    }

    /// Ends operation `id`. `failure` is nil when it was cancelled rather than
    /// failed; nothing is shown for one that is no longer current.
    private func failed(_ id: UUID, _ failure: ModelInstallFailure?) {
        guard isCurrent(id), !isTerminating else { return }
        settle(failure: failure)
    }

    /// Warms an installed model outside any job. Jobs wait while the state is
    /// `.preparing`.
    private func rewarm(_ model: ReadyStemModel) {
        let installer = installer
        begin(.warmUp, showing: .preparing) { id, _ in
            // Cut short only by a cancel, which `rewarm` then reports.
            try? await self.gateKeeper.waitOutLaunch()
            if !self.wantsModel, self.isCurrent(id), !Task.isCancelled {
                // Stems was turned off before it began.
                self.owesWarmUp = true
                return self.settle()
            }
            do throws(ModelInstallError) {
                let warmed = try await installer.rewarm(model)
                guard self.isCurrent(id) else { return }
                self.usable = warmed
                self.settle()
            } catch {
                guard self.isCurrent(id) else { return }
                // A model whose warm-up merely failed stays: the engine checks
                // every segment it gets.
                await self.drop(model, because: error)
                self.failed(id, error.installFailure)
            }
        }
    }

    /// Reads the store again, and corrects the state unless an operation owns
    /// it. A failure on show stays until there is a model to replace it. A
    /// store that can't be read changes nothing: the next look may succeed.
    private func reread() async {
        do throws(ModelInstallError) {
            adopt(try await installer.current(catalog: catalog, supported: supported))
        } catch {
            return
        }
        guard current == nil, !isTerminating else { return }
        if startOwedWarmUp() { return }
        if case .failed = subject.value, usable == nil, !isStoreUnread { return }
        isStoreUnread = false
        publish(settledState)
    }

    /// Forgets an installed model that can't be used any more. Deletes it only
    /// on proof that its files are wrong; one that would not load, or returns
    /// NaN after having worked, stays on disk, and the installer passes over it
    /// until the next launch. The caller publishes the outcome.
    private func drop(_ model: ReadyStemModel, because error: ModelInstallError) async {
        let condemned = error.condemns(model.installed)
        guard condemned || error.setsAside(model.installed) || error == .missing else { return }
        if condemned { await installer.discard(model) }
        // Unreadable or not, this one is out of use.
        adopt(try? await installer.current(catalog: catalog, supported: supported))
    }

    // MARK: - Local archive (developer)

    #if DEBUG
    /// Installs a converted model already on this Mac, through the same path
    /// as a download, with no network and no catalog entry.
    ///
    /// Exists only in Debug builds, like the switch that turns Stems on before
    /// it ships: a shipped app installs nothing but the models it pins.
    ///
    /// May be called before `start()` has answered, or while the installed
    /// model is being warmed; it then runs next. Does nothing if this exact
    /// archive is already installed, so it can be called at every launch.
    ///
    /// - Returns: false if it was refused, because an install is in progress
    ///   or a separation may be using the model it would replace.
    @discardableResult
    func installLocalArchive(_ archive: LocalModelArchive) -> Bool {
        guard !isTerminating else { return false }
        if subject.value == nil || current?.kind == .warmUp {
            pendingLocalArchive = archive
            return true
        }
        guard current == nil, !isModelInUse() else { return false }
        pendingLocalArchive = archive
        startPendingLocalArchive()
        return true
    }
    #endif

    private func startPendingLocalArchive() {
        guard let archive = pendingLocalArchive, !isTerminating else { return }
        pendingLocalArchive = nil
        if let receipt = usable?.installed.receipt, receipt.source == .localArchive,
           receipt.archiveSHA256 == archive.expectedSHA256 { return }
        let installer = installer
        begin(.install, showing: .preparing) { id, previous in
            await previous?.value
            do throws(ModelInstallError) {
                let staging = try await installer.stage(archive)
                await self.install(stagedIn: staging, from: .local(archive), as: id)
            } catch {
                self.failed(id, error.installFailureWithoutArchive)
            }
        }
    }

    // MARK: - Using the model

    /// How an engine built for `model` loads it: `CoreMLSeparationEngine`'s
    /// `loadModel`.
    ///
    /// Recompiles it if it won't load, a limited number of times per macOS
    /// build. If it still won't, or its folder is gone, the state has already
    /// changed when this throws, so the queue learns of it before the attempt
    /// ends.
    func loader(for model: ReadyStemModel) -> CoreMLSeparationEngine.ModelLoader {
        StemModelLoading(installer: installer, model: model, failed: { [weak self] error in
            await self?.loadFailed(error, of: model)
        }).load
    }

    private func loadFailed(_ error: ModelInstallError, of model: ReadyStemModel) async {
        guard !isTerminating, current == nil, usable?.compiledURL == model.compiledURL else { return }
        await drop(model, because: error)
        guard current == nil else { return }
        settle(failure: error.installFailure)
    }

    /// Checks the store again and corrects the state, for a model folder
    /// deleted (or put back) by hand. Cheap enough to call whenever the app
    /// comes forward; does nothing during an install.
    func refresh() async {
        guard subject.value != nil, current == nil, !isTerminating else { return }
        // A cancelled install may have a model on disk that it is about to
        // delete; until it has, the store would show one the user declined.
        await lastTask?.value
        guard current == nil, !isTerminating else { return }
        await reread()
    }

    // MARK: - Quit

    /// Returns at once; nothing waits for what it stops.
    private func applicationWillTerminate() {
        isTerminating = true
        gate.shutDown()
        downloadGate.shutDown()
        downloader.cancel()
    }
}

/// One model's loader. A type rather than a closure, because the engine's
/// loader runs on the engine's executor and a closure literal is inferred to
/// run on the concurrency pool.
private nonisolated struct StemModelLoading: Sendable {
    let installer: ModelInstaller
    let model: ReadyStemModel
    let failed: @MainActor @Sendable (ModelInstallError) async -> Void

    func load() async throws -> sending MLModel {
        do throws(ModelInstallError) {
            return try await installer.load(model)
        } catch {
            if error == .cancelled { throw CancellationError() }
            await failed(error)
            throw SeparationError.modelUnavailable
        }
    }
}

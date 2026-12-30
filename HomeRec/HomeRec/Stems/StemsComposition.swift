//
//  StemsComposition.swift
//  HomeRec
//
//  The single construction point for everything the stems feature keeps alive
//  for the life of the process.
//
//  Routing every long-lived stems object through one factory is what makes
//  "ships dark" testable: with the feature off, `make` returns `nil` before
//  touching anything, so a test can prove that no model manager or job queue
//  exists, no folder is created under Application Support, nothing is read
//  from disk, and no network object is made. A component constructed anywhere
//  else would escape that proof, so later work adds its objects here rather
//  than in `AppDelegate` or `HomeRecApp`.
//
//  One exception: `MenuBarController` makes the small Stems window, because it
//  knows where the icon is. It has no status to make one from unless `make`
//  returned something.
//
//  What runs when. None of it waits for a file, a volume or Core ML on the
//  main thread:
//
//      make      at launch, on the main thread. Constructs objects, and reads
//                the Stems preference from defaults. No file, no request, and
//                no observer but two for the app's termination.
//      connect   once the recorder exists. Subscribes the runner and the
//                installer to the recorder's gate and hooks the recorder, in
//                that turn, then asks what this Mac is on a utility thread.
//      start     when that has answered, and only on a Mac that can split
//                stems (on any other the hook is taken back). With Stems on,
//                also not before every other running copy of this app has
//                ended (`StemsProcessLock`), so that what the last one wrote
//                while quitting is what this one reads. Starts the
//                machine-state policy, the model manager, the runner and the
//                queue's load; each does its reading on threads of its own.
//
//  The order inside `connect` and `start` is the safety argument. The gates
//  come first, so nothing that could load a model ever runs without knowing
//  whether a take is open. The machine's state comes before the two it holds
//  back. The manager's state is followed before the manager starts, so its
//  first answer is not missed.
//
//  Off is absolute: `make` returns before it evaluates even the environment.
//

import AppKit
import Combine
import Foundation
import os

// MARK: - The outside world

/// Everything the stems objects take from outside the feature, so a test can
/// run the app's own wiring over temporary folders, the CPU and a clock that
/// only moves when told to.
@MainActor
struct StemsEnvironment {
    /// Every delay. One value, because the runner, the model manager and the
    /// machine-state policy each serve a part of it.
    var runPolicy = StemsRunPolicy()
    /// Waits out those delays. One clock and one `uptime` for all three: their
    /// delays are deadlines on one scale, so they overlap and never add up.
    var clock: any PollClock = SystemPollClock()
    var uptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Where the app's activation and termination are posted.
    var notificationCenter: NotificationCenter = .default
    /// Where the Mac's sleep and wake, and its drives' comings and goings, are
    /// posted.
    var workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    var defaults: UserDefaults = .standard
    /// Called once, on a utility thread.
    var readHardware: @Sendable () -> HardwareFacts = { LiveHardwareFacts.read() }
    var conditions: any RuntimeConditionsMonitoring = RuntimeConditionsMonitor.live()
    var catalog: ModelCatalog = .shipped
    var download: ModelDownloadEnvironment = .live
    /// Also how models are loaded for separation: GPU and CPU in the app,
    /// never the Neural Engine.
    var install: ModelInstallEnvironment = .live
    var performer: any StemAttemptPerforming = StemRenderPerformer()
    /// Free space, for the check before each attempt.
    var availableBytes: @Sendable (URL) -> Int64? = { DiskSpace.availableBytes(at: $0) }
    var fileSystem: StemQueueFileSystem = .live
    /// Keeps the Mac from falling asleep by itself; returns the matching end.
    var blockIdleSleep: @MainActor () -> (@MainActor () -> Void) = { StemJobRunner.beginIdleSleepBlock() }
    var watchEjects: StemsDriveWatcher.WatchEjects = { DriveEjectApproval(prepare: $0) }
    /// The engine's prediction. Nil calls Core ML directly, as the app does.
    var predictionCall: CoreMLSeparationEngine.PredictionCall?
    var registerDiagnostics: @MainActor (@escaping @MainActor () -> StemsDiagnosticsSnapshot) -> Void = {
        StemsDiagnostics.snapshotProvider = $0
    }
    /// Opens the model's terms, for the user who asked to read them.
    var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Whether Home Rec is the app in front.
    var isAppActive: @MainActor () -> Bool = { NSApp.isActive }
    /// Has VoiceOver say something. The only way out for what Stems announces
    /// with no window open.
    var announce: @MainActor (String) -> Void = { StemsAnnouncement.say($0) }
    #if DEBUG
    /// Where the developer session writes its progress.
    var devLog: @MainActor (String) -> Void = StemsDevSession.writeToLog
    #endif
}

// MARK: - The objects

/// The stems feature's long-lived objects and the connections between them,
/// owned by whoever called `StemsComposition.make`.
///
/// Built idle. They do nothing until `connect(to:)`.
@MainActor
final class StemsComponents {
    let models: ModelManager
    let queue: StemJobQueue
    let runner: StemJobRunner

    /// What this Mac can do. Nil until it has been asked, after `connect`.
    private(set) var capability: StemsCapability?
    /// Nil until then, and for good on a Mac that can't split stems.
    private(set) var machinePolicy: StemsMachineStatePolicy?
    private(set) var driveWatcher: StemsDriveWatcher?

    /// What the window and the menu-bar popover show of all this.
    private(set) lazy var status = StemsStatusModel(
        models: models,
        queue: queue,
        preference: StemsStatusModel.Preference(
            isOn: isStemsWanted,
            set: { [weak self] in self?.setStemsPreference($0) }
        ),
        canSplitStems: { [weak self] in self?.capability?.tier != nil },
        openURL: environment.openURL,
        isAppActive: environment.isAppActive,
        announce: environment.announce,
        clock: environment.clock
    )

    private let environment: StemsEnvironment
    private let links: Links
    /// Where the user's Off or On is kept: `StemsFeature.enabledPreferenceKey`,
    /// but for an example session, which has a key of its own.
    private let preferenceKey: String
    /// Whether Stems should be on: the user's preference, or a developer
    /// session. Asked whenever it matters and never kept, so that there is no
    /// second copy of the user's choice to go stale.
    private let isStemsWanted: @MainActor () -> Bool
    private var isConnected = false
    private let processLock: StemsProcessLock
    /// `processLock` was asked for. Once: it is then kept until the process ends.
    private var hasAskedForFolder = false
    /// Another copy of the app had the folder when `processLock` was asked for.
    /// Set on some other thread, and only ever to true: once this copy has the
    /// folder, `Links.hasFolderToItself` says so.
    private let wasFolderTaken: OSAllocatedUnfairLock<Bool>
    private var modelStates: AnyCancellable?
    private var activationObserver: (any NSObjectProtocol)?
    #if DEBUG
    private let devSession: StemsDevSession?
    #endif

    /// What the objects ask of each other, and of a recorder that may not
    /// exist yet, when they are built.
    private final class Links {
        weak var runner: StemJobRunner?
        /// No other running copy of the app works this stems folder.
        var hasFolderToItself = false
        var recordingURL: @MainActor () -> URL? = { nil }
        /// A developer session turned Stems on, and the user has not chosen
        /// since.
        var isTurnedOnBySession = false
    }

    /// Reads no file and starts nothing.
    fileprivate init(applicationSupportDirectory: URL, environment: StemsEnvironment) {
        self.environment = environment
        let links = Links()
        self.links = links

        let defaults = environment.defaults
        #if DEBUG
        devSession = StemsDevSession(defaults: defaults, write: environment.devLog)
        links.isTurnedOnBySession = devSession?.turnsStemsOn == true
        #endif
        var preferenceKey = StemsFeature.enabledPreferenceKey
        #if DEBUG
        if let example = devSession?.example {
            preferenceKey = StemsExampleModel.preferenceKey(for: example.mode)
        }
        #endif
        self.preferenceKey = preferenceKey
        let isStemsWanted: @MainActor () -> Bool = { [links, preferenceKey] in
            links.isTurnedOnBySession || defaults.bool(forKey: preferenceKey)
        }
        self.isStemsWanted = isStemsWanted

        var catalog = environment.catalog
        var dataFolder = applicationSupportDirectory
        #if DEBUG
        // The example has a folder of its own, so that the developer's model
        // and queue are left as they are.
        if let example = devSession?.example {
            catalog = StemsExampleModel.catalog(
                archiveSHA256: example.archive?.expectedSHA256 ?? StemsExampleModel.noArchiveSHA256)
            dataFolder = StemsExampleModel.dataFolder(inAppDataFolder: applicationSupportDirectory, mode: example.mode)
        }
        #endif
        let store = ModelStore(root: ModelStore.root(inAppDataFolder: dataFolder))
        var downloader: any ModelDownloading = ModelDownloader(store: store, environment: environment.download)
        #if DEBUG
        if let example = devSession?.example {
            downloader = StemsExampleDownloader(store: store, mode: example.mode,
                                                archive: example.archive?.url, clock: environment.clock)
        }
        #endif
        let models = ModelManager(
            store: store,
            catalog: catalog,
            downloader: downloader,
            environment: environment.install,
            notificationCenter: environment.notificationCenter,
            wantsModel: isStemsWanted(),
            policy: environment.runPolicy,
            clock: environment.clock,
            uptime: environment.uptime,
            // The attempt's own task, not the queue's idea of it: an attempt
            // whose job was cancelled still holds the model until it returns.
            isModelInUse: { [links] in (links.runner?.liveAttempts ?? 0) > 0 }
        )
        self.models = models

        let stemsDirectory = StemJobStore.directory(inAppDataFolder: dataFolder)
        let wasFolderTaken = OSAllocatedUnfairLock(initialState: false)
        self.wasFolderTaken = wasFolderTaken
        processLock = StemsProcessLock(directory: stemsDirectory) {
            wasFolderTaken.withLock { $0 = true }
            Log.stems.notice("Another running copy of the app is using Stems; waiting for it to quit")
        }
        queue = StemJobQueue(
            directory: stemsDirectory,
            isEnabled: isStemsWanted(),
            dependencies: StemJobQueue.Dependencies(
                isModelInstalledOrAskedFor: { [weak models] in models?.isModelInstalledOrAskedFor ?? false },
                // Whoever turns either of the two true tells the runner.
                isModelReady: { [links, weak models] in links.hasFolderToItself && models?.isModelReady ?? false },
                sessionURL: { [links] in links.recordingURL() },
                recoveredPaths: { Self.recoveredPaths(in: defaults) },
                saveDirectory: { Self.saveDirectory(in: defaults) },
                fileSystem: environment.fileSystem,
                clock: environment.clock
            )
        )

        let policy = environment.runPolicy
        var dependencies = StemJobRunner.Dependencies(
            engine: { [weak models] in Self.makeEngine(from: models, predictionCall: environment.predictionCall) },
            performer: environment.performer
        )
        dependencies.availableBytes = environment.availableBytes
        dependencies.fileSystem = environment.fileSystem
        dependencies.clock = environment.clock
        dependencies.uptime = environment.uptime
        dependencies.notificationCenter = environment.notificationCenter
        dependencies.blockIdleSleep = environment.blockIdleSleep
        dependencies.resumeDelay = { policy.resumeDelay(at: $0) }
        runner = StemJobRunner(queue: queue, dependencies: dependencies)
        links.runner = runner

        environment.registerDiagnostics { [weak self] in self?.diagnostics ?? StemsDiagnosticsSnapshot() }
    }

    isolated deinit {
        if let activationObserver { environment.notificationCenter.removeObserver(activationObserver) }
    }

    // MARK: Starting

    /// Connects the recorder and starts everything. Later calls do nothing:
    /// the app has one recorder.
    ///
    /// The gates are subscribed before this returns, with the recorder's
    /// publisher as it is. A `receive(on:)` would move them out of the
    /// transition that opens a take, and let a model load or a download start
    /// beside it.
    ///
    /// The hook is set in the same turn, before anything is known about this
    /// Mac: the recorder looks for it as a take starts, so one started a moment
    /// after launch would otherwise be missed however late it ends. Until the
    /// store has been read the queue refuses every take for want of a model,
    /// which on an unsupported Mac is for good.
    func connect(to recorder: RecorderViewModel) {
        guard !isConnected else { return }
        isConnected = true
        links.recordingURL = recorder.recordingURLProvider
        models.bind(recordingGate: recorder.allowsProcessTerminationPublisher)
        models.bind(downloadGate: recorder.allowsProcessTerminationPublisher,
                    isQuitting: { [weak recorder] in recorder?.isQuitting ?? true })
        runner.bind(recordingGate: recorder.allowsProcessTerminationPublisher)
        recorder.onTakeFinalized = { [weak queue] take in queue?.takeDidFinalize(take) }
        status.bind(recordingGate: recorder.allowsProcessTerminationPublisher,
                    isQuitting: { [weak recorder] in recorder?.isQuitting ?? true })
        status.follow(lastRecording: recorder.$lastRecordingURL)

        let readHardware = environment.readHardware
        Task(priority: .utility) { [weak self, weak recorder] in
            let capability = await StemsBackgroundIO.run { CapabilityProbe.capability(for: readHardware()) }
            guard let self else { return }
            self.capability = capability
            status.refresh()
            guard let tier = capability.tier else {
                recorder?.onTakeFinalized = nil
                return
            }
            if isStemsWanted() { await claimFolder() }
            guard recorder != nil, !runner.isTerminating else { return }
            start(on: tier)
        }
    }

    private func start(on tier: StemsTier) {
        let machinePolicy = StemsMachineStatePolicy(
            policy: environment.runPolicy,
            tier: tier,
            monitor: environment.conditions,
            clock: environment.clock,
            uptime: environment.uptime,
            workspaceCenter: environment.workspaceCenter,
            apply: { [weak runner, weak models] reasons in
                runner?.setMachinePauseReasons(reasons)
                models?.setMachinePauseReasons(reasons)
            },
            applyPowerSource: { [weak runner] in runner?.setPowerSource($0) }
        )
        self.machinePolicy = machinePolicy
        machinePolicy.start()
        driveWatcher = StemsDriveWatcher(queue: queue, runner: runner, clock: environment.clock,
                                         workspaceCenter: environment.workspaceCenter,
                                         watchEjects: environment.watchEjects)

        modelStates = models.statePublisher.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.applyModelState() }
        }
        activationObserver = environment.notificationCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in
            // AppKit posts it on the main thread.
            MainActor.assumeIsolated { self?.appDidBecomeActive() }
        }
        #if DEBUG
        devSession?.begin(with: models, queue: queue)
        #endif

        models.start()
        runner.start()
        Task(priority: .utility) { [weak self, queue] in
            await queue.readFile()
            self?.applyModelState()
            // The preference may just have been taken back, which nothing else
            // tells Settings in the same turn.
            self?.status.refresh()
            // Last, because it may never return: it asks the user's folders.
            await queue.checkJobs()
        }
    }

    // MARK: One copy at a time

    /// Returns once no other running copy of the app has the stems folder.
    ///
    /// Only for Stems that is on: this creates the folder and its lock file,
    /// and with Stems off there is no job two copies could both run.
    private func claimFolder() async {
        hasAskedForFolder = true
        _ = await processLock.acquire()
        links.hasFolderToItself = true
    }

    /// The same for Stems turned on after this copy started. The preference
    /// and the model apply at once and takes are queued, but no job runs until
    /// the folder is this copy's own.
    private func claimFolderIfNeeded() {
        guard isStemsWanted(), capability?.tier != nil, !hasAskedForFolder else { return }
        hasAskedForFolder = true
        Task(priority: .utility) { [weak self] in
            await self?.claimFolder()
            self?.runner.jobsDidBecomeRunnable()
        }
    }

    // MARK: Following the preference

    /// The user chose Off or On in Settings. From then on that is what counts,
    /// in a developer session too.
    private func setStemsPreference(_ isOn: Bool) {
        links.isTurnedOnBySession = false
        environment.defaults.set(isOn, forKey: preferenceKey)
        stemsPreferenceDidChange()
    }

    /// Applies the Stems preference. For whatever writes it, right after
    /// writing.
    ///
    /// Turning it on with a model that an OS update left cold warms that model
    /// first. The jobs wait for it, and takes that finish meanwhile join them.
    func stemsPreferenceDidChange() {
        let isWanted = isStemsWanted()
        models.setWantsModel(isWanted)
        if queue.isEnabled != isWanted { queue.setEnabled(isWanted) }
        claimFolderIfNeeded()
        applyModelState()
        status.refresh()
    }

    // MARK: Following the model

    /// Tells the queue and the runner what the model's state means for them.
    ///
    /// The queue turns off when the model goes, and so does the preference: On
    /// over a missing model would promise stems that never come, and a model
    /// that turned up later would start splitting takes unasked. The queue is
    /// on again when a model the user has just turned Stems on for arrives.
    ///
    /// Only a model that is really gone clears the queue. While one is on its
    /// way, or its setup has failed, the jobs wait. The
    /// manager is silent until it has read its store, so "not read yet" is
    /// never taken for "gone".
    ///
    /// Nothing is said before the queue has read its own file. Clearing an
    /// empty queue would leave the jobs on disk to be dropped a moment later
    /// for the wrong reason. Nothing is lost meanwhile: an unread queue starts
    /// no attempt, and refuses takes itself when no model is here or asked for.
    private func applyModelState() {
        guard queue.hasReadFile, models.isStateKnown else { return }
        switch models.state {
        case .notInstalled, .unavailable:
            // The queue first, for the right reason in its log.
            queue.modelBecameUnavailable()
            forgetPreference()
        case .installed:
            if isStemsWanted(), !queue.isEnabled { queue.setEnabled(true) }
            claimFolderIfNeeded()
            runner.jobsDidBecomeRunnable()
        case .waitingForRecording, .downloading, .preparing, .failed:
            break
        }
    }

    /// A developer session's Stems stays on: its model may be about to install.
    private func forgetPreference() {
        guard environment.defaults.bool(forKey: preferenceKey) else { return }
        environment.defaults.set(false, forKey: preferenceKey)
        models.setWantsModel(isStemsWanted())
    }

    /// The model's folder may have been deleted, or put back, in the Finder,
    /// and a share that didn't answer may be back. The models first, so that
    /// no attempt starts on one that has just gone.
    private func appDidBecomeActive() {
        Task(priority: .utility) { [models, runner] in
            await models.refresh()
            runner.jobsDidBecomeRunnable()
        }
    }

    /// An engine for the model installed at this moment. Called for every
    /// attempt and never kept, so a model that was replaced or recompiled
    /// between two attempts is the one the second uses.
    private static func makeEngine(
        from models: ModelManager?,
        predictionCall: CoreMLSeparationEngine.PredictionCall?
    ) -> (any SeparationEngine)? {
        guard let models, let model = models.readyModel else { return nil }
        do {
            return try CoreMLSeparationEngine(
                model: model.modelID,
                contract: model.contract,
                loadModel: models.loader(for: model),
                predictionCall: predictionCall
            )
        } catch {
            // The jobs wait. Another model is the only thing that can help.
            Log.stems.error("The installed model's geometry can't be run by this build")
            return nil
        }
    }

    // MARK: Facts for others

    private var diagnostics: StemsDiagnosticsSnapshot {
        .current(
            isTurnedOn: isStemsWanted(),
            capability: capability,
            modelReference: models.modelReference,
            installState: models.isStateKnown ? models.state : nil,
            lastInstallFailure: models.lastInstallFailure,
            queue: queue,
            isFolderInUseElsewhere: wasFolderTaken.withLock { $0 } && !links.hasFolderToItself
        )
    }

    /// The chosen save folder, whether or not it can be reached: asking would
    /// be a file-system call on the main actor. The Desktop when none was
    /// chosen, which only computes a path.
    private static func saveDirectory(in defaults: UserDefaults) -> URL {
        let location = SaveLocationManager(defaults: defaults)
        return location.configuredDirectory ?? location.resolvedDirectory
    }

    /// The recovered recordings' paths as stored. Not through
    /// `RecoveredRecordingsStore.load()`, which looks at every file: a path
    /// whose file has since been replaced only costs that one take its stems.
    private static func recoveredPaths(in defaults: UserDefaults) -> Set<String> {
        guard let data = defaults.data(forKey: RecoveredRecordingsStore.defaultsKey),
              let stored = try? PropertyListDecoder().decode([String: FileIdentity].self, from: data) else { return [] }
        return Set(stored.keys)
    }
}

// MARK: - The factory

/// Builds `StemsComponents`, or nothing at all when the feature is off.
enum StemsComposition {

    /// - Parameters:
    ///   - isEnabled: normally `StemsFeature.isEnabledForThisProcess`.
    ///   - applicationSupportDirectory: this build's own data folder under
    ///     Application Support (`defaultApplicationSupportDirectory()`); stems
    ///     storage lives in its `Models` and `Stems` subfolders. Nothing is
    ///     created there until Stems is on or a model is installed.
    ///   - fileManager: never called. Tests pass one that records calls, which
    ///     keeps this function from growing a file access on the main thread.
    ///   - environment: evaluated only when enabled.
    /// - Returns: `nil` when disabled, with no side effects.
    static func make(
        isEnabled: Bool,
        applicationSupportDirectory: URL,
        fileManager: FileManager,
        environment: @autoclosure () -> StemsEnvironment = StemsEnvironment()
    ) -> StemsComponents? {
        guard isEnabled else { return nil }
        return StemsComponents(applicationSupportDirectory: applicationSupportDirectory, environment: environment())
    }

    /// This app's own data folder under Application Support, resolved without
    /// creating it. Every stems store derives from this.
    ///
    /// By bundle identifier, as macOS keeps defaults and permissions, so the
    /// folder and the Stems preference always belong to the same app. The
    /// installed app, a Debug build and Home Rec Preview (a Release build) may
    /// all be on one Mac. In one folder, one of them with Stems off would
    /// forget the others' jobs, and each would sweep the others' unfinished
    /// installs.
    ///
    /// `urls(for:in:)` only computes the path, unlike `url(for:in:appropriateFor:create:)`,
    /// so the launch call site can pass it to `make` and stay inert when disabled.
    nonisolated static func defaultApplicationSupportDirectory(
        fileManager: FileManager = .default,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL {
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appDataFolder(inApplicationSupport: applicationSupport, bundleIdentifier: bundleIdentifier)
    }

    /// The installed app's folder is `Home Rec`; its README names it. An
    /// identifier this build doesn't know (a fork, a renamed test build) gets a
    /// folder that carries it, never one of the three.
    nonisolated static func appDataFolderName(bundleIdentifier: String?) -> String {
        switch bundleIdentifier {
        case "com.mdebritto.HomeRec": return "Home Rec"
        case "com.mdebritto.HomeRec.debug": return "Home Rec Debug"
        case "com.mdebritto.HomeRec.preview": return "Home Rec Preview"
        case let other:
            // Identifiers are letters, digits, dots and hyphens; anything else
            // could mean something in a path.
            let safe = (other ?? "unidentified").unicodeScalars.prefix(200).map { scalar -> Character in
                switch scalar {
                case "a"..."z", "A"..."Z", "0"..."9", ".", "-": Character(scalar)
                default: "-"
                }
            }
            return "Home Rec (\(String(safe)))"
        }
    }

    nonisolated static func appDataFolder(inApplicationSupport applicationSupport: URL, bundleIdentifier: String?) -> URL {
        applicationSupport.appendingPathComponent(appDataFolderName(bundleIdentifier: bundleIdentifier), isDirectory: true)
    }
}

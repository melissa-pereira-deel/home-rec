//
//  StemsAppRig.swift
//  HomeRecTests
//
//  The app's own stems wiring, launched: `AppDelegate.composeStems` and
//  `connectStems`, over a real `RecorderViewModel`, the real installer, store,
//  queue, runner, writer and Core ML (CPU only, on the committed stand-ins).
//
//  What is scripted is what a test can't have: the capture hardware (a take is
//  a file the test wrote, handed over by the mock controller), time, the Mac's
//  own condition and hardware, and the user's folders. Nothing here reads or
//  writes the host's defaults, Application Support or save folder.
//

import AppKit
import Foundation
import os
import Testing
@testable import HomeRec

@MainActor
final class StemsAppRig {
    nonisolated static let calm = RuntimeConditions(
        thermalState: .nominal, isLowPowerModeEnabled: false, powerSource: .ac, memoryPressure: .normal)
    nonisolated static let onBattery = RuntimeConditions(
        thermalState: .nominal, isLowPowerModeEnabled: false, powerSource: .battery, memoryPressure: .normal)
    nonisolated static let shortOfMemory = RuntimeConditions(
        thermalState: .nominal, isLowPowerModeEnabled: false, powerSource: .ac, memoryPressure: .critical)
    nonisolated static let sixteenGigabytes = HardwareFacts(
        isArm64Process: true, isTranslated: false, physicalMemoryBytes: 16 << 30, hasGPUComputeDevice: true)
    nonisolated static let intel = HardwareFacts(
        isArm64Process: false, isTranslated: false, physicalMemoryBytes: 16 << 30, hasGPUComputeDevice: true)

    /// For splitting a whole take: two to three seconds on a developer's Mac,
    /// many times that on CI. Under the time a test may take, so that a hang is
    /// reported by the wait it is in.
    nonisolated static let splitTimeout: Duration = .seconds(100)

    let root: URL
    let saveDirectory: URL
    let appDataFolder: URL
    let defaults: UserDefaults
    private let defaultsDomain: String
    private let lastRecordingFiles: SavedFileCheck?

    let spy = InstallSpy()
    let monitor = ScriptedConditionsMonitor([StemsAppRig.calm])
    let files: FileSystemProbe
    let performer = RecordingPerformer(inner: StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace))
    var hardware = StemsAppRig.sixteenGigabytes
    /// Holds the hardware read, and so everything after `connect`.
    var hardwareGate: DispatchSemaphore?
    var predictions: GatedPrediction?
    /// Where the Mac says that a drive came or went.
    let drives = NotificationCenter()
    /// The Mac's real ejects are left alone unless a test asks for them.
    var watchEjects: StemsDriveWatcher.WatchEjects = { _ in nil }
    var isUnplugged: (@Sendable (String) -> Bool)?
    /// Compile and load as the app does, on the GPU, instead of through `spy`.
    var usesTheAppsCoreML = false
    /// A server with a model to download, and the catalog that offers it. None
    /// by default, and then nothing is offered, whatever this build has pinned:
    /// a rig without a server has the app's own downloader.
    var offer: DownloadHarness?
    /// What the next launch's build has compiled in instead, whatever is on the
    /// server.
    var catalog: ModelCatalog?
    private(set) var devLines: [String] = []
    private(set) var openedURLs: [URL] = []
    /// What keeps the Mac awake now, over all launches. Only counted.
    private(set) var sleepBlocks = 0
    /// What VoiceOver was given to say with no window open, over all launches.
    private(set) var announced: [String] = []
    /// False once another app has come forward.
    var isAppActive = true

    // One set per launch.
    private(set) var clock = ManualPollClock()
    private(set) var center = NotificationCenter()
    private(set) var controller = MockRecordingControlling()
    private(set) var durationClock = ManualClock()
    private(set) var recorder: RecorderViewModel
    private(set) var delegate = AppDelegate()
    private(set) var diagnostics: (@MainActor () -> StemsDiagnosticsSnapshot)?

    /// - Parameter saveDirectory: a folder of the test's own, such as a mounted
    ///   volume; by default one beside everything else.
    /// - Parameter lastRecordingFiles: has the recorder remember its last
    ///   recording, and says whether its drive is here.
    init(identityTimeout: TimeInterval = StemsPolicy.identityTimeout, saveDirectory: URL? = nil,
         lastRecordingFiles: SavedFileCheck? = nil) throws {
        self.lastRecordingFiles = lastRecordingFiles
        files = FileSystemProbe(usesLiveSweep: true, usesLiveHeaders: true, identityTimeout: identityTimeout)
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stems-app-\(UUID().uuidString)", isDirectory: true).standardizedFileURL
        self.saveDirectory = saveDirectory ?? root.appendingPathComponent("Save", isDirectory: true)
        appDataFolder = root.appendingPathComponent("Home Rec Debug", isDirectory: true)
        try FileManager.default.createDirectory(at: self.saveDirectory, withIntermediateDirectories: true)
        defaultsDomain = "stems-app-\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: defaultsDomain))
        defaults.set(self.saveDirectory.path, forKey: "saveLocationPath")
        recorder = Self.makeRecorder(controller, durationClock, defaults, lastRecordingFiles)
    }

    private static func makeRecorder(_ controller: MockRecordingControlling, _ clock: ManualClock,
                                     _ defaults: UserDefaults, _ files: SavedFileCheck?) -> RecorderViewModel {
        RecorderViewModel(controller: controller, permissions: MockPermissionProviding(.granted), clock: clock,
                          audioSource: MockAudioSourceProviding(), defaults: defaults,
                          lastRecordingStore: files.map { LastRecordingStore(defaults: defaults, files: $0) })
    }

    var environment: StemsEnvironment {
        var environment = StemsEnvironment()
        environment.clock = clock
        environment.uptime = { [clock] in clock.now }
        environment.notificationCenter = center
        environment.workspaceCenter = drives
        environment.watchEjects = watchEjects
        environment.blockIdleSleep = { [weak self] in
            self?.sleepBlocks += 1
            return { self?.sleepBlocks -= 1 }
        }
        environment.defaults = defaults
        let (hardware, gate) = (hardware, hardwareGate)
        environment.readHardware = {
            gate?.wait()
            return hardware
        }
        environment.conditions = monitor
        environment.install = usesTheAppsCoreML ? .live : spy.environment
        environment.catalog = catalog ?? offer?.catalog ?? ModelCatalog(entries: [])
        if let offer { environment.download = offer.environment() }
        environment.performer = performer
        environment.availableBytes = StemRenderFixtures.plentyOfSpace
        environment.fileSystem = files.seam()
        if let isUnplugged { environment.fileSystem.isUnplugged = isUnplugged }
        environment.predictionCall = predictions?.call
        environment.registerDiagnostics = { [weak self] in self?.diagnostics = $0 }
        environment.openURL = { [weak self] in self?.openedURLs.append($0) }
        environment.isAppActive = { [weak self] in self?.isAppActive ?? false }
        environment.announce = { [weak self] in self?.announced.append($0) }
        environment.devLog = { [weak self] in self?.devLines.append($0) }
        return environment
    }

    var components: StemsComponents { delegate.stemsComponents! }
    var queue: StemJobQueue { components.queue }
    var runner: StemJobRunner { components.runner }
    var models: ModelManager { components.models }
    var modelsFolder: URL { ModelStore.root(inAppDataFolder: appDataFolder) }
    var queueFile: URL { StemJobStore.directory(inAppDataFolder: appDataFolder).appendingPathComponent(StemJobStore.fileName) }

    // MARK: Launching

    func compose(isEnabled: Bool = true) {
        delegate.composeStems(isEnabled: isEnabled, applicationSupportDirectory: appDataFolder,
                              fileManager: .default, environment: environment)
    }

    /// Launches, and waits until everything has read what it reads at launch.
    func launch() async {
        compose()
        delegate.connectStems(to: recorder)
        await waitUntil("the launch to have read the disk") { queue.isLoaded && models.isStateKnown }
    }

    /// Launches with a stand-in named by the developer's launch arguments, and
    /// waits for it to be installed. Leaves the launch delay unserved.
    func launch(installing standIn: String) async throws {
        try nameArchive(standIn)
        await launch()
        await waitUntil("the model to be installed", timeout: ModelInstallRig.coreMLTimeout) { models.isModelReady }
    }

    /// Sets the developer's launch arguments, as defaults of this rig.
    func nameArchive(_ standIn: String, sha256: String? = nil) throws {
        let url = try StemFixtures.url(of: "standin-\(standIn).aar")
        defaults.set(url.path, forKey: StemsFeature.devArchivePathDefaultsKey)
        defaults.set(try sha256 ?? EngineFixtures.sha256(url), forKey: StemsFeature.devArchiveSHA256DefaultsKey)
    }

    func localArchive(_ standIn: String) throws -> LocalModelArchive {
        let url = try StemFixtures.url(of: "standin-\(standIn).aar")
        return LocalModelArchive(url: url, expectedSHA256: try EngineFixtures.sha256(url))
    }

    /// What AppKit posts as the app ends.
    func quit() {
        center.post(name: NSApplication.willTerminateNotification, object: nil)
    }

    /// Quits, and replaces everything that lives for one launch.
    func startNextLaunch() async {
        quit()
        await waitUntil("the last launch's attempt to return", timeout: StemsAppRig.splitTimeout) {
            runner.liveAttempts == 0
        }
        await queue.waitUntilSettled()
        delegate = AppDelegate()
        clock = ManualPollClock()
        center = NotificationCenter()
        controller = MockRecordingControlling()
        durationClock = ManualClock()
        recorder = Self.makeRecorder(controller, durationClock, defaults, lastRecordingFiles)
    }

    /// Drops everything that lived for the last launch, as its end does.
    func forgetLaunch() { delegate = AppDelegate() }

    func activate() {
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    /// Bounded and silent: it may run after the test has returned.
    func tearDown() async {
        predictions?.release()
        hardwareGate?.signal()
        files.release()
        quit()
        if let runner = delegate.stemsComponents?.runner {
            let deadline = ContinuousClock.now + .seconds(30)
            while ContinuousClock.now < deadline, runner.liveAttempts > 0 {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        offer?.cleanup()
        defaults.removePersistentDomain(forName: defaultsDomain)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Takes

    /// Writes a take's file with the app's own encoder, without recording it.
    func writeTake(_ format: AudioFormat = .wav, seconds: Double = 10.5,
                   signal: ((Int, Int) -> Float)? = nil) async throws -> URL {
        let mixFormat = try #require(EngineFixtures.MixFormat(rawValue: format.rawValue))
        let sampleRate = 48_000.0
        let frames = Int(sampleRate * seconds)
        return try await EngineFixtures.writeMix(
            mixFormat, sampleRate: sampleRate, frames: frames, in: saveDirectory, name: "recording",
            signal: signal ?? EngineFixtures.musicLike(sampleRate: sampleRate, frames: frames)
        ).standardizedFileURL
    }

    /// Records the file at `url`: a start and a clean stop in the recorder.
    /// - Parameter whileOpen: what the user, or the network, does in between.
    func record(_ url: URL, format: AudioFormat = .wav, seconds: Double = 10.5,
                whileOpen: () async -> Void = {}) async {
        recorder.setFormat(format)
        controller.fileURL = url
        await recorder.startRecording()
        #expect(recorder.state == .recording)
        await whileOpen()
        durationClock.advance(by: seconds)
        await recorder.stopRecording()
        #expect(recorder.state == .idle)
    }

    /// Writes and records a take.
    @discardableResult
    func recordTake(_ format: AudioFormat = .wav, seconds: Double = 10.5,
                    whileOpen: () async -> Void = {}) async throws -> URL {
        let url = try await writeTake(format, seconds: seconds)
        await record(url, format: format, seconds: seconds, whileOpen: whileOpen)
        return url
    }

    /// Serves the delays after a take: the runner's and the installer's, each
    /// waited for before time moves, because a wait begun after that would
    /// count from the new time.
    func passDelaysAfterTake(_ seconds: TimeInterval = 10) async {
        await waitUntil("the delays after the take, the runner's and the installer's") { clock.sleeperCount == 2 }
        clock.advance(by: seconds)
    }

    /// Serves the runner's delay after a launch.
    func passLaunchDelay() async {
        await waitUntil("the launch delay") { clock.nextDeadline == 10 }
        clock.advance(by: 10)
    }

    func waitForOutcome(_ kind: StemLastOutcome.Kind) async {
        await waitUntil("the job to end", timeout: StemsAppRig.splitTimeout) { queue.lastOutcome != nil }
        #expect(queue.lastOutcome?.outcome == kind)
        await waitUntil("the attempt to be cleaned up") { runner.currentAttempt == nil && runner.discardsInFlight == 0 }
    }

    // MARK: Looking

    /// Every file in the save folder with its bytes, by its path there.
    func savedFiles() throws -> [String: Data] {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: saveDirectory.path)
        return try paths.reduce(into: [:]) { files, path in
            let url = saveDirectory.appendingPathComponent(path)
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                files[path] = try Data(contentsOf: url)
            }
        }
    }

    func names(in folder: URL) -> Set<String>? {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)).map(Set.init)
    }

    func stemsFolder(of take: URL) -> URL {
        saveDirectory.appendingPathComponent(take.deletingPathExtension().lastPathComponent + " stems", isDirectory: true)
    }

    var stemsFolders: [String] { (names(in: saveDirectory) ?? []).filter { $0.hasSuffix(" stems") } }
    var temporaryFolders: [String] { (names(in: saveDirectory) ?? []).filter(StemLayout.isTemporaryDirectoryName) }

    func readQueueFile() throws -> StemQueueFile {
        try JSONDecoder().decode(StemQueueFile.self, from: Data(contentsOf: queueFile))
    }
}

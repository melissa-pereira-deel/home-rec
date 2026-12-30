//
//  StemsSettingsSectionRig.swift
//  HomeRecTests
//
//  The Settings popover's content in a window that is never shown, over a real
//  `StemsStatusModel`, model manager, store and queue. Tests press its buttons
//  through the accessibility tree, as VoiceOver does, so what they find is what
//  is on screen and what they press is what a click runs.
//
//  Only the download is scripted: a test says how far it is and how it ends.
//

import AppKit
import Combine
import SwiftUI
import Testing
@testable import HomeRec

/// A download that does what the test says, when it says it.
@MainActor
final class ScriptedModelDownloader: ModelDownloading {
    private(set) var started = 0
    private var progress: (@MainActor @Sendable (ModelDownloadProgress) -> Void)?
    private var ending: CheckedContinuation<Result<DownloadedModelArchive, ModelDownloadError>, Never>?
    private var permit: ModelDownloadPermit?

    nonisolated func download(_ permit: ModelDownloadPermit,
                              progress: @escaping @MainActor @Sendable (ModelDownloadProgress) -> Void)
        async throws(ModelDownloadError) -> DownloadedModelArchive {
        try await withTaskCancellationHandler {
            await begin(permit, progress)
        } onCancel: {
            Task { @MainActor in self.end(.failure(.cancelled)) }
        }.get()
    }

    nonisolated func cancel() {}

    private func begin(_ permit: ModelDownloadPermit,
                       _ progress: @escaping @MainActor @Sendable (ModelDownloadProgress) -> Void)
        async -> Result<DownloadedModelArchive, ModelDownloadError> {
        started += 1
        self.permit = permit
        self.progress = progress
        return await withCheckedContinuation { ending = $0 }
    }

    func reach(_ fraction: Double, of entry: ModelEntry) {
        progress?(ModelDownloadProgress(received: Int64((Double(entry.archiveBytes) * fraction).rounded(.up)),
                                        total: entry.archiveBytes))
    }

    func end(_ result: Result<DownloadedModelArchive, ModelDownloadError>) {
        ending?.resume(returning: result)
        ending = nil
    }
}

/// One element of the accessibility tree, as it was when it was read.
///
/// SwiftUI's elements answer AppKit's accessibility messages without declaring
/// the protocol, which is why they are asked by name.
@MainActor
struct SpokenElement {
    let role: NSAccessibility.Role?
    let label: String
    /// A container's value has a message of its own, `accessibilityValueDescription`.
    let value: String
    let hint: String
    let isSelected: Bool
    let isEnabled: Bool
    /// Of a switch. Nil for anything else.
    let isOn: Bool?
    let frame: CGRect
    let children: [SpokenElement]
    private let object: NSObject

    init(_ object: NSObject) {
        self.object = object
        func text(_ key: String) -> String { object.value(forKey: key) as? String ?? "" }
        role = object.value(forKey: "accessibilityRole") as? NSAccessibility.Role
            ?? NSAccessibility.Role(rawValue: text("accessibilityRole"))
        label = text("accessibilityLabel")
        value = [text("accessibilityValue"), text("accessibilityValueDescription")].first { !$0.isEmpty } ?? ""
        hint = text("accessibilityHelp")
        isSelected = object.value(forKey: "accessibilitySelected") as? Bool ?? false
        isEnabled = object.value(forKey: "accessibilityEnabled") as? Bool ?? false
        isOn = role == .checkBox ? (object.value(forKey: "accessibilityValue") as? NSNumber)?.boolValue : nil
        frame = (object.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .null
        children = (object.value(forKey: "accessibilityChildren") as? [NSObject] ?? []).map(SpokenElement.init)
    }

    /// SwiftUI makes no elements until an accessibility client has asked this
    /// process for something. This asks, once, and changes no setting.
    static let wakeSwiftUI: Void = {
        var windows: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
    }()

    var descendants: [SpokenElement] { children.flatMap { [$0] + $0.descendants } }
    var isButton: Bool { role == .button }
    var isSwitch: Bool { role == .checkBox }

    func press() { object.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress)) }

    /// What VoiceOver has to go on, in one line.
    var summary: String {
        // It says both where they differ.
        let words = [label, value == label ? "" : value].filter { !$0.isEmpty }.joined(separator: ", then ")
        var parts = [isSwitch ? "switch" : isButton ? "button" : "text", words]
        if let isOn { parts.append(isOn ? "on" : "off") }
        if isSelected { parts.append("selected") }
        if !isEnabled { parts.append("dimmed") }
        if !hint.isEmpty { parts.append("(\(hint))") }
        return parts.joined(separator: " ")
    }
}

@MainActor
final class StemsSettingsRig {
    /// A size as a real model has.
    static let entry = entry(terms: "MIT license")
    /// The spoken name of the button that agrees to `entry`'s terms.
    /// `StemsCopyTests` has the words; the other tests take them from here.
    nonisolated static let download = "Agree and download 48 megabytes"

    static func entry(terms: String = "MIT license", at url: URL = URL(string: "https://example.com/terms")!,
                      bytes: Int64 = 48_000_000) -> ModelEntry { ModelEntry(
        id: "model", version: "1.0.0", contract: ModelContract.cacSTFTHTDemucsV1, displayName: "Model",
        url: URL(string: "https://example.com/model.aar")!, archiveBytes: bytes,
        archiveSHA256: ModelFixtures.sha("a"), installedBytes: 176_000_000,
        licence: ModelLicence(statement: terms, url: url, termsHash: "terms-1"),
        publisher: "[maker]", trainingData: "[training data]"
    ) }

    /// Of a model this build can use, warmed up already. Its facts are not the
    /// entry's: what is on show for it must come from here.
    static let receipt = receipt(name: "Installed Model", publisher: "[its maker]",
                                 termsURL: URL(string: "https://example.com/installed-terms"))
    /// From before the facts were kept.
    static let oldReceipt = receipt(name: nil, publisher: nil, termsURL: nil)

    static func receipt(name: String?, publisher: String?, termsURL: URL?) -> ModelReceipt {
        ModelReceipt(
            id: entry.id, version: entry.version, contract: entry.contract, archiveSHA256: entry.archiveSHA256,
            source: .catalog, compiledOnOSBuild: "25A100", installedAt: ModelFixtures.fixedDate,
            contractMetadata: [
                "homerec.io": entry.contract, "homerec.sampleRate": "44100", "homerec.segmentFrames": "22050",
                "homerec.nfft": "4096", "homerec.hop": "1024", "homerec.overlap": "0.25",
                "homerec.sources": "drums,bass,other,vocals", "homerec.framing": "htdemucs",
            ],
            warmedOnOSBuild: ModelInstallEnvironment.currentOSBuild,
            displayName: name, publisher: publisher, termsURL: termsURL)
    }

    let status: StemsStatusModel
    let models: ModelManager
    /// How long the strip shows what it has to.
    let stripClock = ManualPollClock()
    /// On and off with the preference, as in the app. Nothing runs its jobs.
    let queue: StemJobQueue
    let downloader = ScriptedModelDownloader()
    let recorder: RecorderViewModel
    let mayInstall = CurrentValueSubject<Bool, Never>(true)
    /// Whether no recording's file is open.
    let isFileClosed = CurrentValueSubject<Bool, Never>(true)
    /// Where the app's end is announced.
    let center = NotificationCenter()
    let store = TemporaryModelStore()
    /// On the Desktop, by default.
    let saveLocation = MockSaveLocationProviding(directory: URL(fileURLWithPath: "/Users/me/Desktop", isDirectory: true))
    let harness: StemJobQueueHarness
    private let answers: Answers
    private let defaultsDomain = "stems-settings-\(UUID().uuidString)"

    private final class Answers {
        var canSplitStems = true
        var isOn = false
        var isQuitting = false
        var preferenceWrites: [Bool] = []
        var isAppActive = true
        var announced: [String] = []
        var onOpenURL: (() -> Void)?
        var openedURLs: [URL] = [] { didSet { onOpenURL?() } }
    }

    var onOpenURL: (() -> Void)? {
        get { answers.onOpenURL }
        set { answers.onOpenURL = newValue }
    }
    var openedURLs: [URL] { answers.openedURLs }
    /// What VoiceOver was given to say with no window open.
    var announced: [String] { answers.announced }
    /// False once another app has come forward.
    var isAppActive: Bool { get { answers.isAppActive } set { answers.isAppActive = newValue } }
    var isOn: Bool { answers.isOn }
    /// What the recorder says once Quit has begun to close its file.
    var isQuitting: Bool { get { answers.isQuitting } set { answers.isQuitting = newValue } }
    /// Everything stored as the user's choice, in order.
    var preferenceWrites: [Bool] { answers.preferenceWrites }

    /// - Parameter launches: false leaves the store and the queue unread, as
    ///   while another copy of the app has them.
    init(canSplitStems: Bool = true, installed: ModelReceipt? = nil, launches: Bool = true,
         offering entry: ModelEntry = StemsSettingsRig.entry) async throws {
        harness = try StemJobQueueHarness()
        let answers = Answers()
        answers.canSplitStems = canSplitStems
        self.answers = answers
        if let installed { try store.install(installed) }
        // It doesn't want the model, so that one put there by hand isn't warmed
        // up: no Core ML here.
        models = ModelManager(store: store.store, catalog: ModelCatalog(entries: [entry]), downloader: downloader,
                              notificationCenter: center, wantsModel: false,
                              policy: StemsRunPolicy(delayAtLaunch: 0, delayAfterTake: 0), clock: ManualPollClock())
        models.bind(recordingGate: mayInstall.eraseToAnyPublisher())
        models.bind(downloadGate: isFileClosed.eraseToAnyPublisher(), isQuitting: { answers.isQuitting })
        queue = harness.makeQueue(isEnabled: false)
        status = Self.makeStatus(models, queue, answers, stripClock)
        let defaults = try #require(UserDefaults(suiteName: defaultsDomain))
        // Else the main window opens with the first-run sheet.
        defaults.set(true, forKey: "hasCompletedOnboarding")
        saveLocation.configuredDirectory = nil
        recorder = RecorderViewModel(
            controller: MockRecordingControlling(), permissions: MockPermissionProviding(.granted), clock: ManualClock(),
            saveLocation: saveLocation,
            audioSource: MockAudioSourceProviding(), installLocation: MockInstallLocationProviding(.applications),
            defaults: defaults, notificationCenter: NotificationCenter()
        )
        status.bind(recordingGate: isFileClosed.eraseToAnyPublisher(), isQuitting: { [answers] in answers.isQuitting })
        status.follow(lastRecording: Empty<URL?, Never>())
        if launches {
            models.start()
            await waitUntil("the store to be read") { models.isStateKnown }
            await queue.load()
        }
        status.refresh()
    }

    private static func makeStatus(_ models: ModelManager, _ queue: StemJobQueue, _ answers: Answers,
                                   _ clock: ManualPollClock) -> StemsStatusModel {
        StemsStatusModel(
            models: models, queue: queue,
            preference: .init(isOn: { answers.isOn }, set: {
                answers.isOn = $0
                answers.preferenceWrites.append($0)
                queue.setEnabled($0)
            }),
            canSplitStems: { answers.canSplitStems }, openURL: { answers.openedURLs.append($0) },
            isAppActive: { answers.isAppActive }, announce: { answers.announced.append($0) }, clock: clock
        )
    }

    /// Over the same model, jobs and choice, and with no memory of what was
    /// agreed to: a failure on show is one from before this launch.
    func statusOfTheNextLaunch() -> StemsStatusModel { makeStatus(over: queue) }

    func makeStatus(over queue: StemJobQueue,
                    lastRecording: some Publisher<URL?, Never> = Empty<URL?, Never>()) -> StemsStatusModel {
        let status = Self.makeStatus(models, queue, answers, stripClock)
        status.bind(recordingGate: isFileClosed.eraseToAnyPublisher(), isQuitting: { [answers] in answers.isQuitting })
        status.follow(lastRecording: lastRecording)
        status.refresh()
        return status
    }

    /// Recordings that ended just now, and wait for their stems.
    @discardableResult
    func finishTakes(_ count: Int = 1) async throws -> [StemJob] {
        for _ in 0..<count { try await harness.finalizeNewTake(into: queue) }
        await settle()
        return queue.jobs.suffix(count)
    }

    /// Runs one job to its end, as the runner does.
    func finish(_ job: StemJob, with result: StemAttemptResult) async throws {
        let attempt = try #require(queue.beginAttempt(jobID: job.id))
        queue.finishAttempt(attempt, with: result)
        await settle()
    }

    func cleanUp() {
        downloader.end(.failure(.cancelled))
        harness.cleanUp()
        store.cleanup()
        UserDefaults.standard.removePersistentDomain(forName: defaultsDomain)
    }

    // MARK: Every state

    /// The states of the panel, by the name of their picture.
    enum Scene: String, CaseIterable, Sendable {
        case off = "01-off"
        case consent = "02-consent"
        case downloading = "04-downloading"
        case settingUp = "05-setting-up"
        case on = "06-on"
        case downloadFailed = "07-download-failed"
        case noConnection = "08-no-connection"
        case notEnoughSpace = "09-not-enough-space"
        case hidden = "10-hidden"
        case notKnownYet = "11-not-known-yet"
        case waitingForRecording = "12-waiting-for-recording"
        case offModelHere = "13-off-model-here"
        case downloadNotAvailable = "14-download-not-available"
        case onOldReceipt = "15-on-old-receipt"
        case notWorking = "16-not-working"

        @MainActor fileprivate var installed: ModelReceipt? {
            switch self {
            case .on, .offModelHere: receipt
            case .onOldReceipt: oldReceipt
            default: nil
            }
        }
    }

    /// Reached the way a user reaches it.
    static func showing(_ scene: Scene) async throws -> StemsSettingsRig {
        let rig = try await StemsSettingsRig(canSplitStems: scene != .hidden, installed: scene.installed,
                                             launches: scene != .notKnownYet)
        switch scene {
        case .off, .offModelHere, .hidden, .notKnownYet: break
        case .consent, .on, .onOldReceipt: rig.status.chooseOn(in: .settings)
        case .waitingForRecording: await rig.askDuringARecording()
        case .downloading: await rig.startDownload(reaching: 0.34)
        case .settingUp:
            rig.mayInstall.send(false)
            await rig.startDownload(reaching: 1)
            try rig.finishDownload()
            await waitUntil("the setting up") { rig.status.settings == .on(.settingUp) }
        case .downloadFailed: await rig.failDownload(.other(.timeout))
        case .noConnection: await rig.failDownload(.offline)
        case .notEnoughSpace: await rig.failDownload(.noSpace(requiredBytes: 224_000_000))
        case .downloadNotAvailable: await rig.failDownload(.withdrawn)
        case .notWorking:
            await rig.startDownload(reaching: 1)
            rig.downloader.end(.success(try .lost(in: rig.store.store)))
            await waitUntil("the failure") { rig.status.settings.isFailure }
        }
        return rig
    }

    /// Download, pressed while a recording's file is open.
    func askDuringARecording() async {
        isFileClosed.send(false)
        status.chooseOn(in: .settings)
        status.confirmDownload()
        // Until whatever would start it has had its chance.
        await settle()
    }

    func startDownload(reaching fraction: Double) async {
        let before = downloader.started
        status.chooseOn(in: .settings)
        status.confirmDownload()
        await waitUntil("the download") { downloader.started == before + 1 }
        downloader.reach(fraction, of: Self.entry)
    }

    /// Hands over an archive that will not extract.
    func finishDownload() throws {
        let staging = try store.store.makeStaging()
        let archive = staging.appending(path: "archive.aar", directoryHint: .notDirectory)
        try Data("no archive".utf8).write(to: archive)
        downloader.end(.success(DownloadedModelArchive(entry: Self.entry, staging: staging, archive: archive)))
    }

    func failDownload(_ error: ModelDownloadError) async {
        await startDownload(reaching: 0.1)
        downloader.end(.failure(error))
        await waitUntil("the failure") { status.settings.isFailure }
    }
}

extension DownloadedModelArchive {
    /// All there, and gone before it was put in place: a model that came and
    /// can't be used, without Core ML.
    @MainActor static func lost(in store: ModelStore) throws -> DownloadedModelArchive {
        let staging = try store.makeStaging()
        return DownloadedModelArchive(entry: StemsSettingsRig.entry, staging: staging,
                                      archive: staging.appending(path: "archive.aar", directoryHint: .notDirectory))
    }
}

/// Settings on screen, except that the window never is.
@MainActor
final class HostedSettings {
    /// The size the popover asks for.
    private(set) var size = CGSize.zero
    private let controller: NSHostingController<AnyView>
    private var hosting: NSView { controller.view }
    private let window: NSWindow

    convenience init(_ rig: StemsSettingsRig, stems: Bool = true) {
        self.init(AnyView(
            SettingsPopoverContent(stems: stems ? rig.status : nil)
                // What the glass measures over a mid-grey desktop. An offscreen
                // window has no desktop to blur.
                .heldToTop(over: Color(glassHex: 0x26282E))
                .homeRecTheme()
                .environmentObject(rig.recorder)
        ))
    }

    init(_ view: AnyView) {
        controller = NSHostingController(rootView: view)
        controller.sizingOptions = []
        controller.view.appearance = NSAppearance(named: .darkAqua)
        window = DoubleResolutionWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 900),
                                        styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Not as the window's own content, which AppKit keeps at the size SwiftUI
        // asks for: a popover still on its way to that size is another size.
        window.contentView?.addSubview(controller.view)
        layOut()
    }

    /// Text drawn as on a Retina display, whatever this Mac has.
    private final class DoubleResolutionWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    /// Gives the view the size it asks for, as a popover does.
    /// - Parameter height: another height, as while a popover is still growing.
    func layOut(height: CGFloat? = nil) {
        turn()
        size = controller.sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        hosting.frame = CGRect(x: 0, y: 0, width: size.width, height: height ?? size.height)
        window.layoutIfNeeded()
        turn()
        #expect(hosting.bounds.height == height ?? size.height, "the window is not as high as asked")
    }

    /// SwiftUI applies a change in what it observes on the next turn.
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    /// Shows something else in the same place.
    func show(_ view: AnyView) {
        controller.rootView = view
        layOut()
    }

    /// Everything on screen now.
    func read(height: CGFloat? = nil) -> SpokenElement {
        SpokenElement.wakeSwiftUI
        layOut(height: height)
        // The first question only makes SwiftUI build the answer.
        _ = SpokenElement(hosting)
        turn()
        return SpokenElement(hosting)
    }

    /// The group with this label, and what is in it.
    func group(_ label: String, height: CGFloat? = nil) -> SpokenElement? {
        read(height: height).descendants.first { $0.role == .group && $0.label == label }
    }

    func stems(height: CGFloat? = nil) -> SpokenElement? { group(StemsCopy.spokenLabel, height: height) }

    /// The panel's words and controls, in reading order.
    func panel(height: CGFloat? = nil) -> [SpokenElement] { stems(height: height)?.children ?? [] }

    /// The panel as VoiceOver has it, a line for each thing in it.
    var spoken: [String] { panel().map(\.summary) }

    /// Presses a button or the switch of the panel.
    func press(_ label: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let control = panel().first { ($0.isButton || $0.isSwitch) && $0.label == label }
        try #require(control, "there is no \(label)", sourceLocation: sourceLocation).press()
        layOut()
    }

    func pressSwitch(sourceLocation: SourceLocation = #_sourceLocation) throws {
        try press("Split new recordings into stems", sourceLocation: sourceLocation)
    }

    /// Where an element is, from the top left of the content.
    func position(of element: SpokenElement) -> CGRect {
        let frame = window.convertFromScreen(element.frame)
        // To a hundredth: a conversion to the screen and back is not exact.
        func rounded(_ value: CGFloat) -> CGFloat { (value * 100).rounded() / 100 }
        return CGRect(x: rounded(frame.minX), y: rounded(hosting.bounds.height - frame.maxY),
                      width: rounded(frame.width), height: rounded(frame.height))
    }
}

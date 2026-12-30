//
//  StemsStatusLineRig.swift
//  HomeRecTests
//
//  The line under Show in Finder, on the two real surfaces, over the real
//  status model and queue. No window is ever shown: a surface lives in a window
//  that is never ordered in and only claims to be, and is used through what a
//  user has. The pointer and the keyboard arrive as events, VoiceOver as the
//  accessibility tree, and the eye as pixels.
//

import AppKit
import Combine
import SwiftUI
import Testing
@testable import HomeRec

/// A recorder with a recording on show, and the stems model that follows it.
@MainActor
final class StemsStatusLineRig {
    static let fileName = "recording_2026-12-26_10-42-18.wav"
    static let longFileName = "Studio rehearsal, second half with everyone_2026-12-26_15-09-54.wav"

    let harness: StemJobQueueHarness
    let queue: StemJobQueue
    let status: StemsStatusModel
    let recorder: CountingRecorder
    let controller = MockRecordingControlling()
    let permissions: MockPermissionProviding
    /// The recording on show, once `showTake` has been called.
    private(set) var take: URL?

    let audioSource = MockAudioSourceProviding()
    let models: ModelManager
    let downloader = ScriptedModelDownloader()
    /// How long the strip shows what it has to.
    let stripClock = ManualPollClock()

    /// False keeps a finished download in "Setting up".
    private let mayInstall = CurrentValueSubject<Bool, Never>(true)
    private let choice = Choice()
    private final class Choice { var isOn = true }
    /// The preference by itself, without what Off does to the queue.
    var isOn: Bool {
        get { choice.isOn }
        set { choice.isOn = newValue }
    }
    private let runner = SpyStemJobRunner()
    private let store = TemporaryModelStore()
    private let news = News()

    /// What VoiceOver was given to say with no window open: nothing, but for a
    /// setup that a test has fail, and that once.
    private final class News {
        var said: [String] = []
        var expected = 0
    }
    private let defaults: UserDefaults
    private let defaultsDomain = "stems-line-\(UUID().uuidString)"

    init(permission: PermissionStatus = .granted, folder: String = "Desktop", isFolderUnavailable: Bool = false,
         install: InstallLocation = .applications) async throws {
        harness = try StemJobQueueHarness()
        queue = harness.makeQueue()
        queue.runner = runner
        defaults = try #require(UserDefaults(suiteName: defaultsDomain))
        // Else the main window opens with the first-run sheet.
        defaults.set(true, forKey: "hasCompletedOnboarding")
        let location = MockSaveLocationProviding(directory: URL(fileURLWithPath: "/Users/me/\(folder)", isDirectory: true))
        if folder == "Desktop" { location.configuredDirectory = nil }
        if isFolderUnavailable {
            location.configuredDirectory = URL(fileURLWithPath: "/Volumes/Studio backup, second drive", isDirectory: true)
            location.isConfiguredLocationUnavailable = true
        }
        permissions = MockPermissionProviding(permission)
        recorder = CountingRecorder(
            controller: controller, permissions: permissions, clock: ManualClock(),
            saveLocation: location, audioSource: audioSource,
            installLocation: MockInstallLocationProviding(install), defaults: defaults,
            installNoticePresenter: {}, notificationCenter: NotificationCenter()
        )
        models = ModelManager(store: store.store, catalog: ModelCatalog(entries: [StemsSettingsRig.entry]),
                              downloader: downloader, notificationCenter: NotificationCenter(), wantsModel: false,
                              policy: StemsRunPolicy(delayAtLaunch: 0, delayAfterTake: 0), clock: ManualPollClock())
        models.bind(recordingGate: mayInstall.eraseToAnyPublisher())
        models.bind(downloadGate: Just(true).eraseToAnyPublisher(), isQuitting: { false })
        status = StemsStatusModel(
            models: models,
            queue: queue,
            preference: StemsStatusModel.Preference(isOn: { [choice] in choice.isOn }, set: { [choice] in choice.isOn = $0 }),
            canSplitStems: { true },
            openURL: { _ in Issue.record("the line opens no page") },
            isAppActive: { true },
            announce: { [news] in news.said.append($0) },
            clock: stripClock
        )
        status.bind(recordingGate: Just(true).eraseToAnyPublisher(), isQuitting: { false })
        status.follow(lastRecording: recorder.$lastRecordingURL)
        await queue.load()
        await settle()
    }

    func cleanUp() {
        #expect(news.said.count == news.expected, "announced: \(news.said)")
        downloader.end(.failure(.cancelled))
        harness.cleanUp()
        store.cleanup()
        defaults.removePersistentDomain(forName: defaultsDomain)
    }

    // MARK: The recording's job

    /// Ends a take, which the recorder then shows and the queue is given.
    @discardableResult
    func showTake(_ name: String = fileName) async throws -> URL {
        let url = try harness.makeTakeFile(name)
        queue.takeDidFinalize(harness.take(at: url))
        await queue.waitUntilSettled()
        recorder.lastRecordingURL = url
        take = url
        await settle()
        return url
    }

    /// Agrees to the download, which then ends with `error`.
    func failSetup(_ error: ModelDownloadError) async throws { try await failSetup(with: .failure(error)) }

    private func failSetup(with end: Result<DownloadedModelArchive, ModelDownloadError>) async throws {
        news.expected += 1
        models.start()
        await waitUntil("the store to be read") { status.settings == .off }
        status.chooseOn(in: .settings)
        status.confirmDownload()
        await waitUntil("the download") { downloader.started == 1 }
        downloader.end(end)
        await waitUntil("the failure") { status.settings.isFailure && !news.said.isEmpty }
    }

    /// Agrees to the download, which brings a model that can't be used.
    func failWithAModelThatIsHere() async throws { try await failSetup(with: .success(try .lost(in: store.store))) }

    /// The question that Off asks is announced as well.
    func turnOff() {
        if !queue.unfinishedJobs.isEmpty { news.expected += 1 }
        status.chooseOff(in: .settings)
        status.confirmOff()
    }

    /// Try again, wherever it is, and the next try fails too.
    func failAgain(_ error: ModelDownloadError, after press: () -> Void) async {
        let started = downloader.started
        press()
        await waitUntil("the next download") { downloader.started == started + 1 }
        await failDownload(error)
    }

    /// Ends the download that is under way.
    func failDownload(_ error: ModelDownloadError) async {
        news.expected += 1
        downloader.end(.failure(error))
        await waitUntil("the failure") { status.settings.isFailure && news.said.count == news.expected }
    }

    /// The popover keeps the height that something of stems has just freed until
    /// this wait is over.
    func letPopoverShrink() async {
        await waitUntil("the popover's wait") { stripClock.sleeperCount > 0 }
        stripClock.advance(by: 0.5)
        await settle()
    }

    /// Hands over an archive that will not extract, and is not tried.
    func stayInSetup() async throws {
        mayInstall.send(false)
        let staging = try store.store.makeStaging()
        let archive = staging.appending(path: "archive.aar", directoryHint: .notDirectory)
        try Data("no archive".utf8).write(to: archive)
        downloader.end(.success(DownloadedModelArchive(entry: StemsSettingsRig.entry, staging: staging, archive: archive)))
        await waitUntil("the setting up") { status.settings == .on(.settingUp) }
    }

    func begin() throws -> StemAttempt {
        let path = StemPath.canonical(try #require(take))
        let job = try #require(queue.jobs.last { $0.takePath == path })
        return try #require(queue.beginAttempt(jobID: job.id))
    }

    /// The next recording, which is on show from here.
    func beginAnother() async throws -> StemAttempt {
        try await showTake("recording_2026-12-26_11-05-40.wav")
        return try begin()
    }

    func finish(_ attempt: StemAttempt, with result: StemAttemptResult) async {
        queue.finishAttempt(attempt, with: result)
        await settle()
    }

    /// Splits the recording on show, start to finish. The folder is made only
    /// if asked for: the model never looks for it.
    @discardableResult
    func finishStems(makingFolder: Bool = false) async throws -> URL {
        let folder = harness.saveDirectory.appendingPathComponent("recording stems", isDirectory: true)
        if makingFolder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        await finish(try begin(), with: .done(folder: folder))
        return folder
    }
}

/// What the job of the recording on show has come to, where that has a line.
enum StemsLineCase: String, CaseIterable, Sendable {
    case making, paused, battery, lowPower, failed, noSpace

    var line: StemsLine {
        switch self {
        case .making: .making(StemsPercent(fraction: 0.34))
        case .paused: .paused(.busyOrHot)
        case .battery: .paused(.battery)
        case .lowPower: .paused(.lowPowerMode)
        case .failed: .failed
        case .noSpace: .noSpace(requiredBytes: 1_200_000_000)
        }
    }
}

extension StemsStatusLineRig {
    /// Shows a recording and takes its job to `target`, the way the queue does.
    func showTake(_ name: String = fileName, at target: StemsLineCase) async throws {
        try await showTake(name)
        switch target {
        case .making: queue.reportProgress(0.345, for: try begin())
        case .paused, .battery, .lowPower:
            _ = try begin()
            queue.setPauseReasons([target == .paused ? .thermal : target == .battery ? .battery : .lowPowerMode])
        case .failed: await finish(try begin(), with: .failed(.engine))
        case .noSpace: await finish(try begin(), with: .failed(.insufficientSpace(requiredBytes: 1_200_000_000)))
        }
        await settle()
        #expect(status.line == target.line)
    }
}

/// What a recording can wait for. None of it has a line.
enum StemsWaitCase: String, CaseIterable, Sendable {
    case itsTurn, anotherRecording, anotherThatIsPaused, setup, failedSetup, pausedInFailedSetup, failedWithItsModel
}

extension StemsStatusLineRig {
    func showTake(waitingFor wait: StemsWaitCase) async throws {
        if wait == .anotherRecording || wait == .anotherThatIsPaused { try await harness.finalizeNewTake(into: queue) }
        if wait == .setup || wait == .failedSetup || wait == .pausedInFailedSetup { try await failSetup(.offline) }
        try await showTake()
        switch wait {
        case .itsTurn, .anotherRecording, .failedSetup: break
        case .anotherThatIsPaused, .pausedInFailedSetup: queue.setPauseReasons([.battery])
        case .setup: try await downloadAgain(reaching: 0.341)
        case .failedWithItsModel:
            await finish(try begin(), with: .failed(.engine))
            try await failSetup(.other(.timeout))
        }
        await settle()
        #expect(queue.jobs.contains { $0.takePath == take.map(StemPath.canonical) })
    }
}

/// What the strip about the model says.
enum StemsStripCase: String, CaseIterable, Sendable {
    case failed, noConnection, noSpace, notAvailable, downloading, settingUp, notWorking
    /// The updater can't be asked.
    case notAvailableNoUpdater

    var strip: StemsModelStrip {
        switch self {
        case .failed: .failed(.download)
        case .noConnection: .failed(.noConnection)
        case .noSpace: .failed(.notEnoughSpace(requiredBytes: 224_000_000))
        case .notAvailable, .notAvailableNoUpdater: .failed(.downloadNotAvailable)
        case .downloading: .downloading(StemsPercent(fraction: 0.34))
        case .settingUp: .settingUp
        case .notWorking: .failed(.notWorking)
        }
    }

    var button: StemsModelStrip.Action? { self == .notAvailableNoUpdater ? nil : strip.action }
}

extension StemsStatusLineRig {
    /// Takes the setup to `target`, by a first failure and Try again.
    func showStrip(_ target: StemsStripCase) async throws {
        status.canCheckForUpdates = { target != .notAvailableNoUpdater }
        switch target {
        case .failed, .downloading, .settingUp: try await failSetup(.other(.timeout))
        case .noConnection: try await failSetup(.offline)
        case .noSpace: try await failSetup(.noSpace(requiredBytes: 224_000_000))
        case .notAvailable, .notAvailableNoUpdater: try await failSetup(.withdrawn)
        case .notWorking: try await failWithAModelThatIsHere()
        }
        if target == .downloading || target == .settingUp {
            try await downloadAgain(reaching: 0.341)
        }
        if target == .settingUp { try await stayInSetup() }
        #expect(status.strip == target.strip)
    }

    /// Try again on the strip, and the least time that it shows is over.
    func downloadAgain(reaching fraction: Double) async throws {
        let started = downloader.started
        status.runStripAction()
        await waitUntil("the next download") { downloader.started == started + 1 && stripClock.sleeperCount == 1 }
        stripClock.advance(by: 1)
        downloader.reach(fraction, of: StemsSettingsRig.entry)
        await settle()
    }
}

/// Counts how often the recording UI's own bodies run, by what only they read.
final class CountingRecorder: RecorderViewModel {
    /// Read by the window's body and the popover's, and by nothing else.
    private(set) var surfaceBodies = 0
    /// Read by `RecordingControls` alone.
    private(set) var controlsBodies = 0

    override var statusText: String {
        surfaceBodies += 1
        return super.statusText
    }

    override var recordingDrag: RecordingDrag? {
        controlsBodies += 1
        return super.recordingDrag
    }
}

enum StemsSurface: String, CaseIterable, Sendable {
    case window, popover

    @MainActor
    func view(_ rig: StemsStatusLineRig, stems: StemsStatusModel?) -> AnyView {
        view(of: rig.recorder, stems: stems)
    }

    @MainActor
    func view(of recorder: RecorderViewModel, stems: StemsStatusModel?) -> AnyView {
        switch self {
        case .window: return AnyView(RecorderView(stems: stems).environmentObject(recorder))
        case .popover: return AnyView(MenuBarPopoverView(stems: stems).environmentObject(recorder))
        }
    }

    /// What has to sit behind the surface for its ground to be the tone that
    /// the design system measures contrast against. The shipped glass blurs the
    /// desktop, which these windows don't have; the popover paints its own tint
    /// over whatever is behind.
    var ground: Color { Color(glassHex: self == .window ? 0x26282E : 0x35373D) }
}

// MARK: - A surface nobody sees

/// Never ordered in. It says it is on screen when a test wants the code under
/// test to think so, has the pointer where a test puts it, and draws at 2x on
/// any display.
final class UnseenWindow: NSWindow {
    /// The corner, where no control is. SwiftUI takes no notice of a pointer
    /// that was outside the window when the views were put in.
    static let awayFromControls = NSPoint(x: 2, y: 2)

    var claimsToBeOnScreen = true
    var pointer = awayFromControls

    override var backingScaleFactor: CGFloat { 2 }
    override var isVisible: Bool { claimsToBeOnScreen }
    override var occlusionState: NSWindow.OcclusionState { claimsToBeOnScreen ? .visible : [] }
    override var canBecomeKey: Bool { true }
    override var isKeyWindow: Bool { claimsToBeOnScreen }
    /// Whether a button takes the keyboard, which is up to "Keyboard navigation"
    /// in System Settings. AppKit and SwiftUI both ask the window, by this name.
    var hasKeyboardNavigation = false
    @objc(_allowsAnyValidResponder) private func buttonsTakeTheKeyboard() -> Bool { hasKeyboardNavigation }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }

    /// AppKit orders a window in, for anyone to see, to show a sheet on it. So
    /// it gets none, and closing the surface says so: here is outside any test.
    private(set) var refusedSheets = 0
    override func beginSheet(_ sheet: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        refusedSheets += 1
    }

    /// AppKit can keep a window longer than its test does, and the app's other
    /// tests ask for the windows on screen.
    override func close() {
        claimsToBeOnScreen = false
        contentViewController = nil
        contentView = nil
        super.close()
    }
}

@MainActor
final class UnseenSurface {
    let window: UnseenWindow
    let hosting: NSHostingView<AnyView>
    /// Never shown. It only posts what AppKit posts for the real one, whose
    /// place `window` takes.
    private let popover = NSPopover()

    convenience init(_ surface: StemsSurface, _ rig: StemsStatusLineRig, stems: StemsStatusModel?,
                     contrast: ColorSchemeContrast = .standard, reduceMotion: Bool = false,
                     hasKeyboardNavigation: Bool = false) async {
        // Closed until it has been laid out, whatever was open before it.
        stems?.follow(NSPopover())
        await self.init(surface.view(rig, stems: stems)
            .background(surface.ground)
            .homeRecTheme()
            // The public keys are read-only. These are the ones the system
            // settings write, so a view that reads one itself follows it too.
            .environment(\._colorSchemeContrast, contrast)
            .environment(\._accessibilityReduceMotion, reduceMotion), hasKeyboardNavigation: hasKeyboardNavigation)
        guard surface == .popover, let stems else { return }
        stems.follow(popover)
        openPopover()
        await update()
    }

    /// The popover has closed, and has opened again. Its views stay as they are.
    func closePopover() { NotificationCenter.default.post(name: NSPopover.didCloseNotification, object: popover) }
    func openPopover() { NotificationCenter.default.post(name: NSPopover.didShowNotification, object: popover) }

    init(_ root: some View, hasKeyboardNavigation: Bool = false) async {
        Self.setAccessibility(on: true)
        hosting = NSHostingView(rootView: AnyView(root.environment(\.displayScale, 2)))
        hosting.appearance = NSAppearance(named: .darkAqua)
        window = UnseenWindow(contentRect: CGRect(origin: .zero, size: hosting.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasKeyboardNavigation = hasKeyboardNavigation
        window.appearance = hosting.appearance
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = hosting
        await update()
    }

    func close() {
        #expect(window.refusedSheets == 0, "a sheet would have put this window on the screen")
        window.close()
        Self.setAccessibility(on: false)
    }

    /// Lets the views catch up with their models, and the window with them.
    func update() async {
        for _ in 0..<3 {
            await settle()
            window.setContentSize(hosting.fittingSize)
            window.layoutIfNeeded()
        }
    }

    // MARK: Looking

    /// Drawn into a bitmap at 2x, so no screen is involved.
    func render() -> RenderedSurface {
        let size = hosting.bounds.size
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        rep.size = size
        // Twice, because SwiftUI brings its layers up to date only on being
        // drawn, and that undoes what is prepared before it.
        for _ in 0..<2 {
            Self.prepareForDrawing(hosting)
            rep.bitmapData?.update(repeating: 0, count: rep.bytesPerRow * rep.pixelsHigh)
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
        }
        return RenderedSurface(rep: rep)
    }

    /// The blur has nothing to blur here. And drawn like this, a capsule's
    /// outline with a continuous corner gets stray ticks that a screen doesn't
    /// show.
    private static func prepareForDrawing(_ view: NSView) {
        if view is NSVisualEffectView { view.isHidden = true }
        view.subviews.forEach(prepareForDrawing)
        func round(_ layer: CALayer) {
            layer.cornerCurve = .circular
            layer.sublayers?.forEach(round)
        }
        if let layer = view.layer { round(layer) }
    }

    // MARK: Pointing and typing

    /// Moves the pointer to a point given from the top left, or away.
    func point(at place: CGPoint?) async {
        window.pointer = place.map { NSPoint(x: $0.x, y: hosting.bounds.height - $0.y) } ?? UnseenWindow.awayFromControls
        if let event = NSEvent.mouseEvent(
            with: .mouseMoved, location: window.pointer, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ) { hosting.mouseMoved(with: event) }
        await update()
    }

    /// Gives the keyboard to the control at `frame`, as Tab does with keyboard
    /// navigation on. That is a setting of the Mac's user, so no test can rely
    /// on Tab itself. False if no control there can take it.
    func focus(controlAt frame: CGRect) async -> Bool {
        // The views that take the keyboard are there only in a key window.
        window.becomeKey()
        window.recalculateKeyViewLoop()
        await update()
        let views = hosting.subviews.filter { "\(type(of: $0))".contains("KeyView") }
        guard let view = views.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(frame) }) else { return false }
        let hasFocus = window.makeFirstResponder(view)
        await update()
        return hasFocus
    }

    func pressSpace() async { await press(" ", keyCode: 49) }
    func pressReturn() async { await press("\r", keyCode: 36) }

    private func press(_ key: String, keyCode: UInt16) async {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode
            ) { send(event) }
        }
        await update()
    }

    /// A click, at a point given from the top left.
    ///
    /// SwiftUI takes clicks only in a window that is really ordered in. So it
    /// is, for that long: transparent, far off every screen, behind everything,
    /// and without making the app active. The main window's face takes none even
    /// so; the popover's and Settings' do.
    func click(at place: CGPoint) async {
        await whileOrderedIn {
            await point(at: place)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(
                    with: type, location: window.pointer, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ) { send(event) }
            }
            await update()
        }
    }

    private func whileOrderedIn(_ body: @MainActor () async -> Void) async {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        await body()
        window.orderOut(nil)
    }

    /// Whether a click at a point given from the top left is AppKit's switch's
    /// own, with nothing over it that takes the click first.
    func isSwitchClicked(at place: CGPoint) -> Bool {
        guard let view = switchView, let above = hosting.superview else { return false }
        let point = NSPoint(x: place.x, y: hosting.bounds.height - place.y)
        return hosting.hitTest(above.convert(point, from: nil))?.isDescendant(of: view) == true
    }

    /// What the switch does with a click of its own, by AppKit's own action.
    ///
    /// Not by mouse events: the switch waits for the end of the click in a loop
    /// of its own, which takes it from the app's queue. The queue works out
    /// anew where in the window an event is, from what the window server knows
    /// of the window. With the display asleep that was thousands of points off,
    /// so the click ended outside the switch and did nothing. `click(at:)`
    /// hands over the events it made, not the queue's.
    func pressSwitch() async {
        switchView?.performClick(nil)
        await update()
    }

    /// Gives the keyboard to the switch, which is a view of AppKit's own.
    func focusSwitch() async -> Bool {
        window.becomeKey()
        window.recalculateKeyViewLoop()
        await update()
        guard let view = switchView else { return false }
        let hasFocus = window.makeFirstResponder(view)
        await update()
        return hasFocus
    }

    var hasSwitchFocus: Bool {
        guard let view = switchView, let responder = window.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    private var switchView: NSSwitch? {
        func find(_ view: NSView) -> NSSwitch? { view as? NSSwitch ?? view.subviews.lazy.compactMap(find).first }
        return find(hosting)
    }

    /// A press by VoiceOver, which has a place of its own and leaves the
    /// keyboard's alone.
    func voiceOverPress(_ element: LiveSpokenElement) async {
        // Whatever an earlier test clicked is not what the app is handling now.
        if let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, subtype: 0, data1: 0, data2: 0
        ) { send(event) }
        element.press()
        await update()
    }

    /// By way of the app's own queue, which is what makes it `currentEvent`.
    /// Only this app's queue: nothing reaches another one.
    private func send(_ event: NSEvent) {
        NSApp.postEvent(event, atStart: true)
        let next = NSApp.nextEvent(matching: NSEvent.EventTypeMask(type: event.type), until: nil,
                                   inMode: .default, dequeue: true)
        #expect(next?.type == event.type)
        window.sendEvent(event)
    }

    /// The label of the button that has the keyboard, or nil if none has.
    var focusedButton: String? {
        guard let view = window.firstResponder as? NSView, view.window === window else { return nil }
        let place = view.convert(view.bounds, to: hosting).insetBy(dx: -1, dy: -1)
        return elements.first { $0.role == NSAccessibility.Role.button.rawValue && place.contains($0.frame) }?.label
    }

    // MARK: VoiceOver

    /// SwiftUI builds its accessibility tree only once somebody reads it, and
    /// this is how an assistive app tells one process that it does.
    private static func setAccessibility(on: Bool) {
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        guard NSApp.responds(to: selector) else { return }
        NSApp.perform(selector, with: NSNumber(value: on), with: "AXEnhancedUserInterface")
    }

    /// Everything VoiceOver can land on, in reading order.
    var elements: [LiveSpokenElement] {
        func walk(_ object: NSObject) -> [LiveSpokenElement] {
            let children = LiveSpokenElement.read(object, "accessibilityChildren") as? [NSObject] ?? []
            return [LiveSpokenElement(object: object, window: window)] + children.flatMap(walk)
        }
        return walk(hosting)
    }

    func element(_ label: String) -> LiveSpokenElement? { elements.first { $0.label == label } }

    /// The line itself, not its buttons.
    var line: LiveSpokenElement? { element(StemsCopy.spokenLabel) }
    var cancelButton: LiveSpokenElement? { element(StemsCopy.spokenCancelStems) }
    /// The line's, not the strip's.
    var tryAgainButton: LiveSpokenElement? {
        elements.first { $0.label == StemsCopy.tryAgain && $0.help != StemsCopy.spokenTryDownloadAgainHint }
    }
    var showInFinder: LiveSpokenElement? { element("Show in Finder") }

    /// What the strip says, and its button. Try again there and on the line
    /// under a recording are told apart by what they do.
    var strip: LiveSpokenElement? {
        elements.first { $0.role == NSAccessibility.Role.staticText.rawValue && $0.label?.contains("tems model") == true }
    }
    var stripButton: LiveSpokenElement? {
        elements.first { $0.label == StemsCopy.checkForUpdates || $0.help == StemsCopy.spokenTryDownloadAgainHint }
    }
    /// The panel's switch.
    var toggle: LiveSpokenElement? { elements.first { $0.role == NSAccessibility.Role.checkBox.rawValue } }
}

/// One element of the accessibility tree, asked anew each time, unlike
/// `SpokenElement`, which keeps what it read. SwiftUI's own are not typed as
/// accessibility elements, and answer to the same names.
@MainActor
struct LiveSpokenElement {
    let object: NSObject
    let window: NSWindow

    static func read(_ object: NSObject, _ name: String) -> Any? {
        object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil
    }

    var label: String? { Self.read(object, "accessibilityLabel") as? String }
    var value: String? { Self.read(object, "accessibilityValue") as? String }
    var help: String? { Self.read(object, "accessibilityHelp") as? String }
    var role: String? { Self.read(object, "accessibilityRole") as? String }
    /// Of a switch.
    var isOn: Bool? { (Self.read(object, "accessibilityValue") as? NSNumber)?.boolValue }

    /// In the surface, from its top left.
    var frame: CGRect {
        let onScreen = (Self.read(object, "accessibilityFrame") as? NSValue)?.rectValue ?? .null
        let inWindow = window.convertFromScreen(onScreen)
        return CGRect(x: inWindow.minX, y: window.contentLayoutRect.height - inWindow.maxY,
                      width: inWindow.width, height: inWindow.height)
    }

    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    var actions: [NSAccessibilityCustomAction] {
        Self.read(object, "accessibilityCustomActions") as? [NSAccessibilityCustomAction] ?? []
    }

    func press() { _ = object.perform(NSSelectorFromString("accessibilityPerformPress")) }
}

/// The pixels of one surface.
struct RenderedSurface {
    let rep: NSBitmapImageRep

    var size: CGSize { CGSize(width: rep.pixelsWide / 2, height: rep.pixelsHigh / 2) }
    var png: Data? { rep.representation(using: .png, properties: [:]) }

    /// The rows from `top` to `bottom`, in points from the top.
    private func rows(_ top: CGFloat, _ bottom: CGFloat) -> Data {
        let first = max(0, Int(top * 2)), last = min(rep.pixelsHigh, Int(bottom * 2))
        guard let data = rep.bitmapData, first < last else { return Data() }
        return Data(bytes: data + first * rep.bytesPerRow, count: (last - first) * rep.bytesPerRow)
    }

    func isSame(as other: RenderedSurface) -> Bool {
        rep.pixelsWide == other.rep.pixelsWide && rep.pixelsHigh == other.rep.pixelsHigh
            && rows(0, size.height) == other.rows(0, size.height)
    }

    /// Whether everything above `bottom` is the same, pixel for pixel.
    func isSame(as other: RenderedSurface, above bottom: CGFloat) -> Bool {
        let mine = rows(0, bottom)
        return !mine.isEmpty && mine == other.rows(0, bottom)
    }

    /// The brightest pixel in a part of the surface, from 0 to 1.
    func brightest(in area: CGRect) -> CGFloat {
        var brightest = 0
        for y in max(0, Int(area.minY * 2))..<min(rep.pixelsHigh, Int(area.maxY * 2)) {
            for x in max(0, Int(area.minX * 2))..<min(rep.pixelsWide, Int(area.maxX * 2)) {
                guard let data = rep.bitmapData else { return 0 }
                brightest = max(brightest, Int(data[y * rep.bytesPerRow + x * rep.samplesPerPixel]))
            }
        }
        return CGFloat(brightest) / 255
    }

    /// How far a pixel is from the one at `ground`, at the most in any color.
    private func contrast(_ place: Int, with ground: Int) -> Int {
        guard let data = rep.bitmapData else { return 0 }
        return (0..<3).map { abs(Int(data[place + $0]) - Int(data[ground + $0])) }.max() ?? 0
    }

    /// Where, in the lowest `height` points, something is drawn here and nothing
    /// in `other`.
    func ink(inLowest height: CGFloat, notIn other: RenderedSurface) -> [Int] {
        let first = (rep.pixelsHigh - Int(height * 2)) * rep.bytesPerRow, corner = lowestCorner
        return stride(from: first, to: corner, by: rep.samplesPerPixel).filter {
            contrast($0, with: corner) > 60 && other.contrast($0, with: corner) < 6
        }
    }

    /// Whether any of `ink` can be seen here.
    func shows(_ ink: [Int]) -> Bool { ink.contains { contrast($0, with: lowestCorner) > 14 } }

    /// Only ever the ground, or the fill of what is there.
    private var lowestCorner: Int { (rep.pixelsHigh - 3) * rep.bytesPerRow + 6 * rep.samplesPerPixel }

    /// A part of the surface, to compare with the same part of another.
    func part(_ area: CGRect) -> [Data] {
        guard let data = rep.bitmapData else { return [] }
        let columns = Int(area.minX * 2)..<Int(area.maxX * 2)
        return (Int(area.minY * 2)..<Int(area.maxY * 2)).map { y in
            Data(bytes: data + y * rep.bytesPerRow + columns.lowerBound * rep.samplesPerPixel,
                 count: columns.count * rep.samplesPerPixel)
        }
    }
}

// MARK: - What VoiceOver is given

/// One surface's announcer, in a window that is or isn't on screen, and what it
/// said.
@MainActor
final class StemsEndListener {
    let window = UnseenWindow(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10),
                              styleMask: [.borderless], backing: .buffered, defer: false)
    let view = StemsEndAnnouncerView()
    private(set) var heard: [String] = []

    init(_ stems: StemsStatusModel, isOnScreen: Bool) {
        window.isReleasedWhenClosed = false
        window.claimsToBeOnScreen = isOnScreen
        window.contentView?.addSubview(view)
        view.announce = { [weak self] in self?.heard.append($0) }
        view.stems = stems
    }
}

// MARK: - Contrast

/// WCAG's contrast of two luminances.
func contrastRatio(_ one: Double, _ other: Double) -> Double {
    (max(one, other) + 0.05) / (min(one, other) + 0.05)
}

extension RenderedSurface {
    /// WCAG's relative luminance of the pixel at a point.
    func luminance(at place: CGPoint) -> Double {
        guard let data = rep.bitmapData else { return 0 }
        let pixel = data + Int(place.y * 2) * rep.bytesPerRow + Int(place.x * 2) * rep.samplesPerPixel
        func linear(_ channel: UInt8) -> Double {
            let value = Double(channel) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(pixel[0]) + 0.7152 * linear(pixel[1]) + 0.0722 * linear(pixel[2])
    }

    /// Of any pixel in the area, which is the middle of a letter's stroke.
    func strongestContrast(with luminance: Double, in area: CGRect) -> Double {
        var strongest = 1.0
        for y in stride(from: area.minY, to: area.maxY, by: 0.5) {
            for x in stride(from: area.minX, to: area.maxX, by: 0.5) {
                strongest = max(strongest, contrastRatio(self.luminance(at: CGPoint(x: x, y: y)), luminance))
            }
        }
        return strongest
    }
}

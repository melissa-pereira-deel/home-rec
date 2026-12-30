//
//  RecorderViewModel.swift
//  HomeRec
//
//  View model for the recorder UI
//

import Foundation
import SwiftUI
import AppKit
import AVFoundation
import Combine
import os

/// View model managing recording state and user interactions
@MainActor
class RecorderViewModel: ObservableObject {

    // MARK: - Published Properties

    /// Single source of truth for the recording lifecycle. The UI derives from this.
    @Published private(set) var state: RecordingState = .idle
    @Published var duration: TimeInterval = 0
    @Published var errorMessage: String?
    @Published var showError = false
    /// A recovery action to offer alongside the current error, if any.
    @Published var recoverySuggestion: RecoverySuggestion?
    /// Set once a recording passes the long-recording threshold.
    @Published var showLongRecordingWarning = false
    /// Whether the first-run onboarding sheet should be shown.
    @Published var showOnboarding = false
    /// Last successfully started take, retained for Reveal in Finder after stop.
    /// Active file ownership belongs to the controller's session.
    ///
    /// Restored at launch from `lastRecordingStore`, which is written only once
    /// a take's file has closed (BL-143). A take cut off mid-recording is left
    /// to Recovery, and the row keeps the last take that finished.
    @Published var lastRecordingURL: URL?
    /// Only a successfully finalized take may be dragged into another app.
    @Published private var completedRecording: RecordingDrag?
    @Published var permissionStatus: PermissionStatus = .notDetermined
    let inputLevel = InputLevelMonitor()
    @Published var waveformSamples: [Float] = Array(repeating: 0, count: 200)
    /// Publish the effective folder and preference together. A disconnected
    /// drive changes where we save without clearing the chosen folder.
    private struct Destination: Equatable {
        let configured: URL?
        let resolved: URL
    }
    @Published private var destination: Destination
    var saveLocationName: String { destination.resolved.lastPathComponent }
    var saveLocationPath: String { destination.resolved.path }
    var hasCustomSaveLocation: Bool { destination.configured != nil }
    var unavailableFolderName: String? {
        guard let folder = destination.configured, folder.path != saveLocationPath else { return nil }
        return folder.lastPathComponent
    }

    /// The output format for new recordings (BL-015). Captured at record start —
    /// it can't change mid-recording (the shelf is hidden then). Persisted across
    /// launches; mutate only via `setFormat(_:)`.
    @Published private(set) var selectedFormat: AudioFormat = .wav

    /// Where this bundle is running from (BL-082). Fixed for the process' lifetime —
    /// the bundle cannot move out from under a running app.
    let installLocation: InstallLocation

    /// Whether the install-location explanation is currently on screen.
    @Published private(set) var showsInstallLocationNotice = false

    /// Set once the user dismisses a *soft* note. Has no effect on the hard block.
    @Published private(set) var installNoticeDismissed = false

    /// One registration or retry at a time across all three permission surfaces.
    @Published private(set) var isCheckingPermission = false
    @Published private(set) var permissionCheckTimedOut = false
    @Published private(set) var isReopening = false

    var permissionActionTitle: String {
        if permissionStatus == .checkFailed { return "Check again" }
        return hasSoughtPermission ? "Open System Settings" : "Allow access"
    }

    var permissionGuidance: String {
        if isCheckingPermission { return "Checking Screen Recording access…" }
        if permissionCheckTimedOut { return "macOS hasn’t responded yet. Finish any open permission request." }
        if permissionStatus == .checkFailed { return "Couldn’t check access. Try again or open Settings." }
        if hasSoughtPermission { return "If no prompt appears, open System Settings." }
        return "Allow Screen Recording to capture audio only."
    }

    var canReopenForPermission: Bool {
        !isCheckingPermission && !isReopening && !isQuitting && allowsProcessTermination &&
            !installLocation.blocksRecording && permissionStatus != .granted
    }

    /// Launch the exact bundle, even when a different copy is registered with Launch Services.
    func reopenForPermission() async {
        guard canReopenForPermission else { return }
        grantWatcher.cancel()
        isReopening = true
        defer { isReopening = false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        do {
            let launched = try await NSWorkspace.shared.openApplication(
                at: installLocationProvider.bundleURL, configuration: configuration
            )
            guard launched.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  !launched.isTerminated else { throw CocoaError(.executableLoad) }
            NSApp.terminate(nil)
        } catch {
            presentError("Couldn’t reopen \(PermissionKind.appName). Quit and open this copy from Finder.", recovery: nil)
        }
    }

    /// Whether a recording is actively capturing. Derived from `state`.
    var isRecording: Bool { state == .recording }

    /// Keep file controls out of capture transitions and failed-take teardown.
    var showsRecordingControls: Bool {
        showsSettingsShelf && !isFinishingFailedTake && !installLocationBlocksRecording
            && (canRecord || lastRecordingURL != nil)
    }

    /// The take both filename views may offer as a drag, gated on state only.
    /// This is read on every redraw, so it never touches the disk: a sleeping
    /// external drive or a network folder would stall the popover. Whether the
    /// file is still there is checked when a drag starts.
    var recordingDrag: RecordingDrag? {
        guard state.allowsCaptureSourceChange, completedRecording?.url == lastRecordingURL else { return nil }
        return completedRecording
    }

    /// A live read of session ownership for recovery, independent of UI state.
    ///
    /// `weak`, because this closure is installed into `OverflowMenu`'s static and
    /// copied into `RecoveryWindowController.shared` — both of which outlive
    /// everything. A strong capture there would pin the controller for the
    /// process and, with it, suppress the `deinit` teardown that is the last
    /// thing standing between a dropped controller and a leaked encoder.
    /// `nil` is the right answer once the controller is gone: no controller,
    /// no session, nothing for recovery to protect.
    var recordingURLProvider: @MainActor () -> URL? {
        { [weak controller] in controller?.recordingURL }
    }

    /// Whether the settings shelf (save location, format, capture source) is shown.
    ///
    /// Gated on the state machine rather than on `isRecording`, which is
    /// `.recording` **only**. The shelf's own comment claims its settings are
    /// "locked once capture starts", and with `isRecording` that was false: the
    /// shelf stayed visible and clickable through `.starting` and `.stopping`,
    /// after `selectedFormat` had already been captured for the take in flight.
    /// `.recovering` is not reachable today, but it returns to `.recording`, so
    /// the same rule keeps the shelf from popping back mid-take if it ever is.
    ///
    /// Extracted from the view so the rule is reachable by a test — living inside
    /// a SwiftUI `if` is why the divergence went unnoticed.
    var showsSettingsShelf: Bool { state.allowsCaptureSourceChange }

    /// Whether the app is actually in a position to record: permission granted and
    /// the bundle in a location where that grant will survive. The record button is
    /// live only in this state; otherwise it carries a corrective action instead.
    var canRecord: Bool { permissionStatus == .granted && !installLocation.blocksRecording }

    /// Recording is refused outright only for a translocated bundle: the grant it
    /// needs cannot survive, so "it worked once and then stopped" is the *best*
    /// case if we let it through. Merely living outside `/Applications` never
    /// blocks — that is a legitimate choice TCC handles fine, and conflating the
    /// two trains users to dismiss the warning that matters.
    var installLocationBlocksRecording: Bool { installLocation.blocksRecording }

    /// The note to show about the install location, or `nil` when there is nothing
    /// worth saying. A soft note disappears once dismissed; the hard block does
    /// not, because dismissing it would leave the app quietly unable to hold a grant.
    var installNotice: String? {
        guard let text = installLocation.explanation else { return nil }
        if installLocation.noticeIsDismissible && installNoticeDismissed { return nil }
        return text
    }

    var saveLocationHelp: String {
        guard let unavailableFolderName else { return saveLocationPath }
        return "“\(unavailableFolderName)” is unavailable. Saving to \(saveLocationPath) until it returns."
    }

    // MARK: - Private Properties

    private let controller: RecordingControlling
    private let permissions: PermissionProviding
    private let clock: DurationClock
    private let saveLocation: SaveLocationProviding
    /// Capture-source selection, shared with the `RecordingController` that reads it
    /// at `startRecording`. There must be exactly **one** of these in the app: the
    /// menu writes the selection and the controller reads it, so a second instance
    /// would let a picked source be silently ignored by the next recording. Reads
    /// are `UserDefaults`-backed today and so tolerate duplicates by accident — once
    /// the selection is cached in memory (BL-111), duplicates diverge for real.
    let audioSource: AudioSourceProviding
    private var recordingStartTime: Date?
    /// Told once per take whose file closed cleanly, before the stop is
    /// reported. `nil` unless the stems feature is built, and while it is nil
    /// nothing is captured for it or called, so the recorder behaves exactly
    /// as it does without the feature.
    ///
    /// Synchronous on purpose: it runs on the stop path, so it can't await.
    /// It is handed values only, and a receiver must make no file-system
    /// call: on a hung network volume even a `stat` would hold the stop.
    var onTakeFinalized: (@MainActor (FinalizedTake) -> Void)?
    /// The open take's format and source kind, captured at start for
    /// `onTakeFinalized`, and only while it is set.
    private var takeTraits: (format: AudioFormat, sourceKind: AudioSourceKind)?
    private var longRecordingWarned = false
    private var activationObserver: NSObjectProtocol?
    private var resignationObserver: NSObjectProtocol?
    /// Drives the recovery UI. A past click alone never authorizes another probe.
    @Published private(set) var hasSoughtPermission = false
    /// In-flight permission probe, so overlapping callers share one result
    /// rather than racing to write `permissionStatus`. See `checkPermission()`.
    private var permissionProbe: Task<Void, Never>?
    private let grantWatcher: PermissionGrantWatcher
    /// Bumped whenever an authoritative observation writes `permissionStatus`.
    /// A probe that was issued before the bump answers an older question and is
    /// discarded rather than applied on top of it.
    private var permissionGeneration = 0
    /// Teardown for a take that ended in failure, while it is still draining.
    ///
    /// `handleWriteFailure` and `handleStreamFailure` enter `.error` *before*
    /// finalizing, so the user can legally press Record again while the encoder
    /// and the output file are still held (BL-171b). Retained so the next start
    /// can wait for it instead of being refused.
    private var failureTeardown: Task<Void, Never>?

    /// True from the moment a take fails until its teardown has released the
    /// encoder and the file (BL-171c).
    ///
    /// `state` cannot carry this. It moves to `.error` *before* the teardown
    /// starts, so the alert is not held up behind a finalize, and it does not
    /// move again when the teardown ends. Published because that second moment
    /// is exactly when a parked update has to be released, and no state change
    /// marks it.
    @Published private(set) var isFinishingFailedTake = false

    /// A failure reported while a start or stop was in flight, waiting for that
    /// operation to land. See `handleTakeFailure`.
    private var pendingFailure: RecorderError?
    private(set) var isQuitting = false

    /// Whether ending this process now is safe — quitting, or letting Sparkle
    /// replace the app.
    ///
    /// `state.allowsUpdateInstall` answers for the state alone, and `.error`
    /// passes it. But a take that failed a moment ago is in `.error` with its
    /// encoder still finalizing, and ending the process there severs the file
    /// exactly as it would mid-recording. The size limit is the common way in:
    /// the alert says the take was saved, and quitting is the obvious next move.
    var allowsProcessTermination: Bool {
        state.allowsUpdateInstall && !isFinishingFailedTake
    }

    /// `allowsProcessTermination` as a stream, for the update gate's release.
    ///
    /// Not derived from `$state` alone: the state is already `.error` when a
    /// failed take finishes closing, so a stream of states never reports that
    /// the gate reopened, and an update Sparkle parked meanwhile stays parked.
    var allowsProcessTerminationPublisher: AnyPublisher<Bool, Never> {
        Publishers.CombineLatest($state, $isFinishingFailedTake)
            .map { state, finishing in state.allowsUpdateInstall && !finishing }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
    private let installLocationProvider: InstallLocationProviding
    /// The install-location panel, created on first use for the same reason.
    private var installNoticePanel: FloatingPanelHost?
    /// Overrides how the install-location notice is presented.
    ///
    /// Exists for tests: the default presenter materialises a real `NSPanel` and
    /// orders it on screen, which a unit test asserting "translocation blocks
    /// recording" has no business doing. Production never passes this.
    private let installNoticePresenter: (() -> Void)?
    /// Visible main windows, reported by the windows themselves.
    ///
    /// Deliberately *not* inferred from `NSApp.windows`: at init no window exists
    /// yet, and a menu-bar app owns a visible `NSStatusBarWindow` for the whole
    /// process — so "any visible non-panel window" answers `false` exactly when a
    /// window is about to appear, and `true` forever after even with every real
    /// window closed. Both answers are wrong at the moment they matter.
    private(set) var visibleWindowCount = 0
    private var deviceObservers: [NSObjectProtocol] = []
    private var launchNoticeObserver: NSObjectProtocol?
    private var driveObservers: [NSObjectProtocol] = []
    /// Injected so tests get their own activation notifications. `.default` is
    /// process-global, and the suites are unserialized: one suite's synthetic
    /// `didBecomeActive` would otherwise reach every other suite's live view
    /// model, which is both a false pass and a false failure waiting to happen.
    private let notificationCenter: NotificationCenter
    /// Where macOS announces drives, which is not `.default`. Injected for the
    /// same reason.
    private let driveNotifications: NotificationCenter
    /// Clock for the registration deadline. Injected so the bounded wait is
    /// deterministic under test — the suite has a no-sleeps rule.
    private let pollClock: PollClock
    private let registrationTimeout: TimeInterval
    private let defaults: UserDefaults
    /// `nil` remembers nothing between launches. The app passes one. Tests that
    /// are not about this leave it out, so they never read or write the real
    /// app's settings: the test host is the app, and `.standard` is its domain.
    private let lastRecordingStore: LastRecordingStore?
    private var savedFiles: SavedFileCheck { lastRecordingStore?.files ?? SavedFileCheck() }
    /// Looks for the last recording on a drive that is back. See
    /// `refreshLastRecording()`.
    private var returnCheck: Task<Void, Never>?
    private var needsAnotherReturnCheck = false
    private let onboardingCompletedKey = "hasCompletedOnboarding"
    private let selectedFormatKey = "selectedFormat"

    // MARK: - Initialization

    init(
        controller: RecordingControlling? = nil,
        permissions: PermissionProviding? = nil,
        clock: DurationClock? = nil,
        saveLocation: SaveLocationProviding? = nil,
        audioSource: AudioSourceProviding? = nil,
        installLocation: InstallLocationProviding? = nil,
        defaults: UserDefaults = .standard,
        installNoticePresenter: (() -> Void)? = nil,
        notificationCenter: NotificationCenter = .default,
        driveNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
        pollClock: PollClock? = nil,
        registrationTimeout: TimeInterval = 2.0,
        lastRecordingStore: LastRecordingStore? = nil
    ) {
        self.notificationCenter = notificationCenter
        self.driveNotifications = driveNotifications
        let permissionClock = pollClock ?? SystemPollClock()
        self.pollClock = permissionClock
        self.grantWatcher = PermissionGrantWatcher(clock: permissionClock)
        self.registrationTimeout = registrationTimeout
        let resolvedInstallLocation = installLocation ?? BundleInstallLocation()
        self.installLocationProvider = resolvedInstallLocation
        self.installLocation = resolvedInstallLocation.location
        self.installNoticePresenter = installNoticePresenter
        let resolvedSaveLocation = saveLocation ?? SaveLocationManager(defaults: defaults)
        self.saveLocation = resolvedSaveLocation
        self.destination = Destination(configured: resolvedSaveLocation.configuredDirectory,
                                       resolved: resolvedSaveLocation.resolvedDirectory)
        // Resolved once and handed to the controller, so the menu's writes and the
        // controller's reads are the same object (see `audioSource` above).
        let resolvedAudioSource = audioSource ?? AudioSourceManager(defaults: defaults)
        self.audioSource = resolvedAudioSource
        self.controller = controller ?? RecordingController(
            saveLocation: resolvedSaveLocation,
            audioSource: resolvedAudioSource
        )
        self.permissions = permissions ?? PermissionManager()
        self.clock = clock ?? SystemDurationClock()
        self.defaults = defaults
        self.lastRecordingStore = lastRecordingStore
        let restored = lastRecordingStore?.load()
        self.lastRecordingURL = restored?.url
        self.completedRecording = restored?.drag
        self.showOnboarding = !defaults.bool(forKey: onboardingCompletedKey)
        self.selectedFormat = Self.loadFormat(from: defaults, key: selectedFormatKey)
        self.controller.onStreamError = { [weak self] message in
            self?.handleStreamFailure(message)
        }
        self.controller.onWriteError = { [weak self] reason in
            self?.handleWriteFailure(reason)
        }
        // The device list is external to SwiftUI. Invalidate the idle status
        // when a microphone changes, even if the user never opens the menu.
        deviceObservers = [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification].map { name in
            notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor in
                    guard let self, case .mic = self.audioSource.selectedSource else { return }
                    self.objectWillChange.send()
                }
            }
        }
        // Re-probe permission whenever the app regains focus, so granting Screen
        // Recording in System Settings takes effect without a relaunch (BL-040).
        // The watcher consumes a single return from an intentional visit.
        activationObserver = notificationCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.hasCustomSaveLocation && self.showsSettingsShelf {
                    self.refreshSaveLocationDisplay()
                } else {
                    self.refreshLastRecording()
                }
                // Only re-probe once the user has actually gone looking for the
                // permission. Launch, and any idle activation before then, stays
                // silent — the app wanting to know its own state is never a reason
                // to raise a system dialog (BL-085).
                self.returnedFromSettings()
            }
        }
        resignationObserver = notificationCenter.addObserver(
            forName: NSApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.grantWatcher.stopRetries() }
        }
        // `RecordingControls` listens for these too, but only while it shows
        // Save to: not without Screen Recording access, and not at all once
        // the row it would bring back was the only thing on it.
        driveObservers = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification].map { name in
            driveNotifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshLastRecording() }
            }
        }
        // Launch uses the *silent* read (BL-085). The authoritative probe can raise
        // the system prompt, and firing it here throws a permission dialog at
        // someone who has not asked for anything yet — the app wanting to know its
        // own state is not a good enough reason to interrupt. Preflight is accurate
        // at launch, which is exactly and only what is needed here.
        permissionStatus = self.permissions.preflight()
        // A translocated bundle is broken from the first launch, so the block state
        // is set now — but nothing is *presented* from here. At this point the view
        // model is still being constructed as a `@StateObject`, so no window exists
        // yet; presenting here would always take the no-window branch and put the
        // panel up moments before the main window appears saying the same thing.
        // The window announces itself via `mainWindowDidAppear()`; a launch that
        // opens no window at all is covered by the fallback below.
        if self.installLocation.blocksRecording {
            self.showsInstallLocationNotice = true
            launchNoticeObserver = notificationCenter.addObserver(
                forName: NSApplication.didFinishLaunchingNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.visibleWindowCount == 0 else { return }
                    self.showInstallLocationNotice()
                }
            }
        }
    }

    /// `isolated deinit` (SE-0371; needs Swift 6.2+, see `Clock.swift`): these
    /// tokens are non-Sendable `NSObjectProtocol` values, and reading them from
    /// a nonisolated `deinit` is an error in the Swift 6 language mode. They
    /// were registered on the main actor, so that is where they are removed.
    isolated deinit {
        deviceObservers.forEach(notificationCenter.removeObserver)
        if let activationObserver {
            notificationCenter.removeObserver(activationObserver)
        }
        if let resignationObserver {
            notificationCenter.removeObserver(resignationObserver)
        }
        if let launchNoticeObserver {
            notificationCenter.removeObserver(launchNoticeObserver)
        }
        driveObservers.forEach(driveNotifications.removeObserver)
    }

    // MARK: - Public Methods

    /// Registration, activation and manual retries share the same live read.
    /// Publish inside the task so every waiter sees the result before returning.
    func checkPermission() async {
        if let inFlight = permissionProbe {
            await inFlight.value
            return
        }
        let generation = permissionGeneration
        let probe = Task { [weak self, permissions] in
            let status = await permissions.checkPermission()
            guard let self, generation == self.permissionGeneration else { return }
            self.permissionProbe = nil
            self.permissionCheckTimedOut = false
            if status == .granted {
                self.applyObservedGrant()
            } else {
                self.permissionStatus = status
                if !self.isCheckingPermission && self.grantWatcher.hasDeferredReturn {
                    self.returnedFromSettings()
                }
            }
        }
        permissionProbe = probe
        await probe.value
    }

    /// Discard any older response, including a denial issued before a grant (BL-156).
    private func invalidatePermissionProbe() {
        permissionGeneration += 1
        permissionProbe = nil
    }

    private func applyObservedGrant() {
        invalidatePermissionProbe()
        permissionStatus = .granted
        permissionCheckTimedOut = false
        grantWatcher.cancel()
    }

    /// One registration, initiated by Allow access or a recording shortcut.
    /// ScreenCaptureKit owns the system prompt. Never launch Settings alongside it.
    func requestPermission() async {
        guard canCheckScreenAccess else { return }
        hasSoughtPermission = true
        grantWatcher.expectSettings()
        // Only an explicit retry may supersede a stalled system call.
        if permissionCheckTimedOut { invalidatePermissionProbe() }
        await runPermissionCheck()
    }

    /// Start recording
    func startRecording() async {
        // Only legal from idle or a prior error state.
        guard !isQuitting, !isReopening, !isCheckingPermission, state.canTransition(to: .starting) else { return }

        // Install location is checked *before* permission (BL-082). A translocated
        // bundle can be granted permission and will still lose it on the next
        // launch, so sending the user into the permission flow here would hand them
        // advice that is worse than useless — they'd follow it correctly and the
        // grant would evaporate anyway.
        guard !installLocation.blocksRecording else {
            showInstallLocationNotice()
            return
        }

        // Check permission first; if not granted, remain in the current state.
        if permissionStatus != .granted {
            await requestPermission()
            if permissionStatus != .granted {
                return
            }
        }

        guard !isQuitting, !isReopening, state.canTransition(to: .starting) else { return }
        transition(to: .starting)

        // Drain a failed take's teardown before asking for the file back.
        //
        // 🔴 Without this the retry loses a race it cannot see. BL-170's size
        // limit is the common way in: the alert says the take "has been saved
        // complete", so pressing Record again is the obvious next move, and it
        // lands while `finalizeAfterFailure` is still inside `stopCapture` /
        // `finishWriting` / `cleanup` — which is exactly when the controller
        // still owns the session (BL-171b) and refuses. The user then reads
        // "make sure some audio is playing", advice that has nothing to do with
        // what happened and that they cannot act on.
        //
        // Waiting rather than reporting, because there is nothing to report:
        // the condition is Home Rec's own teardown, it always clears, and it
        // clears in the time it takes to close a file. `.starting` is already
        // the state the UI shows for "working on it", and `finishForTermination`
        // already knows to wait `.starting` out.
        if let failureTeardown {
            await failureTeardown.value
            self.failureTeardown = nil
        }

        // Anything held up to here was reported by the take that just finished
        // closing — it arrives while this one waits in `.starting`, which is
        // also the state a report about *this* take is held in. It is not this
        // take's failure, and applying it would stop a take that never failed.
        pendingFailure = nil
        // And nothing held during this start may outlive it. If the start
        // throws, its own error is the one to show: it is more specific, and
        // the rollback has already released everything a held failure would
        // have finalized.
        defer {
            if let dropped = pendingFailure {
                Log.recorder.error(
                    "Dropped a failure held during a start that did not complete: \(String(describing: dropped), privacy: .public)"
                )
                pendingFailure = nil
            }
        }

        // Recording a microphone needs its own grant, and it is a *different*
        // flow rather than the same one parameterised (BL-130): unlike Screen
        // Recording, macOS will genuinely re-prompt for this, so asking is the
        // recovery path rather than a one-shot that must never be wasted.
        //
        // ⚠️ Requesting this without `NSMicrophoneUsageDescription` in the built
        // bundle is an immediate TCC *termination*, not a denial. `InfoPlistTests`
        // asserts the key is in the product for exactly this reason.
        //
        // 🔴 This gate runs *after* the move to `.starting`, and the order is
        // load-bearing (BL-161). Raising the denial from `.idle` looked correct
        // and shipped in v1.1.0, but `(.idle → .error)` is not a legal
        // transition, so `transition(to:)` rejected it and returned — leaving
        // the state `.idle`, the status line still reading "Ready to record",
        // `showError` false, and both error surfaces gated on a state that
        // never changed. The user got a button that did nothing, for ever, with
        // one log line as the only trace. `.starting → .error` is legal, so the
        // error now reaches `presentError`. Do not move this back above.
        if case .mic = audioSource.selectedSource {
            guard await requestMicrophoneAccess() else {
                transition(to: .error(.microphoneDenied))
                return
            }
        }

        guard !isQuitting else {
            transition(to: .idle)
            return
        }

        do {
            // Subscribe before capture can deliver the first buffer. Published
            // replays its cached value on subscription, which predates this take.
            inputLevel.start($waveformSamples.dropFirst())
            controller.onWaveformData = { [weak self] samples in
                self?.waveformSamples = samples
            }
            // Before the await: the format picker is not locked by state, so
            // the format must be read in the same turn the controller reads it.
            let traits = onTakeFinalized == nil ? nil : (format: selectedFormat, sourceKind: audioSource.selectedSource.kind)
            // Start recording in the selected format (captured here, at start).
            let fileURL = try await controller.startRecording(format: selectedFormat)
            lastRecordingURL = fileURL
            // Cleared only once a new take really exists. A start that fails
            // before this leaves the previous take shown, and still draggable.
            completedRecording = nil
            recordingStartTime = clock.now
            takeTraits = traits
            duration = 0
            longRecordingWarned = false

            transition(to: .recording)

            // A failure reported while the start was still in flight. The take
            // is open now, so it can be ended the way any failed take is.
            if let failure = pendingFailure {
                pendingFailure = nil
                failTake(with: failure)
                return
            }

            // Start duration timer
            startTimer()

            // If the chosen save folder was unavailable, the recording fell back to
            // the Desktop — tell the user (non-blocking; recording continues).
            if saveLocation.isConfiguredLocationUnavailable {
                presentError(RecorderError.saveLocationUnavailable.message, recovery: .chooseFolder)
            }

        } catch where PermissionManager.screenStatus(for: error) == .denied {
            // The silent launch check can remain positive after a revocation.
            invalidatePermissionProbe()
            permissionStatus = .denied
            transition(to: .idle)
        } catch WAVWriterError.fileCreationFailed, WAVWriterError.fileWriteFailed,
                FLACEncoderError.setupFailed, M4AEncoderError.setupFailed {
            transition(to: .error(.outputCreationFailed))
        } catch RecordingControllerError.insufficientDiskSpace {
            Log.recorder.error("Refusing to record: insufficient disk space")
            transition(to: .error(.diskFull))
        } catch RecordingControllerError.sessionInProgress {
            // The drain above makes this unreachable for the paths that exist
            // today. It stays mapped because the alternative is the generic
            // clause, and the generic clause says "make sure some audio is
            // playing" — a sentence that would send someone to check their
            // speakers while Home Rec closed a file.
            Log.recorder.error("Refusing to start: the previous take still owns its file")
            transition(to: .error(.stillFinishing))
        } catch let sourceError as AudioSourceError {
            // Caught ahead of the generic clause on purpose. `AudioSourceError`
            // already writes accurate copy for its two cases — the app quit, the
            // mic was unplugged — and flattening it into `.startFailed` replaced
            // that with "make sure some audio is playing", which cannot help with
            // either. It also offered "Try again", which fails identically.
            Log.recorder.error("Capture source unavailable: \(sourceError.localizedDescription, privacy: .public)")
            transition(to: .error(.sourceUnavailable(sourceError)))
        } catch {
            Log.recorder.error("Failed to start recording: \(error.localizedDescription, privacy: .public)")
            transition(to: .error(.startFailed(error.localizedDescription)))
        }
    }

    /// Drain an open take for explicit Quit. The termination coordinator
    /// owns the deadline, so this can wait for the writer's real callback.
    func finishForTermination() async {
        isQuitting = true
        grantWatcher.cancel()
        while !allowsProcessTermination {
            switch state {
            case .recording, .recovering:
                await stopRecording()
            case .starting, .stopping:
                try? await Task.sleep(for: .milliseconds(10))
            case .idle, .error:
                // Never spin without suspending: the quit deadline needs the
                // main actor to answer AppKit.
                if let failureTeardown {
                    await failureTeardown.value
                } else {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    func stopRecording() async {
        guard state.canTransition(to: .stopping) else { return }

        transition(to: .stopping)

        stopTimer()
        defer { waveformSamples = Array(repeating: 0, count: 200) }

        // The controller releases the session as part of stopRecording().
        let file = controller.recordingFile
        let takeURL = controller.recordingURL
        let traits = takeTraits
        takeTraits = nil
        let outcome: RecordingState
        do {
            try await controller.stopRecording()
            outcome = pendingFailure.map { .error($0) } ?? .idle
        } catch let failure as WriteFailure {
            outcome = .error(failure.recorderError)
        } catch {
            Log.recorder.error("Failed to stop recording: \(error.localizedDescription, privacy: .public)")
            outcome = .error(Self.recordingCloseError(error))
        }
        pendingFailure = nil
        // Persist before announcing the safe transition to Sparkle.
        let isAtItsPath = rememberClosedTake(file, mayDrag: outcome == .idle)
        if outcome == .idle, isAtItsPath {
            reportFinalizedTake(at: takeURL, file: file, traits: traits)
        }
        transition(to: outcome)
    }

    /// The file is closed and the take ended cleanly. Failed takes never get
    /// here, and neither do recovered ones: Recover Recordings doesn't stop.
    /// Nor does a take renamed while it was recorded: whatever is at its path
    /// now is another file.
    /// Values only: this adds no file-system call between the close and the
    /// transition.
    private func reportFinalizedTake(at url: URL?, file: RecordingDrag?, traits: (format: AudioFormat, sourceKind: AudioSourceKind)?) {
        guard let onTakeFinalized, let url, let traits, let start = recordingStartTime else { return }
        onTakeFinalized(FinalizedTake(
            url: url,
            file: file,
            format: traits.format,
            sourceKind: traits.sourceKind,
            duration: clock.now.timeIntervalSince(start)
        ))
    }

    /// Toggle recording state
    func toggleRecording() async {
        switch state {
        case .idle, .error:
            await startRecording()
        case .recording:
            await stopRecording()
        case .starting, .stopping, .recovering:
            // Ignore taps during in-flight transitions.
            break
        }
    }

    /// Reveal recording in Finder, and select its stems folder with it.
    /// - Parameter stemsFolder: where its stems were put. It may have been moved
    ///   or deleted since, and then the recording is still worth showing.
    func revealInFinder(with stemsFolder: URL? = nil) {
        guard let url = lastRecordingURL else { return }

        // The row can now outlive the launch that made it, so the file has had
        // days to be moved. Finder cannot select a file that is not there; take
        // the row away rather than keep offering a Reveal that cannot work.
        switch completedRecording.map(savedFiles.find) ?? savedFiles.find(url.path) {
        case .here:
            var selection = [url]
            var isFolder: ObjCBool = false
            if let stemsFolder, FileManager.default.fileExists(atPath: stemsFolder.path, isDirectory: &isFolder),
               isFolder.boolValue {
                selection.append(stemsFolder)
            }
            NSWorkspace.shared.activateFileViewerSelecting(selection)
        case .away:
            Log.recorder.info("Reveal: the last recording's drive is not available")
            hideLastRecording()
        case .gone:
            Log.recorder.info("Reveal: the last recording is no longer where it was saved")
            hideLastRecording()
            lastRecordingStore?.save(nil)
        }
    }

    /// Take the row away without forgetting the recording.
    private func hideLastRecording() {
        completedRecording = nil
        lastRecordingURL = nil
    }

    /// Follow the drive the last recording is on (BL-186a): take the row away
    /// when it goes, and bring the same row back when it returns.
    ///
    /// Does nothing while a take is open or closing, and runs again when that
    /// ends. A row on a drive that is here stays until it is clicked, even if
    /// its file has gone: finding out would mean waiting for the drive.
    private func refreshLastRecording() {
        guard let lastRecordingStore, mayChangeLastRecording else { return }
        if let url = lastRecordingURL {
            // Looks at the path as well, which is quick with no drive there: the
            // Mac's own disk has a name in /Volumes too, but is not mounted at it.
            if savedFiles.isUnplugged(url.path),
               (completedRecording.map(savedFiles.find) ?? savedFiles.find(url.path)) == .away {
                hideLastRecording()
            }
            return
        }
        // One at a time: a drive that never answers must not collect them.
        guard returnCheck == nil else {
            needsAnotherReturnCheck = true
            return
        }
        guard let saved = lastRecordingStore.saved, !savedFiles.isUnplugged(saved.path) else { return }
        returnCheck = Task { [weak self] in
            let found = await lastRecordingStore.loadInBackground()
            guard let self else { return }
            returnCheck = nil
            // A take may have started meanwhile. If it leaves no row of its own,
            // its end runs this again. One that has ended was saved, and then
            // nothing is found here.
            if let found, mayChangeLastRecording {
                completedRecording = found.drag
                lastRecordingURL = found.url
            }
            if needsAnotherReturnCheck {
                needsAnotherReturnCheck = false
                refreshLastRecording()
            }
        }
    }

    private var mayChangeLastRecording: Bool { state.allowsCaptureSourceChange && !isFinishingFailedTake }

    /// Show and save the take whose file has just closed. It replaces the one
    /// before it even if it has gone, so that one can never come back over it.
    /// - Returns: false if the take is no longer at its path. One whose drive
    ///   was unplugged still is, as far as anyone can tell.
    @discardableResult
    private func rememberClosedTake(_ file: RecordingDrag?, mayDrag: Bool) -> Bool {
        var isAtItsPath = true
        switch file.map(savedFiles.find) {
        case .here?:
            if mayDrag, let file, file.canStartDrag() { completedRecording = file }
        case .away?:
            // Its drive was unplugged during the take.
            hideLastRecording()
            lastRecordingStore?.save(file?.url, drag: mayDrag ? file : nil)
            return true
        case .gone?:
            // The take may have been renamed during recording. Do not offer
            // the unrelated file now at its old location, even for Reveal.
            lastRecordingURL = nil
            isAtItsPath = false
        case nil:
            break
        }
        lastRecordingStore?.save(lastRecordingURL, drag: completedRecording)
        return isAtItsPath
    }

    /// Ask for microphone access, prompting if macOS still will (BL-130).
    ///
    /// Microphone grants have their own live status and native request flow.
    /// - Returns: whether access is granted.
    func requestMicrophoneAccess() async -> Bool {
        // Routed through `PermissionProviding` rather than calling
        // `AVCaptureDevice` here. The direct call was unmockable, so the denial
        // branch had no test — which is how BL-161 reached users.
        await permissions.requestPermission(.microphone)
    }

    /// Change the capture source (BL-111).
    ///
    /// The only write path. `objectWillChange` is sent explicitly because the
    /// selection lives on `AudioSourceManager`, not in a `@Published` property —
    /// without it the status line would keep naming the previous source until
    /// some unrelated state change happened to redraw the view.
    func setCaptureSource(_ source: AudioSource) {
        guard source != audioSource.selectedSource else { return }
        objectWillChange.send()
        audioSource.setSelectedSource(source)
    }

    /// Human-readable name of the current capture source, for the status line.
    /// `nil` for all-system-audio, which needs no qualifier.
    var captureSourceName: String? {
        switch audioSource.selectedSource {
        case .systemAll:
            return nil
        case .app(let bundleID):
            // Falls back to the bundle ID only if this app has never been seen
            // in the picker — which cannot happen for a source the user chose
            // there, but can for a value restored from a much older build.
            return audioSource.knownAppName(forBundleID: bundleID) ?? bundleID
        case .mic(let deviceUID):
            // Validation cached the live name. Avoid discovery at the waveform rate.
            return audioSource.knownInputDeviceName(forUID: deviceUID) ?? "Microphone"
        }
    }

    private var canCheckScreenAccess: Bool {
        permissionStatus != .granted && !installLocation.blocksRecording &&
            !isCheckingPermission && !isReopening && !isQuitting && state.allowsCaptureSourceChange
    }

    func allowAccess() {
        guard !installLocation.blocksRecording else {
            showInstallLocationNotice()
            return
        }
        guard canCheckScreenAccess else { return }
        Task { await requestPermission() }
    }

    /// Only a separate, deliberate click opens the pane. This also works for a
    /// failed or timed-out registration, with the manual + route in Help.
    func openSystemSettings() {
        guard !installLocation.blocksRecording else {
            showInstallLocationNotice()
            return
        }
        guard hasSoughtPermission, canCheckScreenAccess else { return }
        grantWatcher.settingsOpened()
        permissions.openSystemPreferences()
    }

    func permissionPopoverClosed() {
        if !NSApp.isActive { grantWatcher.stopRetries() }
    }

    func returnedFromSettings() {
        guard !isCheckingPermission, permissionProbe == nil else {
            // A return while the first request is in flight must not race it.
            // Consume that return after the pending result is published.
            grantWatcher.deferReturnIfNeeded()
            return
        }
        grantWatcher.returned { [weak self] in
            guard let self, self.canCheckScreenAccess, self.permissionProbe == nil else { return false }
            await self.runPermissionCheck()
            return !self.permissionCheckTimedOut && self.permissionStatus == .denied
        }
    }

    private func runPermissionCheck() async {
        isCheckingPermission = true
        permissionCheckTimedOut = false
        defer {
            isCheckingPermission = false
            if grantWatcher.hasDeferredReturn, permissionProbe == nil { returnedFromSettings() }
        }
        let completed = await awaitRegistration()
        // A slow query may have completed between the timeout and this resume.
        permissionCheckTimedOut = !completed && permissionProbe != nil
    }

    /// Wait for one authoritative probe, but not forever.
    ///
    /// The bound lives here rather than inside `checkPermission()` for two
    /// reasons. A timeout there would write a false `.denied` into
    /// `permissionStatus` on a merely slow machine — timeouts must never mutate
    /// permission state. And escaping `checkPermission`'s `await probe.value`
    /// early would leave `permissionProbe` set forever, so every later caller
    /// would join a task that never completes.
    ///
    /// The probe is deliberately *not* cancelled when the deadline passes:
    /// registration is the whole point of running it, and it completes in the
    /// background either way. We simply stop waiting.
    private func awaitRegistration() async -> Bool {
        let probe = Task { [weak self] in await self?.checkPermission() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            // Whichever finishes first wins; the loser's resume is dropped.
            //
            // Deliberately *not* a task group: a group waits for every child as it
            // exits scope, so the deadline could never actually win — it would fire,
            // and then the group would go on waiting for the probe anyway, which is
            // the opposite of a bounded wait. Everything here is main-actor
            // isolated, so the once-only flag needs no locking.
            let resumer = OnceResumer(continuation)
            let timeout = Task { @MainActor [pollClock, registrationTimeout] in
                do { try await pollClock.sleep(for: registrationTimeout) } catch { return }
                resumer.resume(completed: false)
            }
            Task { @MainActor in
                _ = await probe.value
                timeout.cancel()
                resumer.resume(completed: true)
            }
        }
    }

    // MARK: - Install location (BL-082)

    /// A main window appeared and will render the block itself.
    func mainWindowDidAppear() {
        visibleWindowCount += 1
        // The window is the canonical surface. Anything the panel was saying, it
        // now says — and saying one fact twice at once reads as two faults.
        installNoticePanel?.dismiss()
    }

    /// A main window went away. If that was the last one and the app is blocked,
    /// nothing on screen carries the block any more — which for a menu-bar app
    /// means a silently dead app. That is the panel's remaining job.
    func mainWindowDidDisappear() {
        visibleWindowCount = max(0, visibleWindowCount - 1)
        if installLocation.blocksRecording && visibleWindowCount == 0 {
            showInstallLocationNotice()
        }
    }

    /// Show the install-location explanation.
    ///
    /// The floating panel is a **fallback, not the primary surface**: the main
    /// window and the menu-bar popover both carry the block inline, so the panel
    /// appears only when no window exists to say it — a translocated launch
    /// running as a pure menu-bar presence, where silence would mean a dead app
    /// with no explanation.
    func showInstallLocationNotice() {
        guard let message = installNotice else { return }
        showsInstallLocationNotice = true

        // The window check comes first, ahead of the test seam, so the seam models
        // *panel presentation* rather than "this method was called" — otherwise a
        // test can't tell the suppressed case from the presented one.
        if visibleWindowCount > 0 {
            // A window is already showing this; `orderOut` deliberately leaves
            // `showsInstallLocationNotice` true — the block state persists, only
            // the duplicate surface goes away. (`orderOut` does not fire
            // `windowWillClose`, so `onWillClose` won't clear it either.)
            installNoticePanel?.dismiss()
            return
        }

        if let installNoticePresenter {
            installNoticePresenter()
            return
        }

        if installNoticePanel == nil {
            let panel = FloatingPanelHost(title: "Home Rec", width: 340) { [weak self] in
                AnyView(
                    InstallLocationNoticeView(
                        message: message,
                        onReveal: { self?.revealAppInFinder() },
                        onDismiss: { self?.dismissInstallLocationNotice() }
                    )
                )
            }
            panel.onWillClose = { [weak self] in self?.showsInstallLocationNotice = false }
            installNoticePanel = panel
        }
        installNoticePanel?.show()
    }

    /// Dismiss the notice. A soft note stays dismissed; the hard block will come
    /// back the next time recording is attempted, because nothing has been fixed.
    func dismissInstallLocationNotice() {
        showsInstallLocationNotice = false
        if installLocation.noticeIsDismissible {
            installNoticeDismissed = true
        }
        installNoticePanel?.dismiss()
    }

    /// Reveal the app bundle itself in Finder. The translocated path is randomised
    /// and unguessable, so this is the only practical way for the user to get hold
    /// of the bundle they've been asked to drag.
    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([installLocationProvider.bundleURL])
    }

    /// Use the same fallback as the writer if a custom volume has disappeared.
    func openSaveLocation() {
        NSWorkspace.shared.open(saveLocation.resolvedDirectory)
    }

    /// Present the folder chooser; persist the picked directory.
    func chooseSaveLocation() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = saveLocation.resolvedDirectory
        panel.prompt = "Choose"
        panel.message = "Choose where Home Rec saves recordings"

        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            saveLocation.setSaveDirectory(url)
            refreshSaveLocationDisplay()
        }
    }

    /// Reset the save location back to the Desktop default.
    func resetSaveLocation() {
        saveLocation.reset()
        refreshSaveLocationDisplay()
    }

    /// Select the output format for new recordings and persist the choice (BL-015).
    /// No-ops for a format that isn't currently available (defensive — the picker
    /// only offers `AudioFormat.available`).
    func setFormat(_ format: AudioFormat) {
        guard AudioFormat.available.contains(format) else { return }
        selectedFormat = format
        defaults.set(format.rawValue, forKey: selectedFormatKey)
    }

    /// Mark first-run onboarding complete and dismiss it.
    func completeOnboarding() {
        defaults.set(true, forKey: onboardingCompletedKey)
        showOnboarding = false
    }

    /// Re-open the onboarding sheet (e.g. from the Help menu).
    func showOnboardingAgain() {
        showOnboarding = true
    }

    // MARK: - Private Methods

    /// A buffer could not be written, so the file has stopped growing (BL-173).
    private func handleWriteFailure(_ reason: WriteFailure) {
        handleTakeFailure(reason.recorderError)
    }

    /// The capture stream stopped on its own, mid-take.
    private func handleStreamFailure(_ message: String) {
        handleTakeFailure(.streamFailed(message))
    }

    /// Decide what a failure report means for the state the take is in.
    ///
    /// This used to be `guard state == .recording else { return }`, twice, and
    /// the two states it threw away are the ones where a report is real
    /// (BL-171c). A stream that died while the take was still **starting** was
    /// dropped, and the take went on to `.recording` with a running timer over
    /// a dead stream. One that arrived while **stopping** was dropped too, so a
    /// take that ended early looked like one that ended when the user said.
    ///
    /// Those two cannot move to `.error` on the spot: the start or stop in
    /// flight owns the encoder until it lands, and tearing down under it is the
    /// race this file keeps closing. So the failure is held and applied when
    /// that operation returns — see `startRecording` and `stopRecording`.
    ///
    /// ⚠️ The switch is still load-bearing where it ignores. `(.idle, .error)`
    /// is not a legal transition and `transition` rejects illegal moves without
    /// surfacing anything, which is how BL-161's microphone error went missing.
    /// So the ignored states say so in the log, by name.
    private func handleTakeFailure(_ failure: RecorderError) {
        switch state {
        case .recording, .recovering:
            failTake(with: failure)
        case .starting, .stopping:
            // First one wins: it is the cause, and what follows is usually its
            // consequence.
            if pendingFailure == nil { pendingFailure = failure }
        case .idle, .error:
            Log.recorder.error("""
                Ignored a take failure reported with no take open: \
                \(String(describing: failure), privacy: .public) while \
                \(String(describing: self.state), privacy: .public)
                """)
        }
    }

    /// Stop the live UI immediately. The alert waits for the close so a WAV
    /// saturation alert can only claim the file was saved after a sound close.
    private func failTake(with failure: RecorderError) {
        stopTimer()
        waveformSamples = Array(repeating: 0, count: 200)
        isFinishingFailedTake = true
        takeTraits = nil
        // The popover shows `errorMessage` inline in any `.error` state, so an
        // earlier take's text and recovery button would stand in until the
        // close reports. Show nothing rather than the wrong thing.
        errorMessage = nil
        recoverySuggestion = nil
        transition(to: .error(failure), presentingError: false)

        let file = controller.recordingFile
        failureTeardown = Task { [weak self] in
            guard let self else { return }
            let outcome: RecorderError
            do {
                try await controller.finalizeAfterFailure()
                outcome = failure
            } catch {
                Log.recorder.error("Could not finalize the failed take: \(error.localizedDescription, privacy: .public)")
                outcome = Self.recordingCloseError(error)
            }
            rememberClosedTake(file, mayDrag: false)
            // A user retry may already be waiting in .starting. Its state
            // belongs to the next take, so only update the error still shown.
            if case .error = state {
                if outcome != failure { state = .error(outcome) }
                presentError(outcome.message, recovery: outcome.recovery)
            } else if outcome != failure {
                // The retry chose to move on from the failure, but not from a
                // file that could not be closed: that is news about the
                // previous recording, so say it without a recovery action.
                presentError(outcome.message, recovery: nil)
            }
            isFinishingFailedTake = false
            refreshLastRecording()
        }
    }

    private static func recordingCloseError(_ error: any Error) -> RecorderError {
        if (error as? M4AEncoderError) == .incompleteTake { return .incompleteTake }
        return .stopFailed(error.localizedDescription)
    }

    /// Apply a state transition, rejecting illegal ones. Surfaces the alert when
    /// entering an error state.
    private func transition(to next: RecordingState, presentingError: Bool = true) {
        guard state.canTransition(to: next) else {
            // Name both ends. The bare literal this replaced could not tell you
            // *which* error had been thrown away, which is a large part of why
            // BL-161 survived in a shipped build with the log line firing on
            // every single press.
            Log.recorder.error("""
                Rejected illegal recording-state transition: \
                \(String(describing: self.state), privacy: .public) → \
                \(String(describing: next), privacy: .public)
                """)
            return
        }
        if next != .recording && next != .starting { inputLevel.stop() }
        state = next
        refreshLastRecording()
        if presentingError, case .error(let recorderError) = next {
            presentError(recorderError.message, recovery: recorderError.recovery)
        }
    }

    /// Start duration timer
    private func startTimer() {
        clock.startTicking(every: 0.1) { [weak self] in
            guard let self, let startTime = self.recordingStartTime else { return }
            self.duration = self.clock.now.timeIntervalSince(startTime)
            if !self.longRecordingWarned && self.duration >= DiskSpace.longRecordingThreshold {
                self.longRecordingWarned = true
                self.showLongRecordingWarning = true
            }
        }
    }

    /// Stop duration timer
    private func stopTimer() {
        clock.stopTicking()
    }

    /// Present a user-facing error with optional recovery action.
    private func presentError(_ message: String, recovery: RecoverySuggestion?) {
        errorMessage = message
        recoverySuggestion = recovery
        showError = true
    }

    /// Perform the current error's recovery action (from the alert button).
    func performRecovery() {
        let suggestion = recoverySuggestion
        showError = false
        switch suggestion {
        case .openSettings:
            // A stream failure alone doesn't prove access was revoked.
            // This action is itself the user's explicit request for Settings.
            guard !installLocation.blocksRecording, !isQuitting, !isReopening,
                  !isCheckingPermission, state.allowsCaptureSourceChange else { return }
            grantWatcher.settingsOpened()
            permissions.openSystemPreferences()
        case .openMicrophoneSettings:
            // Straight to the Microphone pane. The screen-capture flow's
            // registering probe and grant watcher do not apply here: mic access
            // is re-promptable and its status is live rather than latched.
            permissions.openSystemPreferences(for: .microphone)
        case .tryAgain:
            Task { await startRecording() }
        case .chooseFolder:
            chooseSaveLocation()
        case nil:
            break
        }
    }

    /// Refresh the published save-location display from the provider, and the
    /// last recording with it: both follow drives.
    /// Resolve on lifecycle events, never while drawing a waveform or menu.
    func refreshSaveLocationDisplay() {
        let next = Destination(configured: saveLocation.configuredDirectory,
                               resolved: saveLocation.resolvedDirectory)
        if next != destination { destination = next }
        refreshLastRecording()
    }

    /// Read the persisted format, falling back to `.wav` when the stored value is
    /// absent, unparseable, or no longer available (e.g. a format was removed, or
    /// a future build wrote one this build doesn't support). Pure function of its
    /// inputs so it's safe to call during `init`.
    private static func loadFormat(from defaults: UserDefaults, key: String) -> AudioFormat {
        guard
            let raw = defaults.string(forKey: key),
            let format = AudioFormat(rawValue: raw),
            AudioFormat.available.contains(format)
        else {
            return .wav
        }
        return format
    }

    // MARK: - Computed Properties

    /// Formatted duration string (MM:SS)
    var formattedDuration: String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    /// Status text.
    ///
    /// This line names the capture source, and that is deliberate rather than
    /// decorative (BL-111). Picking the wrong format is convertible and the wrong
    /// save location is findable, but recording the wrong *source* means the
    /// audio you wanted does not exist — there is no undo for a take. It is the
    /// one setting that earns permanent space on the primary surface.
    ///
    /// It is also why "Play something, then hit record" could not simply stay:
    /// that sentence is itself a source claim, and it is false the moment a
    /// non-system source is selected.
    var statusText: String {
        switch state {
        case .recording:
            if let name = captureSourceName { return "Recording \(name)" }
            return "Recording"
        case .starting:
            return "Starting…"
        case .stopping:
            return "Stopping…"
        case .recovering:
            return "Recovering…"
        case .error:
            return "Something went wrong"
        case .idle:
            // A translocated bundle can't hold a permission grant, so "Almost
            // ready / grant permission" would be a lie — point at the real fix.
            if installLocation.blocksRecording { return "Move to Applications" }
            guard permissionStatus == .granted else {
                if permissionStatus == .checkFailed { return "Access check failed" }
                return hasSoughtPermission ? "Screen Recording access" : "Almost ready"
            }
            // Naming the source here also pre-announces the failure that
            // `AudioSourceManager.validate()` would otherwise only raise *after*
            // the user commits to a click.
            if case .mic(let uid) = audioSource.selectedSource {
                let mic = audioSource.inputDeviceStatus(forUID: uid)
                let name = mic.name ?? "Microphone"
                return mic.isConnected ? "Ready to record \(name)" : "\(name) isn’t connected"
            }
            if let name = captureSourceName { return "Ready to record \(name)" }
            return "Play something, then hit record"
        }
    }
}


/// Resumes a continuation exactly once, whichever racer gets there first.
/// Main-actor isolated, so "exactly once" needs no synchronisation.
@MainActor
private final class OnceResumer {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(completed: Bool) {
        continuation?.resume(returning: completed)
        continuation = nil
    }
}

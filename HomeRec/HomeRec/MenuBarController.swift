//
//  MenuBarController.swift
//  HomeRec
//
//  Manages the NSStatusItem (menu bar icon) and NSPopover for the compact UI.
//

import AppKit
import SwiftUI
import Combine

@MainActor
class MenuBarController: NSObject {

    private var statusItem: NSStatusItem
    private let popover = NSPopover()
    private var cancellable: AnyCancellable?
    /// Separate from `cancellable` because it tracks a different question — see
    /// `RecordingState.allowsUpdateInstall`, which is not the same predicate as
    /// "is the icon red" even where the two currently agree.
    private var updateGateCancellable: AnyCancellable?
    /// Held so the overflow menu can be rebuilt from live state on every open.
    private let viewModel: RecorderViewModel
    /// Warmed only by a deliberate Per-App submenu open — never at launch.
    private let appListCache = PerAppListCache()
    /// Retained for the lifetime of the controller: `NSMenu.delegate` is weak.
    private var perAppDelegate: PerAppMenuDelegate?
    /// Sparkle (BL-034). Owned here because this is where the overflow menu's
    /// closures are wired, and the updater has to answer "is a take open?".
    private let updater: UpdaterController
    /// What the popover, the menu and the small window show of stems. Nil while
    /// they are off, and then the popover is built once and never touched again.
    var stems: StemsStatusModel? {
        didSet {
            if stems !== oldValue { fillPopover() }
            stems?.follow(popover)
            stems?.showWindow = { [weak self] in self?.showStemsWindow() }
            stems?.checkForUpdates = { [weak self] in self?.updater.checkForUpdates() }
            stems?.canCheckForUpdates = { [weak self] in self.map { OverflowMenu.isUpdateRowLive($0.updateContext()) } ?? false }
        }
    }
    /// The small Stems window. Nil until it is first asked for.
    private var stemsWindow: StemsWindowController?

    init(viewModel: RecorderViewModel) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.viewModel = viewModel
        // Read at the moment Sparkle asks, not captured now: this object outlives
        // many recordings. `weak` so a torn-down controller can't keep the view
        // model alive. The whole predicate, and why it answers `false` when the
        // view model is gone, is in AppSafetyGates; the docs check pins this
        // line to it.
        self.updater = UpdaterController(
            installLocation: viewModel.installLocation,
            isSafeToInstall: { [weak viewModel] in AppSafetyGates.isSafeToInstall(viewModel) }
        )
        super.init()

        // The single write path for the capture source. Checkmarks are derived
        // from the selection at build time, so nothing else may set it.
        OverflowMenu.onSelectSource = { [weak viewModel] source in
            viewModel?.setCaptureSource(source)
        }
        OverflowMenu.onRequestPermission = { [weak viewModel] in
            viewModel?.allowAccess()
        }
        // One factory for both surfaces — the popover's "•••" and the status
        // item's right-click render the identical menu, delegate included.
        OverflowMenu.makeConfiguredMenu = { [weak self] in
            self?.makeOverflowMenu() ?? OverflowMenu.makeNSMenu()
        }

        // Recovery reads the session on every scan and action, including while
        // capture starts and the encoder finalizes (BL-171b).
        OverflowMenu.currentRecordingURL = viewModel.recordingURLProvider

        OverflowMenu.onCheckForUpdates = { [weak self] in
            self?.updater.checkForUpdates()
        }

        // Configure popover
        fillPopover()
        popover.behavior = .transient
        // The popover draws its own chrome and arrow, neither of which SwiftUI can
        // reach. Without this the arrow stays light while the content it points at
        // is dark.
        popover.appearance = NSAppearance(named: .darkAqua)

        // Configure status bar button
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: PermissionKind.appName)
            button.image?.isTemplate = true
            button.action = #selector(handleStatusItemClick(_:))
            button.target = self
            // Right-clicks reach the action only if explicitly opted into; the
            // default is left-click alone (BL-110).
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        // Observe recording state to swap icon
        cancellable = viewModel.$state
            .map { $0 == .recording }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] isRecording in
                guard let button = self?.statusItem.button else { return }
                if isRecording {
                    let image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
                    image?.isTemplate = false
                    button.image = image
                    // The app's accent, not `NSColor.red`: the system's red is a
                    // different, brighter shade than everything else Home Rec draws.
                    button.contentTintColor = LiveStatusTint.menuBar
                } else {
                    let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Home Rec")
                    image?.isTemplate = true
                    button.image = image
                    button.contentTintColor = nil
                }
            }

        // Release an update that finished downloading during a take (BL-034).
        // Sparkle put a relaunch on hold and will wait indefinitely; nothing
        // else ever invokes that handler, so without this the user's update
        // silently never installs.
        //
        // Not `$state` alone: a failed take is already in `.error` when it
        // finishes closing, so no state change announces that (BL-171c).
        updateGateCancellable = viewModel.allowsProcessTerminationPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] mayInstall in
                guard mayInstall else { return }
                self?.updater.recordingDidEnd()
            }
    }

    private func fillPopover() {
        let popoverView = MenuBarPopoverView(stems: stems)
            .environmentObject(viewModel)
        popover.contentViewController = NSHostingController(rootView: popoverView)
        // After the controller, which brings a size of its own.
        popover.contentSize = NSSize(width: 280, height: 240)
    }

    /// Route a status-item click: the overflow menu on right/control-click, the
    /// popover otherwise (BL-110).
    @objc private func handleStatusItemClick(_ sender: AnyObject?) {
        let event = NSApp.currentEvent
        let showsMenu = Self.shouldShowOverflowMenu(
            type: event?.type ?? .leftMouseUp,
            modifiers: event?.modifierFlags ?? []
        )
        if showsMenu {
            showOverflowMenu()
        } else {
            togglePopover(sender)
        }
    }

    /// Whether a status-item click should open the overflow menu instead of the
    /// popover. Control-click counts as a right-click, per macOS convention.
    ///
    /// Static and pure so the routing rule can be tested without synthesising a
    /// real `NSEvent` or standing up a live status item.
    static func shouldShowOverflowMenu(
        type: NSEvent.EventType,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        if type == .rightMouseUp { return true }
        return type == .leftMouseUp && modifiers.contains(.control)
    }

    /// Snapshot of everything the menu renders from, read fresh on every open.
    ///
    /// Nothing here touches ScreenCaptureKit: `apps` comes from the in-memory
    /// cache, which only a deliberate Per-App submenu open ever fills. That is
    /// what keeps a plain right-click free of permission prompts.
    private func currentContext() -> OverflowContext {
        Self.context(for: viewModel, apps: appListCache.apps, updaterIsUsable: updater.isUsable, stems: stems)
    }

    /// For whatever else offers the check for updates, and asks each time it is
    /// drawn. The whole context lists the microphones.
    private func updateContext() -> OverflowContext {
        Self.updateContext(for: viewModel, updaterIsUsable: updater.isUsable)
    }

    /// What "Check for Updates…" goes by, and nothing else. `context(for:…)` is
    /// made from it.
    static func updateContext(for viewModel: RecorderViewModel, updaterIsUsable: Bool) -> OverflowContext {
        OverflowContext(
            allowsUpdateInstall: viewModel.allowsProcessTermination,
            updaterIsUsable: updaterIsUsable,
            installLocation: viewModel.installLocation
        )
    }

    /// Static so a test can build the context exactly as the menu does, without
    /// a status item or an updater. The disconnected microphone's name was lost
    /// *here*, where a hand-made context could not show it (BL-152).
    static func context(
        for viewModel: RecorderViewModel,
        apps: [RunningAppInfo]?,
        updaterIsUsable: Bool,
        stems: StemsStatusModel?
    ) -> OverflowContext {
        let selected = viewModel.audioSource.selectedSource
        var selectedAppName: String?
        if case .app(let bundleID) = selected {
            selectedAppName = viewModel.audioSource.knownAppName(forBundleID: bundleID)
        }
        // Devices are enumerated eagerly, unlike apps: it is synchronous, cheap,
        // and raises no permission dialog, so there is nothing to defer.
        let devices = viewModel.audioSource.availableInputDevices()
        var selectedMicName: String?
        if case .mic(let uid) = selected {
            selectedMicName = devices.first { $0.uid == uid }?.name ?? viewModel.audioSource.knownInputDeviceName(forUID: uid)
        }

        var context = updateContext(for: viewModel, updaterIsUsable: updaterIsUsable)
        context.selectedSource = selected
        context.allowsCaptureSourceChange = viewModel.state.allowsCaptureSourceChange
        context.permissionGranted = viewModel.permissionStatus == .granted
        context.apps = apps
        context.selectedAppName = selectedAppName
        context.inputDevices = devices
        context.selectedMicName = selectedMicName
        context.stems = stems?.menuSnapshot
        return context
    }

    /// The menu, with its Stems row joined to `stems` and to the small window.
    ///
    /// Static like `context(for:…)`, so that a test clicks the rows of the menu
    /// the app shows. Nothing here has a default: a join left out would still
    /// compile, and the row would be gone or do nothing.
    static func makeOverflowMenu(
        for viewModel: RecorderViewModel,
        apps: [RunningAppInfo]?,
        updaterIsUsable: Bool,
        stems: StemsStatusModel?,
        showStemsWindow: @escaping @MainActor () -> Void
    ) -> NSMenu {
        OverflowMenu.makeNSMenu(
            context(for: viewModel, apps: apps, updaterIsUsable: updaterIsUsable, stems: stems),
            onStems: { [weak stems] click in stems?.menuRowChosen(click, showWindow: showStemsWindow) }
        )
    }

    /// Build the menu for right now, and attach the delegate that fills the
    /// Per-App submenu lazily when (and only when) it is opened.
    private func makeOverflowMenu() -> NSMenu {
        let menu = Self.makeOverflowMenu(
            for: viewModel, apps: appListCache.apps, updaterIsUsable: updater.isUsable, stems: stems,
            showStemsWindow: { [weak self] in self?.showStemsWindow() }
        )

        let delegate = PerAppMenuDelegate(
            cache: appListCache,
            source: viewModel.audioSource,
            makeContext: { [weak self] in self?.currentContext() ?? OverflowContext() }
        )
        // Retained here because `NSMenu.delegate` is weak.
        perAppDelegate = delegate
        // Attached to the *submenu only*, so opening the root menu enumerates
        // nothing. The capture-source section is absent entirely while recording,
        // in which case there is no submenu to find.
        menu.items
            .first { $0.identifier?.rawValue == OverflowMenu.perAppItemIdentifier }?
            .submenu?.delegate = delegate

        return menu
    }

    private func showOverflowMenu() {
        // The popover and the menu would otherwise overlap on screen.
        if popover.isShown {
            popover.performClose(nil)
        }

        // Attaching the menu is what gives the status item its standard
        // highlighted-while-open appearance. It has to come straight back off:
        // while a menu is attached AppKit routes every click to it and never
        // fires the button's action, which would strand the left-click popover.
        statusItem.menu = makeOverflowMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// Opens the small Stems window under the icon, or brings it forward. Does
    /// nothing without Stems. For what to ask first, see
    /// `StemsWindowController.show()`.
    func showStemsWindow() {
        stemsWindow = .reusing(stemsWindow, for: stems) { [weak self] in .now(icon: self?.iconFrame) }
        guard let stemsWindow else { return }
        // The "•••" menu leaves the popover open, and it would keep the keyboard.
        if popover.isShown { popover.performClose(nil) }
        stemsWindow.show()
    }

    /// The icon on screen, or nil while it is hidden.
    private var iconFrame: CGRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        return StemsWindowPlace.shownIcon(window.convertToScreen(button.convert(button.bounds, to: nil)),
                                          isInMenuBar: statusItem.isVisible, occlusion: window.occlusionState)
    }

    private func togglePopover(_ sender: AnyObject?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            if viewModel.showsSettingsShelf { viewModel.refreshSaveLocationDisplay() }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            // Make the popover window key so it can receive input
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

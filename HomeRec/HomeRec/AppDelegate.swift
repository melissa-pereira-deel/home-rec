//
//  AppDelegate.swift
//  HomeRec
//
//  App delegate to keep the app alive when the main window is closed
//  and hold the menu bar controller reference.
//

import AppKit

class AppDelegate: NSObject, NSApplicationDelegate {

    var menuBarController: MenuBarController?

    /// Decides whether a quit may proceed, and finishes the open take if not
    /// (BL-174). Wired alongside `menuBarController`.
    var terminationCoordinator: TerminationCoordinator?

    /// Every long-lived stems object, or `nil` while the feature is off.
    ///
    /// Created by the one call in `composeStems`, and nowhere else, so the
    /// feature's "off means nothing exists" guarantee has a single place to hold.
    private(set) var stemsComponents: StemsComponents?

    /// The delegate this process launched with. Only tests read it, as they do
    /// `HomeRecApp.launchedViewModel`.
    private(set) static weak var launched: AppDelegate?

    /// The app's recorder, for `stemsComponents`. Weak: the app owns it.
    private weak var recorderForStems: RecorderViewModel?

    /// Hands the app's surfaces what they show of stems.
    private var showStems: ((StemsStatusModel) -> Void)?

    /// The folder that a launch keeps stems in: the app's own data folder.
    ///
    /// None for a test host. It runs as Home Rec Debug, so that folder belongs to
    /// a developer's own model and jobs, and with Stems on a test run would sweep
    /// and change them.
    nonisolated static func stemsDataFolder(in context: LaunchContext) -> URL? {
        switch context {
        case .app: StemsComposition.defaultApplicationSupportDirectory()
        case .testHost: nil
        }
    }

    /// The launch-time stems composition, separated from
    /// `applicationDidFinishLaunching` so a test can run the same call with an
    /// injected directory instead of launching a second app. Without a directory
    /// it makes nothing, so a test that forgets to give one is safe.
    func composeStems(
        isEnabled: Bool = StemsFeature.isEnabledForThisProcess,
        applicationSupportDirectory: URL? = AppDelegate.stemsDataFolder(in: .current),
        fileManager: FileManager = .default,
        environment: @autoclosure () -> StemsEnvironment = StemsEnvironment()
    ) {
        guard let applicationSupportDirectory else { return }
        stemsComponents = StemsComposition.make(
            isEnabled: isEnabled,
            applicationSupportDirectory: applicationSupportDirectory,
            fileManager: fileManager,
            environment: environment()
        )
        connectStemsIfReady()
    }

    /// Hands over the recorder stems follows. SwiftUI builds it, and doesn't
    /// promise to do so before or after `applicationDidFinishLaunching`, so
    /// whichever of the two comes second makes the connection. With the feature
    /// off there is never anything to connect, and the recorder is not touched.
    ///
    /// `show` is called in the same moment, and never with the feature off: the
    /// surfaces then go without, as if stems did not exist.
    func connectStems(to recorder: RecorderViewModel, show: @escaping (StemsStatusModel) -> Void = { _ in }) {
        recorderForStems = recorder
        showStems = show
        connectStemsIfReady()
    }

    private func connectStemsIfReady() {
        guard let stemsComponents, let recorderForStems else { return }
        stemsComponents.connect(to: recorderForStems)
        showStems?(stemsComponents.status)
    }

    /// A test host must not take focus or show in the Dock (see
    /// `LaunchContext`). Set here, before launch finishes, because finishing
    /// launch is when AppKit activates a regular app.
    func applicationWillFinishLaunching(_ notification: Notification) {
        if let policy = LaunchContext.current.activationPolicy {
            NSApp.setActivationPolicy(policy)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.launched = self
        composeStems()

        // The design system is dark-only by intent — it has no light palette and
        // is not getting one — so the app stops following the system setting.
        //
        // This one line is also the only way to reach the surfaces SwiftUI can't
        // style: the capture-source menu, the alerts, and Sparkle's update
        // dialogs are all AppKit. Without it, a light-mode user gets a deep
        // blue-black window with a light grey menu hanging off it — the
        // half-migrated look this is meant to avoid, arriving through the back
        // door. Forcing the appearance is what buys those surfaces, not what
        // costs them.
        //
        // Two things this deliberately does not reach, and must not: the menu
        // bar icon follows the *menu bar's* appearance rather than the app's
        // (a dark-forced template image disappears on a light menu bar), and
        // the open/save panels run out of process in the sandbox, so they stay
        // on the system setting whatever we do here.
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    /// Finish the open take before quitting (BL-174).
    ///
    /// This is the only place that catches *every* way out: ⌘Q, the app menu's
    /// Quit, the overflow menu's Quit row, the Dock menu, and logout. Fixing only
    /// the overflow row would have left the keystroke — the common path — still
    /// severing the file, because SwiftUI's stock `.appTermination` command group
    /// is intact and never routes through our menu.
    ///
    /// AppKit calls this on the main thread; `assumeIsolated` states that rather
    /// than hopping, which would return after the reply was already needed. Same
    /// pattern as `OverflowMenu`'s menu callbacks.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            // No coordinator means we cannot tell whether a take is open. Quit
            // rather than hang: an app that will not quit is a worse failure than
            // a take that needed recovery, and this is the branch a wiring
            // mistake lands on.
            guard let terminationCoordinator else { return .terminateNow }
            return terminationCoordinator.shouldTerminate()
        }
    }
}

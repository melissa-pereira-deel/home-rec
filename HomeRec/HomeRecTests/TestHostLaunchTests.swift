//
//  TestHostLaunchTests.swift
//  HomeRecTests
//
//  A unit-test host is invisible and inert. These tests run inside the real
//  test host, so what they assert is what a person at the Mac sees while the
//  suite runs: no window, no menu-bar icon, no focus change, no Dock icon, and
//  no question asked of the permission system.
//

import Testing
import AppKit
@testable import HomeRec

@MainActor
struct TestHostLaunchTests {

    // MARK: - The rule

    @Test("A test configuration in the environment makes this a test host, whatever its value")
    func contextFollowsTheTestConfigurationVariable() {
        #expect(LaunchContext.from(environment: [:]) == .app)
        #expect(LaunchContext.from(environment: ["HOME": "/Users/me"]) == .app)
        #expect(LaunchContext.from(environment: ["XCTestConfigurationFilePath": "/x.xctestconfiguration"]) == .testHost)
        // Presence is what counts: an empty value still means a bundle was injected.
        #expect(LaunchContext.from(environment: ["XCTestConfigurationFilePath": ""]) == .testHost)
    }

    @Test("The app keeps AppKit's activation policy; a test host can never become active")
    func activationPolicyPerContext() {
        #expect(LaunchContext.app.activationPolicy == nil)
        #expect(LaunchContext.testHost.activationPolicy == .prohibited)
    }

    @Test("The app's permission seam is the real one; a test host's never reaches the system")
    func permissionsPerContext() {
        #expect(LaunchContext.app.makePermissions() is PermissionManager)
        let inert = LaunchContext.testHost.makePermissions()
        #expect(inert is InertPermissions)
        #expect(inert.preflight(.screenCapture) == .notDetermined)
        #expect(inert.preflight(.microphone) == .notDetermined)
    }

    @Test("The updater and the launch agree on what a test host is")
    func updaterSharesTheRule() {
        for environment in [[:], ["XCTestConfigurationFilePath": ""], ["XCTestConfigurationFilePath": "/x"]] {
            #expect(UpdaterController.shouldRunUpdater(in: environment)
                    == (LaunchContext.from(environment: environment) == .app))
        }
    }

    // MARK: - This process

    @Test("This very process is a test host")
    func thisProcessIsATestHost() {
        // Against the live environment: if Xcode ever renames the variable, the
        // pure test above keeps passing and this one fails.
        #expect(LaunchContext.current == .testHost)
    }

    /// The launch is over by the time any test runs: Xcode injects the bundle
    /// from `applicationDidFinishLaunching`, and the window the host used to
    /// open was already on screen at a test's first line (measured before this
    /// change). The view model existing is the positive fact that the app's
    /// scene was built at all, so the negative checks below are not vacuous.
    private func launchedViewModel() async throws -> RecorderViewModel {
        await settle()
        return try #require(HomeRecApp.launchedViewModel, "the app's scene was never built")
    }

    @Test("The test host never creates the main window")
    func noMainWindow() async throws {
        _ = try await launchedViewModel()
        // The main window is the `WindowGroup` titled "Home Rec". Panels are
        // excluded because the snapshot and marketing suites build panels with
        // the same title; the main window is never a panel.
        let main = NSApp.windows.filter { $0.title == "Home Rec" && !($0 is NSPanel) }
        #expect(main.isEmpty, "main window exists (visible: \(main.map(\.isVisible)))")
    }

    /// The snapshot and marketing suites build windows of their own in this
    /// process when their output folders are set, so "nothing visible" is only
    /// a statement about the launch when they are off — which is every normal
    /// run, theirs being opt-in.
    private nonisolated static var renderSuitesAreOff: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["HR_SNAPSHOT", default: ""].isEmpty
            && environment["HR_MARKETING", default: ""].isEmpty
    }

    @Test("The test host shows no window at all", .enabled(if: renderSuitesAreOff))
    func noVisibleWindow() async throws {
        _ = try await launchedViewModel()
        let visible = NSApp.windows.filter(\.isVisible).map { "\(type(of: $0)) \"\($0.title)\"" }
        #expect(visible.isEmpty, "visible windows: \(visible)")
    }

    @Test("The test host puts no icon in the menu bar")
    func noStatusItem() async throws {
        _ = try await launchedViewModel()
        // `NSStatusBar` cannot list its items, but every item is drawn in an
        // `NSStatusBarWindow` that belongs to the app that created it.
        let statusWindows = NSApp.windows.filter { String(describing: type(of: $0)).contains("StatusBar") }
        #expect(statusWindows.isEmpty, "status item windows: \(statusWindows.map(\.title))")
    }

    @Test("The test host cannot take focus and has no Dock icon")
    func neverActive() async throws {
        _ = try await launchedViewModel()
        #expect(NSApp.activationPolicy() == .prohibited)
        #expect(NSApp.isActive == false)
    }

    @Test("The test host's launch never asked the permission system anything")
    func noPermissionProbeAtLaunch() async throws {
        let viewModel = try await launchedViewModel()
        // The real Screen Recording read can only answer granted or denied, so
        // `.notDetermined` here means the launch never consulted it.
        #expect(viewModel.permissionStatus == .notDetermined)
    }

    // MARK: - Stems

    /// With Stems on, as a developer's saved switch or a released build has it.
    /// The folder is the one the launch uses: this test names none.
    @Test("A test host makes no Stems on the app's own data folder, even with Stems on")
    func noStemsOnRealData() {
        let delegate = AppDelegate()
        var environmentsMade = 0
        func environment() -> StemsEnvironment {
            environmentsMade += 1
            var environment = StemsEnvironment()
            environment.registerDiagnostics = { _ in }
            return environment
        }

        delegate.composeStems(isEnabled: true, environment: environment())

        #expect(delegate.stemsComponents == nil)
        #expect(environmentsMade == 0)
    }

    @Test("The app's launch works on its own data folder, as it always has; a test host has none")
    func stemsDataFolderPerContext() {
        #expect(AppDelegate.stemsDataFolder(in: .app) == StemsComposition.defaultApplicationSupportDirectory())
        #expect(AppDelegate.stemsDataFolder(in: .testHost) == nil)
    }

    /// What a launch does once it has a folder, without the real one.
    @Test("Given a folder, the same call makes Stems when it is on, and nothing when it is off", arguments: [true, false])
    func stemsWithAFolder(isOn: Bool) {
        let delegate = AppDelegate()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("launch-\(UUID().uuidString)", isDirectory: true)
        var environment = StemsEnvironment()
        environment.registerDiagnostics = { _ in }

        delegate.composeStems(isEnabled: isOn, applicationSupportDirectory: folder, environment: environment)

        #expect((delegate.stemsComponents != nil) == isOn)
    }
}

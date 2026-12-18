//
//  LaunchContext.swift
//  HomeRec
//
//  Whether this process is the app a person launched, or a unit-test host.
//

import AppKit
import SwiftUI

/// Why this process is running: as the app, or to host unit tests.
///
/// The unit tests are injected into the app (`TEST_HOST`), so every test run
/// launches a full copy of Home Rec. Left alone, that copy behaves like a real
/// launch: it takes focus, opens the main window, adds a menu-bar icon, and —
/// because a Debug build has no Screen Recording grant — shows the permission
/// guide. On a machine where tests run often, that window turns up over and
/// over looking exactly like the installed app, and pressing its "Open System
/// Settings" sends the person to change the *installed* app's grant, which
/// cannot fix a window that belongs to a different bundle. A test host has no
/// user, so it shows nothing and asks for nothing.
///
/// Decided once, from the environment, so there is a single answer for the
/// whole process and a single rule to test.
nonisolated enum LaunchContext: Equatable, Sendable {
    /// Launched by a person (or by Sparkle, Finder, login items…).
    case app
    /// Launched by Xcode to host a test bundle.
    case testHost

    /// Xcode sets `XCTestConfigurationFilePath` whenever it injects a test
    /// bundle, which is exactly the situation `TEST_HOST` creates. Presence is
    /// what counts: an empty value still means a bundle was injected.
    static func from(environment: [String: String]) -> LaunchContext {
        environment["XCTestConfigurationFilePath"] == nil ? .app : .testHost
    }

    /// This process's context. The environment cannot change in a way that
    /// matters after launch, so it is read once.
    static let current = from(environment: ProcessInfo.processInfo.environment)

    /// `nil` means "leave AppKit's default alone", which for `.app` is the
    /// regular policy the shipped app has always launched with.
    ///
    /// `.prohibited` rather than `.accessory`: an accessory app has no Dock
    /// icon but can still be activated, and activation is what pulls focus away
    /// from whatever the person was doing. A prohibited app can never become
    /// active. Nothing the tests do needs an active app: views are rendered into
    /// offscreen windows with `cacheDisplay`, and menus are built, not shown.
    var activationPolicy: NSApplication.ActivationPolicy? {
        switch self {
        case .app: nil
        case .testHost: .prohibited
        }
    }

    /// The main window opens at launch for the app and never for a test host.
    /// `.automatic` is SwiftUI's default, so the app's launch is unchanged.
    var mainWindowLaunchBehavior: SceneLaunchBehavior {
        switch self {
        case .app: .automatic
        case .testHost: .suppressed
        }
    }

    /// A test host must not restore a window either: a window left open by an
    /// earlier run of the same Debug bundle would otherwise come back on its
    /// own, whatever the launch behaviour says.
    var mainWindowRestorationBehavior: SceneRestorationBehavior {
        switch self {
        case .app: .automatic
        case .testHost: .disabled
        }
    }

    /// The permission seam for the app's own view model. The app gets the real
    /// one; a test host gets one that never reaches the system, because even
    /// the silent launch read is a question about a grant this process will
    /// never use. Tests that exercise permissions build their own view models
    /// with their own fakes, so nothing they cover goes through this.
    @MainActor func makePermissions() -> PermissionProviding {
        switch self {
        case .app: PermissionManager()
        case .testHost: InertPermissions()
        }
    }
}

/// Permission provider for a test host: answers without asking the system.
///
/// `.notDetermined` is deliberate. The real provider can only answer `.granted`
/// or `.denied` for Screen Recording, so this answer is also how a test can tell
/// that the launch never consulted the real one.
@MainActor
final class InertPermissions: PermissionProviding {
    func preflight(_ kind: PermissionKind) -> PermissionStatus { .notDetermined }
    func checkPermission(_ kind: PermissionKind) async -> PermissionStatus { .notDetermined }
    func requestPermission(_ kind: PermissionKind) async -> Bool { false }
    func openSystemPreferences(for kind: PermissionKind) {}
}

//
//  AppSafetyGates.swift
//  HomeRec
//
//  The two answers that decide whether this process may end: may AppKit quit
//  now, and may Sparkle replace the binary now. Both are the recorder's own
//  state and nothing else.
//
//  They live here, as named functions, rather than as closures inline at their
//  call sites so there is exactly one place to read them. `HomeRecApp` and
//  `MenuBarController` pass these to `TerminationCoordinator` and
//  `UpdaterController`, the interlock tests call the same functions, and
//  `scripts/check-docs.sh` reads this file to prove neither answer ever asks
//  anything of background work such as stem separation: a stuck job must
//  never hold up ⌘Q or an update.
//

/// The quit and update predicates, as pure functions of the recorder.
enum AppSafetyGates {

    /// Whether AppKit may terminate now.
    ///
    /// `true` when the view model is gone, for the reason `AppDelegate` quits
    /// when it has no coordinator: an app that will not quit is a worse
    /// failure than a take that needed recovery. Deliberately the opposite
    /// default from `isSafeToInstall`.
    static func isSafeToQuit(_ viewModel: RecorderViewModel?) -> Bool {
        viewModel?.allowsProcessTermination ?? true
    }

    /// Whether Sparkle may replace the binary and relaunch now.
    ///
    /// `false` when the view model is gone, because "unknown" must mean
    /// "don't terminate the process" for an update nobody asked for this
    /// second.
    static func isSafeToInstall(_ viewModel: RecorderViewModel?) -> Bool {
        viewModel?.allowsProcessTermination ?? false
    }
}

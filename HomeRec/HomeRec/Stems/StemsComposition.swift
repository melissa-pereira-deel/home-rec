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
//  The file system is injected (base directory and `FileManager`) so the test
//  can point at an empty temporary directory and assert it stays empty.
//

import Foundation

/// The stems feature's long-lived objects, owned by whoever called
/// `StemsComposition.make`.
///
/// Empty for now. Each later piece of the feature (model manager, job queue,
/// the take-finalized hook, the Settings model) adds a stored property here
/// and constructs it in `StemsComposition.make`, never elsewhere.
struct StemsComponents {}

/// Builds `StemsComponents`, or nothing at all when the feature is off.
enum StemsComposition {

    /// - Parameters:
    ///   - isEnabled: normally `StemsFeature.isEnabledForThisProcess`.
    ///   - applicationSupportDirectory: the base Application Support URL that
    ///     stems storage will live under (`Home Rec/Models`, `Home Rec/Stems`).
    ///     Nothing is created or read there while disabled.
    ///   - fileManager: the file manager later components use for that storage.
    /// - Returns: `nil` when disabled, with no side effects: the file manager
    ///   is not called at all, not even to read.
    static func make(
        isEnabled: Bool,
        applicationSupportDirectory: URL,
        fileManager: FileManager
    ) -> StemsComponents? {
        guard isEnabled else { return nil }
        return build(applicationSupportDirectory: applicationSupportDirectory, fileManager: fileManager)
    }

    /// The enabled path. Every component's construction, folder creation and
    /// disk read goes here, after the guard in `make`, never before it.
    private static func build(applicationSupportDirectory: URL, fileManager: FileManager) -> StemsComponents {
        StemsComponents()
    }

    /// Application Support for this process, resolved without creating it.
    ///
    /// `urls(for:in:)` only computes the path, unlike `url(for:in:appropriateFor:create:)`,
    /// so the launch call site can pass it to `make` and stay inert when disabled.
    static func defaultApplicationSupportDirectory(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
    }
}

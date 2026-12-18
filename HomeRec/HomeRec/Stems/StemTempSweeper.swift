//
//  StemTempSweeper.swift
//  HomeRec
//
//  Removes the hidden temporary folders a crash, force-quit or deleted queue
//  file left behind (`StemLayout.temporaryDirectory`).
//
//  It runs in folders the user owns, so it is deliberately narrow. A folder is
//  removed only when ALL of these hold:
//  1. its name is exactly `.homerec-stems-<UPPER-CASE UUID>`
//     (`StemLayout.isTemporaryDirectoryName`). A glob such as
//     `.homerec-stems-*` would also match a user's own hidden folder;
//  2. it is a real directory: not a file, not a symbolic link;
//  3. it is not in `excluding`, which must hold every temporary folder this
//     process still owns: the running attempt's, and any finished one the job
//     queue is holding to commit when a take ends;
//  4. nothing in it has changed for `minimumIdle` (its own and its direct
//     children's modification dates). This protects a job another running
//     copy of the app is writing (a second Mac on a shared network folder, or
//     a development build beside the installed one), which this process cannot
//     list in `excluding`. A writer touches its files every block, so an
//     active job is never idle that long. A finished folder another copy is
//     holding through a long take can be older; removing it costs that copy
//     its commit, never a recording.
//
//  It looks only at the direct entries of the folders it is given, or only at
//  the temporary folders named to it; it never recurses, and never touches the
//  folders they are in.
//
//  The job queue calls it once at launch, before it resumes the queue: with
//  the current save location and the parent folder of every persisted job and
//  listed temporary folder, or, while Stems is off, with the listed temporary
//  folders alone.
//
//  Synchronous file I/O, so `nonisolated`: call it off the main actor.
//

import Foundation

nonisolated enum StemTempSweeper {

    /// How long a temporary folder must have been untouched before a sweep
    /// may remove it.
    static let defaultMinimumIdle: TimeInterval = 10 * 60

    /// Removes the orphaned temporary folders directly inside `directories`.
    ///
    /// - Parameters:
    ///   - directories: folders to look in. Missing or unreadable ones are
    ///     skipped.
    ///   - excluding: temporary folders still in use by this process. Compared
    ///     by resolved path, so `/var/…` and `/private/var/…` spellings agree.
    ///   - minimumIdle: see rule 4 above.
    ///   - now: injectable for tests.
    /// - Returns: the folders removed.
    @discardableResult
    static func sweep(
        in directories: [URL],
        excluding: Set<URL>,
        minimumIdle: TimeInterval = defaultMinimumIdle,
        now: Date = Date()
    ) -> [URL] {
        let entries = directories.lazy.flatMap { directory in
            (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: []
            )) ?? []
        }
        return removeOrphans(among: entries, excluding: excluding, minimumIdle: minimumIdle, now: now)
    }

    /// Removes those of `folders` that are orphaned temporary folders, by the
    /// same rules, without listing the folders they are in: that is what macOS
    /// asks the user's permission for, and at a launch with Stems off there is
    /// no reason they would recognise.
    ///
    /// - Parameter folders: temporary folders this app recorded.
    @discardableResult
    static func sweep(
        listed folders: [URL],
        excluding: Set<URL>,
        minimumIdle: TimeInterval = defaultMinimumIdle,
        now: Date = Date()
    ) -> [URL] {
        removeOrphans(among: folders, excluding: excluding, minimumIdle: minimumIdle, now: now)
    }

    private static func removeOrphans(among entries: some Sequence<URL>, excluding: Set<URL>,
                                      minimumIdle: TimeInterval, now: Date) -> [URL] {
        let inUse = Set(excluding.map(resolvedPath))
        let idleBefore = now.addingTimeInterval(-minimumIdle)
        var removed: [URL] = []

        for entry in entries {
            guard StemLayout.isTemporaryDirectoryName(entry.lastPathComponent),
                  itemType(atPath: entry.path) == .typeDirectory,
                  !inUse.contains(resolvedPath(entry)),
                  let lastChange = lastChange(inside: entry),
                  lastChange <= idleBefore else { continue }
            if (try? FileManager.default.removeItem(at: entry)) != nil {
                removed.append(entry)
            }
        }

        if !removed.isEmpty {
            StemsLogEvent.sweep.log(["removed": String(removed.count)])
        }
        return removed
    }

    /// The newest modification date of the folder and its direct entries, or
    /// nil if any of them cannot be read, in which case the folder is kept.
    private static func lastChange(inside folder: URL) -> Date? {
        let fileManager = FileManager.default
        guard var newest = modificationDate(atPath: folder.path),
              let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return nil }
        for name in names {
            guard let date = modificationDate(atPath: folder.appendingPathComponent(name, isDirectory: false).path) else { return nil }
            newest = max(newest, date)
        }
        return newest
    }

    /// Attributes of the item itself; a symbolic link is never followed.
    private static func itemType(atPath path: String) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }

    private static func modificationDate(atPath path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// The entry's parent with every symbolic link resolved, plus its own name
    /// (not resolved, so a link named like a temporary folder stays itself).
    private static func resolvedPath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent()
        let resolvedParent = parent.withUnsafeFileSystemRepresentation { path -> String? in
            guard let path, let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            return String(cString: real)
        } ?? StemPath.canonical(parent)
        return (resolvedParent as NSString).appendingPathComponent(url.lastPathComponent)
    }
}

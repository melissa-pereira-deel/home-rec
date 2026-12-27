//
//  RecoveredRecordingsStore.swift
//  HomeRec
//
//  Remembers which interrupted recordings the user has already recovered, so
//  Recover Recordings does not offer them again after a relaunch (BL-140a).
//  M4A repair is a no-op, so a recovered M4A still looks interrupted to the
//  detector; without this, it came back every launch.
//

import Foundation
import os

/// Tells one file at a path apart from a later file at the same path.
///
/// A path alone cannot: a recording deleted after it was recovered, and a new
/// take interrupted under the same name, share it. The file number is the
/// inode, which APFS hands out in increasing order rather than reusing; the
/// creation date backs it up on filesystems whose file numbers are less
/// dependable. Neither changes when the file is written to in place.
nonisolated struct FileIdentity: Codable, Equatable, Sendable {
    let fileNumber: UInt64?
    let creationDate: Date?

    /// `nil` when there is no identifiable regular file at `path`.
    ///
    /// Read through `FileManager` rather than `URLResourceValues`: a URL caches
    /// its resource values, so a URL kept from before a delete and recreate
    /// could report the old file.
    init?(atPath path: String) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        let creationDate = attributes[.creationDate] as? Date
        guard fileNumber != nil || creationDate != nil else { return nil }
        self.init(fileNumber: fileNumber, creationDate: creationDate)
    }

    init(fileNumber: UInt64?, creationDate: Date?) {
        self.fileNumber = fileNumber
        self.creationDate = creationDate
    }

    /// Whether this, just read at `path`, is the file remembered as `saved`.
    /// Looser than `==` in one way: see `RecordingDrag.isSavedFile`. Only for
    /// what to remember and list. Repairing and deleting ask for `==`.
    func isSavedFile(
        _ saved: FileIdentity, at path: String,
        storesLocalTime: (_ path: String) -> Bool = SavedFileCheck.storesLocalTime
    ) -> Bool {
        if self == saved { return true }
        guard let fileNumber, fileNumber == saved.fileNumber,
              let moved = creationDate?.timeIntervalSince(saved.creationDate ?? .distantPast),
              // A `Date` is not exact, and FAT counts in hundredths of a second.
              abs(moved - moved.rounded()) < 0.001, let seconds = Int(exactly: moved.rounded()) else { return false }
        return SavedFileCheck.isZoneChange(seconds) && storesLocalTime(path)
    }
}

@MainActor
final class RecoveredRecordingsStore {
    static let defaultsKey = "recoveredRecordings"
    private let defaults: UserDefaults
    private let files: SavedFileCheck

    init(defaults: UserDefaults, files: SavedFileCheck = SavedFileCheck()) {
        self.defaults = defaults
        self.files = files
    }

    /// The recovered files, keyed by path, that are still the file the user
    /// recovered, or may be once their drive is back (BL-186a).
    ///
    /// Everything else is forgotten here, and the shorter list written back. A
    /// file that has gone cannot come back as the same file, and one replaced
    /// by a new file at the same path never matches again. Files on a drive
    /// that is away have to be in the result, because the caller saves back
    /// what it was given.
    func load() -> [String: FileIdentity] {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return [:] }
        let stored: [String: FileIdentity]
        do {
            stored = try PropertyListDecoder().decode([String: FileIdentity].self, from: data)
        } catch {
            // Only costs re-offering recordings already recovered, which
            // Recover then hides again.
            Log.file.error("Could not read the recovered recordings list; starting a new one: \(error.localizedDescription, privacy: .public)")
            defaults.removeObject(forKey: Self.defaultsKey)
            return [:]
        }

        let current = stored.filter { path, identity in
            files.find(path) { FileIdentity(atPath: path).map { $0.isSavedFile(identity, at: path) } } != .gone
        }
        if current.count != stored.count {
            Log.file.info("Forgetting \(stored.count - current.count) recovered recordings that are no longer there")
            save(current)
        }
        return current
    }

    func save(_ recovered: [String: FileIdentity]) {
        guard !recovered.isEmpty else {
            defaults.removeObject(forKey: Self.defaultsKey)
            return
        }
        do {
            defaults.set(try PropertyListEncoder().encode(recovered), forKey: Self.defaultsKey)
        } catch {
            Log.file.error("Could not save the recovered recordings list: \(error.localizedDescription, privacy: .public)")
        }
    }
}

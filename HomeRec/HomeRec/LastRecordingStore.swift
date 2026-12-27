//
//  LastRecordingStore.swift
//  HomeRec
//
//  Remembers the last recording across launches, so the popover's
//  last-recording row is still there the next time the app opens (BL-143).
//  Finder uses the saved path. Dragging also requires the original file
//  identity captured when the encoder created the take.
//

import Foundation
import os

@MainActor
final class LastRecordingStore {
    typealias Recording = (url: URL, drag: RecordingDrag?)

    /// What is saved, before anything has looked at the disk.
    nonisolated struct Saved: Equatable, Sendable {
        let path: String
        fileprivate let drag: Data?
    }

    private nonisolated enum Found: Sendable {
        case here(URL, RecordingDrag?), away, gone
    }

    let files: SavedFileCheck
    private let defaults: UserDefaults
    private let key = "lastRecordingPath"
    private let dragKey = "lastRecordingDrag"

    init(defaults: UserDefaults, files: SavedFileCheck = SavedFileCheck()) {
        self.defaults = defaults
        self.files = files
    }

    var saved: Saved? {
        defaults.string(forKey: key).map { Saved(path: $0, drag: defaults.data(forKey: dragKey)) }
    }

    /// The remembered recording, if it is still where it was saved.
    ///
    /// A file that has been moved or deleted is forgotten here, not just
    /// skipped: the row would offer a Reveal that can only fail, and a file
    /// that later reappears at the same path is not one the user asked to see.
    /// One whose drive is away is skipped and kept (BL-186a).
    func load() -> Recording? {
        guard let saved else { return nil }
        switch Self.find(saved, using: files) {
        case .here(let url, let drag):
            return (url, drag)
        case .away:
            Log.recorder.info("The last recording's drive is not available; keeping it for later")
            return nil
        case .gone:
            Log.recorder.info("The last recording is no longer where it was saved; forgetting it")
            save(nil)
            return nil
        }
    }

    /// Looks again while the app is in use, off the main actor: a drive that
    /// has just been plugged in, or a server that has stopped answering, must
    /// not hold up the app.
    ///
    /// Never forgets, unlike `load()`. A launch has to settle on something, and
    /// the agreed rule there is that a file missing from a drive that is here
    /// has gone, even though another drive can have the same name. While the
    /// app is open there is no need to decide: the row just stays hidden, so
    /// plugging in the other of two sticks costs nothing.
    func loadInBackground() async -> Recording? {
        guard let looked = saved,
              case .here(let url, let drag) = await Self.findInBackground(looked, using: files),
              // A newer take may have been saved meanwhile.
              saved == looked else { return nil }
        return (url, drag)
    }

    @concurrent private nonisolated static func findInBackground(
        _ saved: Saved, using files: SavedFileCheck
    ) async -> Found {
        find(saved, using: files)
    }

    private nonisolated static func find(_ saved: Saved, using files: SavedFileCheck) -> Found {
        // Older builds and failed takes only saved a path. Never grant drag
        // eligibility to whatever happens to occupy that path on this launch.
        let drag = saved.drag.flatMap { try? JSONDecoder().decode(RecordingDrag.self, from: $0) }
        guard drag == nil || drag?.url.path == saved.path else { return .gone }
        switch drag.map(files.find) ?? files.find(saved.path) {
        case .away: return .away
        case .gone: return .gone
        case .here:
            // The saved identity, even where a time zone moved the file's times:
            // what may be deleted is decided against what the encoder created.
            let url = drag?.url ?? URL(fileURLWithPath: saved.path)
            return .here(url, FileManager.default.isReadableFile(atPath: saved.path) ? drag : nil)
        }
    }

    func save(_ url: URL?, drag: RecordingDrag? = nil) {
        // Keep the path readable by earlier versions. A reveal-only save or
        // clearing the row must also retire the previous take's identity.
        defaults.set(url?.path, forKey: key)
        if let drag, drag.url == url, let data = try? JSONEncoder().encode(drag) {
            defaults.set(data, forKey: dragKey)
        } else {
            defaults.removeObject(forKey: dragKey)
        }
    }
}

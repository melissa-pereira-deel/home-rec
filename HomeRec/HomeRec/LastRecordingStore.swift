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
    private let defaults: UserDefaults
    private let key = "lastRecordingPath"
    private let dragKey = "lastRecordingDrag"

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The remembered recording, if it is still where it was saved.
    ///
    /// A file that has been moved or deleted is forgotten here, not just
    /// skipped: the row would offer a Reveal that can only fail, and a file
    /// that later reappears at the same path is not one the user asked to see.
    func load() -> (url: URL, drag: RecordingDrag?)? {
        guard let path = defaults.string(forKey: key) else { return nil }
        guard FileManager.default.fileExists(atPath: path) else {
            Log.recorder.info("The last recording is no longer where it was saved; forgetting it")
            save(nil)
            return nil
        }
        let url = URL(fileURLWithPath: path)
        // Older builds and failed takes only saved a path. Never grant drag
        // eligibility to whatever happens to occupy that path on this launch.
        guard let data = defaults.data(forKey: dragKey),
              let saved = try? JSONDecoder().decode(RecordingDrag.self, from: data) else {
            return (url, nil)
        }
        guard saved.url == url, saved.isAtOriginalPath else {
            save(nil)
            return nil
        }
        return (url, FileManager.default.isReadableFile(atPath: path) ? saved : nil)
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

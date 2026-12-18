//
//  StemJobStore.swift
//  HomeRec
//
//  Reads and writes `queue.json`, the stems queue's only on-disk state.
//
//  A file under Application Support rather than `UserDefaults`: it adds no
//  defaults key, it carries an explicit schema version, an atomic write is on
//  disk when it returns, tests point it at a temporary folder, and all of the
//  feature's state sits in one folder next to its models.
//
//  The store never throws into its caller. The queue calls it from the stop
//  path of a take, and a full disk or a damaged file must cost at most the
//  stems queue, never the recording.
//

import Foundation
import os

@MainActor
final class StemJobStore {

    static let fileName = "queue.json"

    /// `<Application Support>/Home Rec/Stems`, beside the models folder.
    nonisolated static func directory(inApplicationSupport applicationSupport: URL) -> URL {
        applicationSupport
            .appendingPathComponent("Home Rec", isDirectory: true)
            .appendingPathComponent("Stems", isDirectory: true)
    }

    enum LoadResult: Equatable {
        /// No file yet: an empty queue.
        case missing
        case loaded(StemQueueFile)
        /// The file exists but can't be decoded. Start empty and overwrite it.
        case corrupt
        /// Written by a newer build. Start empty and leave it alone, so a
        /// downgrade hands the newer build its queue back on the next upgrade.
        case newerSchema(Int)
    }

    let fileURL: URL
    private let directory: URL
    private let fileManager: FileManager

    /// Set once a newer schema is found. From then on this process never
    /// writes the file, whatever changes in memory.
    private(set) var isReadOnly = false

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(Self.fileName, isDirectory: false)
        self.fileManager = fileManager
    }

    func load() -> LoadResult {
        guard fileManager.fileExists(atPath: fileURL.path) else { return .missing }
        guard let data = try? Data(contentsOf: fileURL) else {
            Log.stems.error("The stems queue file exists but could not be read; starting a new one")
            return .corrupt
        }
        let decoder = JSONDecoder()
        // The schema is read on its own first, so a newer file whose shape
        // this build can't decode is still recognised as newer, not corrupt.
        guard let header = try? decoder.decode(SchemaHeader.self, from: data), header.schema >= 1 else {
            Log.stems.error("The stems queue file is not a queue this build can read; starting a new one")
            return .corrupt
        }
        guard header.schema <= StemQueueFile.currentSchema else {
            Log.stems.error("The stems queue was written by a newer version (schema \(header.schema, privacy: .public)); leaving it untouched")
            isReadOnly = true
            return .newerSchema(header.schema)
        }
        guard let file = try? decoder.decode(StemQueueFile.self, from: data) else {
            Log.stems.error("The stems queue file could not be decoded; starting a new one")
            return .corrupt
        }
        return .loaded(file)
    }

    /// Writes the whole file atomically. Returns whether it is now on disk.
    ///
    /// Errors are logged by code only: a localized description can carry the
    /// path, and with it the take's name.
    @discardableResult
    func save(_ file: StemQueueFile) -> Bool {
        guard !isReadOnly else { return false }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            // The default date encoding is a full-precision number, which
            // `FileIdentity`'s creation date needs: rounded to a second, it
            // would no longer equal the file's, and every job would look moved.
            let data = try encoder.encode(file)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            Log.stems.error("Could not save the stems queue (error \((error as NSError).code, privacy: .public))")
            return false
        }
    }

    nonisolated private struct SchemaHeader: Decodable {
        let schema: Int
    }
}

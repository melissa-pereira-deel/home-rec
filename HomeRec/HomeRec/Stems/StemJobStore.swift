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
//  Every read and write runs on one private serial queue, never on the main
//  actor and never on the Swift concurrency pool. The queue's state changes on
//  the main actor, some of it on a take's stop path, where a write would put a
//  file-system call between the file closing and the stop being reported. So
//  the main actor only hands over a snapshot, and the serial queue writes the
//  snapshots in the order they were handed over, so the last one wins.
//
//  A file that can't be read, or isn't a queue, is never written over: it is
//  moved aside first, where the next such file replaces it. Nobody is told, but
//  what was in it can still be looked at.
//
//  The store never throws into its caller: a full disk or a damaged file must
//  cost at most the stems queue, never the recording.
//

import Foundation
import os

nonisolated final class StemJobStore: Sendable {

    static let fileName = "queue.json"
    /// Where a file that could not be used is kept.
    static let unusedFileName = "queue.json.unused"

    /// `<app data folder>/Stems`, beside the models folder. The app data
    /// folder is per app (`StemsComposition.defaultApplicationSupportDirectory`),
    /// so a development build never shares a queue with the installed one.
    static func directory(inAppDataFolder appDataFolder: URL) -> URL {
        appDataFolder.appendingPathComponent("Stems", isDirectory: true)
    }

    enum LoadResult: Equatable, Sendable {
        /// No file yet: an empty queue.
        case missing
        case loaded(StemQueueFile)
        /// The file can't be read at this moment, which says nothing about what
        /// is in it. Try again.
        case unreadable
        /// The file was read and isn't a queue. No other try would help.
        case corrupt
        /// Written by a newer build. Start empty and leave it alone, so a
        /// downgrade hands the newer build its queue back on the next upgrade.
        case newerSchema(Int)
    }

    let fileURL: URL
    private let directory: URL
    /// `StemWriter.flush`, or a test's.
    private let flushToDisk: @Sendable (_ item: URL, _ full: Bool) throws -> Void
    private let io = DispatchQueue(label: "com.mdebritto.homerec.stems.queue-file", qos: .utility)
    /// Set once a newer schema is found. From then on this process never
    /// writes the file, whatever changes in memory.
    private let readOnly = OSAllocatedUnfairLock(initialState: false)
    /// The file on disk is one the last read could not use.
    private let mustMoveAside = OSAllocatedUnfairLock(initialState: false)

    var isReadOnly: Bool { readOnly.withLock { $0 } }

    init(directory: URL,
         flushToDisk: @escaping @Sendable (_ item: URL, _ full: Bool) throws -> Void = { try StemWriter.flush($0, full: $1) }) {
        self.directory = directory
        self.flushToDisk = flushToDisk
        self.fileURL = directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    /// Reads the file, after every write scheduled before the call. Blocking:
    /// call it off the main actor, as `StemJobQueue.readFile()` does.
    func load() -> LoadResult {
        io.sync { readFile() }
    }

    /// Hands a snapshot to the writer and returns at once. Snapshots are
    /// written in the order they were scheduled.
    func scheduleSave(_ file: StemQueueFile) {
        io.async { [self] in _ = writeFile(file) }
    }

    /// Writes a snapshot after every earlier one, and returns whether it is
    /// on disk. For write-ahead records, where the caller must not go on
    /// until the record is durable.
    func save(_ file: StemQueueFile) async -> Bool {
        await withCheckedContinuation { continuation in
            io.async { [self] in continuation.resume(returning: writeFile(file)) }
        }
    }

    /// Snapshots handed over from now on are written only after a matching
    /// `releaseWrites()`. Blocks nobody but their writer. For a snapshot that
    /// says something is on another disk before it is known to be.
    func holdWrites() { io.suspend() }

    /// Must follow every `holdWrites()`: a queue may not be let go suspended.
    func releaseWrites() { io.resume() }

    /// Returns once every snapshot scheduled before the call is written.
    func flush() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            io.async { continuation.resume() }
        }
    }

    /// Blocks the caller until every snapshot scheduled before the call is
    /// written, or until `limit` has passed. Only for a process that is about to
    /// end, and a write with it. The limit is what ends it when writes are held
    /// or the disk doesn't answer.
    ///
    /// Waiting for a work item, unlike for a semaphore, lends this queue the
    /// caller's priority.
    func waitForWrites(atMost limit: TimeInterval) {
        let last = DispatchWorkItem {}
        io.async(execute: last)
        if last.wait(timeout: .now() + limit) == .timedOut {
            Log.stems.error("The stems queue was not saved before the app ended")
        }
    }

    // MARK: - On the serial queue

    private func readFile() -> LoadResult {
        let result = readFileAsItIs()
        mustMoveAside.withLock { $0 = result == .unreadable || result == .corrupt }
        return result
    }

    private func readFileAsItIs() -> LoadResult {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            guard !ModelStore.isAbsence(error) else { return .missing }
            Log.stems.error("The stems queue file could not be read (error \((error as NSError).code, privacy: .public))")
            return .unreadable
        }
        let decoder = JSONDecoder()
        // The schema is read on its own first, so a newer file whose shape
        // this build can't decode is still recognised as newer, not corrupt.
        guard let header = try? decoder.decode(SchemaHeader.self, from: data), header.schema >= 1 else {
            Log.stems.error("The stems queue file is not a queue this build can read; starting a new one")
            return .corrupt
        }
        guard header.schema <= StemQueueFile.currentSchema else {
            Log.stems.error("The stems queue was written by a newer version (schema \(header.schema, privacy: .public)); leaving it untouched and keeping Stems off")
            readOnly.withLock { $0 = true }
            return .newerSchema(header.schema)
        }
        guard let file = try? decoder.decode(StemQueueFile.self, from: data) else {
            Log.stems.error("The stems queue file could not be decoded; starting a new one")
            return .corrupt
        }
        return .loaded(file)
    }

    /// Errors are logged by code only: a localized description can carry the
    /// path, and with it the take's name.
    private func writeFile(_ file: StemQueueFile) -> Bool {
        guard !isReadOnly else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            // The default date encoding is a full-precision number, which
            // `FileIdentity`'s creation date needs: rounded to a second, it
            // would no longer equal the file's, and every job would look moved.
            let data = try encoder.encode(file)
            // Not `.atomic`: that swaps the files, but doesn't say the new
            // one's bytes are on the disk first. After a power cut there must
            // be a whole file here, the old one or the new.
            let newFile = directory.appendingPathComponent(Self.fileName + ".new", isDirectory: false)
            try data.write(to: newFile)
            try flushToDisk(newFile, true)
            try moveAsideIfNeeded()
            guard rename(newFile.path, fileURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // Saved already. A volume that can't flush a folder only makes it
            // a little longer before a power cut can't bring the old file back.
            try? flushToDisk(directory, true)
            return true
        } catch {
            Log.stems.error("Could not save the stems queue (error \((error as NSError).code, privacy: .public))")
            return false
        }
    }

    /// Only once the new file is whole, so that a full disk leaves the old one
    /// where the next launch looks for it. If it can't be moved nothing is saved.
    private func moveAsideIfNeeded() throws {
        guard mustMoveAside.withLock({ $0 }) else { return }
        let unusedFile = directory.appendingPathComponent(Self.unusedFileName, isDirectory: false)
        if rename(fileURL.path, unusedFile.path) == 0 {
            Log.stems.notice("Moved aside a stems queue file that could not be used")
        } else if errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        mustMoveAside.withLock { $0 = false }
    }

    private struct SchemaHeader: Decodable {
        let schema: Int
    }
}

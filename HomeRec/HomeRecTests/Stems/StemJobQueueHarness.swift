//
//  StemJobQueueHarness.swift
//  HomeRecTests
//
//  A per-test sandbox for the stems job queue: a temporary save folder and
//  Application Support root, take files that are real regular files (so
//  `FileIdentity` behaves as it does on a user's disk), and every external
//  fact the queue reads as a plain variable the test sets.
//
//  Nothing here touches `UserDefaults.standard`, the real save folder or the
//  real Application Support.
//

import Testing
import Foundation
import AVFoundation
@testable import HomeRec

@MainActor
final class StemJobQueueHarness {
    let root: URL
    let saveDirectory: URL
    let stemsDirectory: URL

    var modelReady = true
    var sessionURL: URL?
    var recoveredPaths: Set<String> = []
    var unfinalizedPaths: Set<String> = []
    private(set) var unfinalizedChecks = 0
    private(set) var sweeps: [[URL]] = []
    var now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stems-queue-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        saveDirectory = root.appendingPathComponent("Save", isDirectory: true)
        stemsDirectory = StemJobStore.directory(inApplicationSupport: root.appendingPathComponent("AppSupport", isDirectory: true))
        try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    var queueFileURL: URL { stemsDirectory.appendingPathComponent(StemJobStore.fileName) }

    /// Weak captures: a queue that outlives its test (a mutation that defers
    /// work, say) must fail an expectation, not crash the test host.
    func dependencies() -> StemJobQueue.Dependencies {
        StemJobQueue.Dependencies(
            isModelReady: { [weak self] in self?.modelReady ?? false },
            sessionURL: { [weak self] in self?.sessionURL },
            recoveredPaths: { [weak self] in self?.recoveredPaths ?? [] },
            saveDirectory: { [weak self, saveDirectory] in self?.saveDirectory ?? saveDirectory },
            sweepTempFolders: { [weak self] in self?.sweeps.append($0) },
            isUnfinalized: { [weak self] url, _ in
                guard let self else { return true }
                unfinalizedChecks += 1
                return unfinalizedPaths.contains(url.standardizedFileURL.path)
            },
            now: { [weak self] in self?.now ?? Date(timeIntervalSinceReferenceDate: 0) }
        )
    }

    func makeQueue(isEnabled: Bool = true) -> StemJobQueue {
        StemJobQueue(directory: stemsDirectory, isEnabled: isEnabled, dependencies: dependencies())
    }

    /// A regular file in the save folder, standing in for a closed take.
    @discardableResult
    func makeTakeFile(_ name: String = "recording_\(UUID().uuidString).wav", in directory: URL? = nil) throws -> URL {
        let url = (directory ?? saveDirectory).appendingPathComponent(name)
        try Data("take".utf8).write(to: url)
        return url.standardizedFileURL
    }

    func take(
        at url: URL,
        format: AudioFormat = .wav,
        sourceKind: AudioSourceKind = .systemAll,
        duration: TimeInterval = 12
    ) -> FinalizedTake {
        FinalizedTake(closedFileAt: url, format: format, sourceKind: sourceKind, duration: duration)
    }

    /// Creates a take file and hands it to `queue` as a clean stop would.
    @discardableResult
    func finalizeNewTake(into queue: StemJobQueue, duration: TimeInterval = 12) throws -> URL {
        let url = try makeTakeFile()
        queue.takeDidFinalize(take(at: url, duration: duration))
        return url
    }

    func readQueueFile() throws -> StemQueueFile {
        try JSONDecoder().decode(StemQueueFile.self, from: Data(contentsOf: queueFileURL))
    }

    func writeQueueFile(_ file: StemQueueFile) throws {
        try FileManager.default.createDirectory(at: stemsDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(file).write(to: queueFileURL)
    }

    func writeRawQueueFile(_ text: String) throws {
        try FileManager.default.createDirectory(at: stemsDirectory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: queueFileURL)
    }

    func makeTempFolder(in directory: URL? = nil) throws -> URL {
        let url = (directory ?? saveDirectory)
            .appendingPathComponent(".homerec-stems-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: url.appendingPathComponent("recording_x - vocals.wav"))
        return url.standardizedFileURL
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
}

/// Records what the queue tells its runner.
@MainActor
final class SpyStemJobRunner: StemJobRunning {
    private(set) var runnableCount = 0
    private(set) var cancelled: [StemAttempt] = []

    func jobsDidBecomeRunnable() { runnableCount += 1 }
    func cancelAttempt(_ attempt: StemAttempt) { cancelled.append(attempt) }
}

/// Real WAV files from the real encoder: one closed cleanly, one copied aside
/// while still open, which is byte-for-byte what a crash leaves behind.
@MainActor
enum StemsWAVFixtures {
    static func makeFinalizedAndCrashed(in directory: URL) throws -> (finalized: URL, crashed: URL) {
        let finalized = directory.appendingPathComponent("recording_final.wav")
        let live = directory.appendingPathComponent("recording_live.wav")
        let crashed = directory.appendingPathComponent("recording_crashed.wav")
        let buffer = SampleBufferFixtures.makePCMBuffer(channels: 2, frames: 4_800, sampleRate: 48_000, interleaved: false) { channel, frame in
            Float(sin(Double(frame) * 0.05)) * (channel == 0 ? 0.4 : 0.2)
        }
        do {
            let encoder = WAVWriter()
            try encoder.createFile(at: finalized, sampleRate: 48_000, channels: 2)
            try encoder.writeBuffer(buffer)
            try encoder.finalize()
        }
        let open = WAVWriter()
        try open.createFile(at: live, sampleRate: 48_000, channels: 2)
        try open.writeBuffer(buffer)
        try FileManager.default.copyItem(at: live, to: crashed)
        try open.finalize()
        return (finalized, crashed)
    }
}

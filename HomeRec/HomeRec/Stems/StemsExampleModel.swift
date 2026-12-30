//
//  StemsExampleModel.swift
//  HomeRec
//
//  A model to try the whole path with while none is hosted: an entry that says
//  it is an example, and a download that fetches nothing. The launch argument
//  `-HomeRecStemsDevExampleMode` picks how that download ends (see
//  docs/stems-dev.md). Everything after it is the app's own.
//
//  Debug builds only, all of it, and it makes no network request.
//

#if DEBUG
import Foundation
import os

nonisolated enum StemsExampleModel {
    /// How the pretend download ends.
    enum Mode: String, CaseIterable, Sendable {
        /// Takes a while, then delivers the archive the developer named.
        case slow
        /// Gets part of the way and loses the connection.
        case fail
        /// The host no longer has the file.
        case missing
    }

    /// Longer than 15 bytes, so that the Release binary check can see it.
    static let id = "home-rec-example-model"
    /// Under the app's data folder, one folder per mode, holding this session's
    /// model and queue. The developer's own are not touched, and a model one
    /// mode installed doesn't hide the terms from another.
    static let folderName = "Example"
    /// The size the entry claims. The named archive is not this long, so the
    /// installer doesn't hold this one entry to it.
    static let archiveBytes: Int64 = 48_000_000
    /// The cap on extraction, roomy enough for a real converted model.
    static let installedBytes: Int64 = 512_000_000
    /// Stands in where no archive was named, and so nothing is ever verified.
    static let noArchiveSHA256 = String(repeating: "0", count: 64)
    /// A slow download's length, in waits of `stepInterval`.
    static let slowSteps = 40
    /// A failing one gets this far.
    static let failingSteps = 10
    static let stepInterval: TimeInterval = 1

    /// The mode's own Off or On, so that the developer's is neither read nor
    /// written.
    static func preferenceKey(for mode: Mode) -> String { "stemsEnabledExample-\(mode.rawValue)" }

    static func dataFolder(inAppDataFolder folder: URL, mode: Mode) -> URL {
        folder.appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(mode.rawValue, isDirectory: true)
    }

    static func catalog(archiveSHA256: String) -> ModelCatalog {
        ModelCatalog(entries: [ModelEntry(
            id: id, version: "1", contract: ModelContract.cacSTFTHTDemucsV1,
            displayName: "Example model",
            // `.invalid` never resolves; nothing asks for it anyway.
            url: URL(string: "https://example.invalid/home-rec-example-model.aar")!,
            archiveBytes: archiveBytes, archiveSHA256: archiveSHA256, installedBytes: installedBytes,
            licence: ModelLicence(statement: "Example license",
                                  url: URL(string: "https://example.com/")!,
                                  termsHash: "home-rec-example-terms-1"),
            publisher: "Home Rec",
            trainingData: "example data"
        )])
    }
}

// MARK: - The download that isn't one

nonisolated final class StemsExampleDownloader: ModelDownloading {
    private let store: ModelStore
    private let mode: StemsExampleModel.Mode
    private let archive: URL?
    private let clock: any PollClock
    private let inFlight = OSAllocatedUnfairLock<[UUID: Task<Result<DownloadedModelArchive, ModelDownloadError>, Never>]>(initialState: [:])

    /// Stores its arguments. Reads and creates nothing.
    init(store: ModelStore, mode: StemsExampleModel.Mode, archive: URL?, clock: any PollClock) {
        self.store = store
        self.mode = mode
        self.archive = archive
        self.clock = clock
    }

    func download(_ permit: ModelDownloadPermit,
                  progress: @escaping @MainActor @Sendable (ModelDownloadProgress) -> Void)
        async throws(ModelDownloadError) -> DownloadedModelArchive {
        let entry = permit.entry
        let id = UUID()
        let work = Task(priority: .utility) { await self.run(entry, progress: progress) }
        inFlight.withLock { $0[id] = work }
        defer { _ = inFlight.withLock { $0.removeValue(forKey: id) } }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        return try result.get()
    }

    func cancel() {
        for task in inFlight.withLock({ Array($0.values) }) { task.cancel() }
    }

    private func run(_ entry: ModelEntry, progress: @MainActor @Sendable (ModelDownloadProgress) -> Void)
        async -> Result<DownloadedModelArchive, ModelDownloadError> {
        StemsLogEvent.modelDownload.log(token: "start", ["bytes": String(entry.archiveBytes)])
        do throws(ModelDownloadError) {
            let delivered: DownloadedModelArchive
            switch mode {
            case .missing:
                throw .withdrawn
            case .fail:
                try await count(to: StemsExampleModel.failingSteps, of: entry, progress: progress)
                throw .other(.network)
            case .slow:
                try await count(to: StemsExampleModel.slowSteps, of: entry, progress: progress)
                delivered = try await deliver(entry)
            }
            StemsLogEvent.modelDownload.log(token: "done", ["bytes": String(entry.archiveBytes)])
            return .success(delivered)
        } catch {
            if error == .cancelled {
                StemsLogEvent.modelDownload.log(token: "cancel")
            } else {
                StemsLogEvent.modelDownload.log(token: "fail", ["reason": error.logReason])
            }
            return .failure(error)
        }
    }

    /// Waits out the first `steps` of a slow download, reporting each.
    private func count(to steps: Int, of entry: ModelEntry,
                       progress: @MainActor @Sendable (ModelDownloadProgress) -> Void)
        async throws(ModelDownloadError) {
        for step in 1...steps {
            do {
                try await clock.sleep(for: StemsExampleModel.stepInterval)
            } catch {
                throw .cancelled
            }
            if Task.isCancelled { throw .cancelled }
            let received = entry.archiveBytes * Int64(step) / Int64(StemsExampleModel.slowSteps)
            await progress(ModelDownloadProgress(received: received, total: entry.archiveBytes))
        }
    }

    /// Copies the named archive to where a download would have left it.
    private func deliver(_ entry: ModelEntry) async throws(ModelDownloadError) -> DownloadedModelArchive {
        guard let archive else { throw .other(.file) }
        let store = store
        // GCD work cannot see the caller's cancellation through Task.isCancelled.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let staging: URL? = await withTaskCancellationHandler {
            await StemsBackgroundIO.run {
                // Follow a link to the named file, but never wait on a pipe.
                let fd = Darwin.open(archive.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { return nil }
                let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? source.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_size <= LocalModelArchive.maxArchiveBytes,
                      let staging = try? store.makeStaging() else { return nil }
                do {
                    try ModelInstaller.copyArchive(from: source, into: staging) { !cancelled.withLock { $0 } }
                    return staging
                } catch {
                    try? FileManager.default.removeItem(at: staging)
                    return nil
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        guard let staging else { throw Task.isCancelled ? .cancelled : .other(.file) }
        if Task.isCancelled {
            await StemsBackgroundIO.run { try? FileManager.default.removeItem(at: staging) }
            throw .cancelled
        }
        return DownloadedModelArchive(entry: entry, staging: staging,
                                      archive: staging.appending(path: ModelDownloader.archiveName))
    }
}
#endif

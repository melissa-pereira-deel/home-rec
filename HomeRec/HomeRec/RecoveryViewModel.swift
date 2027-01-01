//
//  RecoveryViewModel.swift
//  HomeRec
//
//  BL-140: state for the Recover Recordings window. Deliberately thin — the
//  detection and repair logic lives behind `AudioFileRecovering`, so this type
//  only orchestrates and reports.
//

import Foundation
import Combine
import AppKit

@MainActor
final class RecoveryViewModel: ObservableObject {

    @Published private(set) var recordings: [RecoverableRecording] = []
    @Published private(set) var hasScanned = false
    /// Set when an action fails, so the window can say so rather than silently
    /// doing nothing — the same honesty BL-016 added to the stop path.
    @Published var errorMessage: String?

    private let scanner: RecoveryScanning
    /// The file being written right now, if any. A live recording is unfinalized
    /// by definition and must never be offered for recovery.
    private let inProgressURL: @MainActor () -> URL?

    /// Files the user has already recovered, by path, with the identity of the
    /// file they recovered there.
    ///
    /// Detection alone can't carry this. Repairing a WAV or FLAC changes the
    /// bytes the detector reads, so those rows disappear on the next scan — but
    /// **M4A repair is intentionally a no-op** (BL-016's fragments already play),
    /// so its row would survive its own recovery and the button would look dead.
    /// Requirement 7 is about the user's action, not the file's state.
    ///
    /// The identity is what lets a new take interrupted under a recovered
    /// file's name be offered: the path matches, the file does not.
    private var handled: [String: FileIdentity]
    /// `nil` remembers recoveries for this window's lifetime only. The app
    /// passes one. Tests that are not about this leave it out, so they never
    /// read or write the real app's settings: the test host is the app, and
    /// `.standard` is its domain.
    private let recoveredStore: RecoveredRecordingsStore?

    private let repairs: RepairQueue
    /// Every repair that has not ended, also one that was given up and has not
    /// noticed yet: it may still have a temporary copy.
    @Published private var jobs: [RepairJob] = []

    init(
        scanner: RecoveryScanning,
        inProgressURL: @escaping @MainActor () -> URL? = { nil },
        recoveredStore: RecoveredRecordingsStore? = nil,
        repairs: RepairQueue = RepairQueue()
    ) {
        self.repairs = repairs
        self.scanner = scanner
        self.inProgressURL = inProgressURL
        self.recoveredStore = recoveredStore
        self.handled = recoveredStore?.load() ?? [:]
    }

    var isEmpty: Bool { hasScanned && recordings.isEmpty }

    func refresh() {
        recordings = scanner.scan(excluding: inProgressURL())
            .filter { !isHandled($0) }
        hasScanned = true
    }

    /// Whether Recover was pressed for this row and hasn't ended.
    func isRecovering(_ recording: RecoverableRecording) -> Bool {
        jobs.contains { $0.url == recording.url && !$0.isCancelled }
    }

    /// Returns when the recording is recovered, or can't be. The slow part runs
    /// on `RepairQueue`; the checks before and after it, and the replacement
    /// itself, run here, on the main actor.
    func recover(_ recording: RecoverableRecording) async {
        // Read before the checks, so nothing can change after them unseen.
        let source = FileVersion(atPath: recording.url.standardizedFileURL.path)
        guard !isRecovering(recording), canModify(recording) else { return }
        guard let source else { return reportRecordingChanged() }
        do {
            guard recording.isRepairable else { throw AudioFileRecoveryError.notRepairable }
            let job = repairs.job(for: recording.url, source: source) { [weak self] job in
                Task { @MainActor in
                    if self?.inProgressURL() != nil { job.makeRoom() }
                }
            }
            jobs.append(job)
            defer { jobs.removeAll { $0 === job } }
            let outcome = try await repairs.prepare(job, recording.format)

            // Seconds have passed, and a recording may have begun meanwhile.
            // From here to the end of `install` nothing suspends. Recordings
            // claim their file on this actor too, so none can claim this one
            // between the check and the replacement.
            guard !job.isCancelled, !refuseIfInUse(recording) else { return job.removeCopy() }
            if let repairedIdentity = try job.install(outcome, expectedIdentity: recording.identity) {
                handled[recording.url.standardizedFileURL.path] = repairedIdentity
                recoveredStore?.save(handled)
            }
            refresh()
        } catch is CancellationError {
            // The window was closed or the app is quitting. Nothing changed.
        } catch AudioFileRecoveryError.recordingChanged {
            reportRecordingChanged()
        } catch {
            errorMessage = error.localizedDescription
            // A full drive is the likely cause, and only the suggestion says so.
            if let suggestion = (error as? AudioFileRecoveryError)?.recoverySuggestion {
                errorMessage = "\(error.localizedDescription). \(suggestion)."
            }
        }
    }

    /// Gives up every repair, and leaves its recording as it was. Returns at
    /// once; each repair removes its own temporary copy a moment later.
    func cancelRepairs() {
        guard !jobs.isEmpty else { return }
        objectWillChange.send()
        jobs.forEach { $0.cancel() }
    }

    /// The same when the app is about to end, and so will the repairs' own
    /// thread: removes the copies here. A drive that doesn't answer must not
    /// keep the app from quitting, so this waits only `limit`.
    func abandonRepairs(limit: DispatchTimeInterval = .seconds(2)) {
        cancelRepairs()
        let jobs = jobs
        guard !jobs.isEmpty else { return }
        let removed = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            jobs.forEach { $0.removeCopy() }
            removed.signal()
        }
        _ = removed.wait(timeout: .now() + limit)
    }

    func revealInFinder(_ recording: RecoverableRecording) {
        NSWorkspace.shared.activateFileViewerSelecting([recording.url])
    }

    func moveToTrash(_ recording: RecoverableRecording) {
        guard !isRecovering(recording), canModify(recording) else { return }
        do {
            guard FileIdentity(atPath: recording.url.standardizedFileURL.path) == recording.identity else {
                throw AudioFileRecoveryError.recordingChanged
            }
            try FileManager.default.trashItem(at: recording.url, resultingItemURL: nil)
            refresh()
        } catch AudioFileRecoveryError.recordingChanged {
            reportRecordingChanged()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func isHandled(_ recording: RecoverableRecording) -> Bool {
        let path = recording.url.standardizedFileURL.path
        return handled[path].map { recording.identity.isSavedFile($0) } ?? false
    }

    /// Whether a recording is using this row's file. Says so if it is.
    private func refuseIfInUse(_ recording: RecoverableRecording) -> Bool {
        guard recording.url.standardizedFileURL == inProgressURL()?.standardizedFileURL else { return false }
        errorMessage = "This recording is still in use. Wait until it finishes before recovering it or moving it to Trash."
        refresh()
        return true
    }

    /// Checks a row before anything is done with it. The answer holds only
    /// until the caller suspends: recordings claim their file on this actor.
    private func canModify(_ recording: RecoverableRecording) -> Bool {
        guard !refuseIfInUse(recording) else { return false }
        let path = recording.url.standardizedFileURL
        guard !isHandled(recording),
              FileIdentity(atPath: path.path) == recording.identity,
              let current = scanner.candidate(at: recording.url, excluding: inProgressURL()),
              current.identity == recording.identity,
              current.isRepairable == recording.isRepairable else {
            reportRecordingChanged()
            return false
        }
        return true
    }

    private func reportRecordingChanged() {
        errorMessage = AudioFileRecoveryError.recordingChanged.localizedDescription
        refresh()
    }

    // MARK: - Display helpers

    func sizeText(_ recording: RecoverableRecording) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(recording.byteCount), countStyle: .file)
    }

    func dateText(_ recording: RecoverableRecording) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: recording.modifiedAt)
    }
}

//
//  StemsDevSession.swift
//  HomeRec
//
//  The developer's way to split takes before there is any UI: launch arguments
//  name a converted model on this Mac, and the app installs it, turns Stems on
//  for that session and says what is happening in the log. How to run it is in
//  docs/stems-dev.md.
//
//  With `-HomeRecStemsDevExampleMode` it does neither: the app offers the
//  example model instead (`StemsExampleModel`), and the arguments name the file
//  its pretend download delivers.
//
//  Debug builds only, all of it. A shipped app installs nothing but the models
//  it pins.
//
//  The session changes nothing that outlives it: the user's Stems preference is
//  neither read differently nor written. What stays is what the feature itself
//  keeps, in the Debug build's own data folder: the installed model, and the
//  queue.
//
//  An example session is apart from all of that. Its Off or On is kept under a
//  key of its own, and its model and queue in a folder of its own, one of each
//  per mode, so that a run of it changes nothing of the developer's.
//
//  Privacy: the arguments hold a path, so none of the messages here carries one
//  of them, nor anything derived from a take's file. Fixed sentences, job ids,
//  a model reference and percentages are all that is written.
//

#if DEBUG
import Combine
import Foundation
import os

@MainActor
final class StemsDevSession {

    /// What the launch arguments ask for.
    nonisolated enum Request: Equatable, Sendable {
        /// No archive was named: Stems follows the user's preference.
        case none
        case install(LocalModelArchive)
        /// Offer the example model. The archive is what a slow download
        /// delivers; the other modes need none.
        case example(StemsExampleModel.Mode, LocalModelArchive?)
        /// They can't be followed, with the reason to log.
        case refused(String)

        init(path: String?, sha256: String?, exampleMode: String? = nil) {
            guard let exampleMode else {
                self.init(archivePath: path, sha256: sha256)
                return
            }
            guard let mode = StemsExampleModel.Mode(rawValue: exampleMode) else {
                self = .refused("the example mode must be slow, fail or missing")
                return
            }
            switch Request(path: path, sha256: sha256) {
            case .install(let archive):
                self = .example(mode, archive)
            case .none where mode == .slow:
                self = .refused("the slow example needs the archive and its SHA-256")
            case .none:
                self = .example(mode, nil)
            case let other:
                self = other
            }
        }

        private init(archivePath path: String?, sha256: String?) {
            switch (path, sha256) {
            case (nil, nil):
                self = .none
            case (_?, nil):
                self = .refused("the archive's SHA-256 is missing")
            case (nil, _?):
                self = .refused("a SHA-256 was given without an archive")
            case (let path?, let sha256?):
                let expanded = (path as NSString).expandingTildeInPath
                guard expanded.hasPrefix("/") else {
                    self = .refused("the archive's path must be absolute")
                    return
                }
                let archive = LocalModelArchive(url: URL(fileURLWithPath: expanded, isDirectory: false), expectedSHA256: sha256)
                guard ModelCatalog.isSHA256Hex(archive.expectedSHA256) else {
                    self = .refused("the SHA-256 is not 64 hexadecimal digits")
                    return
                }
                self = .install(archive)
            }
        }
    }

    let request: Request
    private let write: @MainActor (String) -> Void
    private var changes: AnyCancellable?
    private var isReportScheduled = false
    private var lastModelLine: String?
    private var lastJobLines: [UUID: String] = [:]

    /// Reads the launch arguments. Nil when they ask for nothing.
    init?(defaults: UserDefaults, write: @escaping @MainActor (String) -> Void) {
        let request = Request(
            path: defaults.string(forKey: StemsFeature.devArchivePathDefaultsKey),
            sha256: defaults.string(forKey: StemsFeature.devArchiveSHA256DefaultsKey),
            exampleMode: defaults.string(forKey: StemsFeature.devExampleModeDefaultsKey)
        )
        guard request != .none else { return nil }
        self.request = request
        self.write = write
    }

    static func writeToLog(_ line: String) {
        Log.stems.notice("dev session: \(line, privacy: .public)")
    }

    /// Whether Stems is on for this session, whatever the preference says.
    var turnsStemsOn: Bool {
        if case .install = request { return true }
        return false
    }

    /// The example model to offer in place of the shipped catalog, if asked.
    var example: (mode: StemsExampleModel.Mode, archive: LocalModelArchive?)? {
        if case .example(let mode, let archive) = request { return (mode, archive) }
        return nil
    }

    /// Asks for the install and starts reporting. Call before `models.start()`:
    /// the request then runs as soon as the store has been read.
    func begin(with models: ModelManager, queue: StemJobQueue) {
        switch request {
        case .none:
            return
        case .refused(let reason):
            write("the launch arguments can't be used: \(reason). No model is installed, and Stems follows its preference")
            return
        case .install(let archive):
            write("Stems is on for this session; takes are split once the model is ready")
            models.installLocalArchive(archive)
        case .example(let mode, _):
            write("an example model is offered, mode \(mode.rawValue). Nothing is downloaded, and Stems follows the choice made for this mode")
        }
        changes = models.objectWillChange.merge(with: queue.objectWillChange).sink { [weak self, weak models, weak queue] _ in
            MainActor.assumeIsolated {
                guard let self, let models, let queue else { return }
                self.scheduleReport(of: models, queue)
            }
        }
    }

    // MARK: - Progress

    /// Both announce a change before making it, and several may come in one
    /// turn: the report is made once, from what they say after the turn.
    private func scheduleReport(of models: ModelManager, _ queue: StemJobQueue) {
        guard !isReportScheduled else { return }
        isReportScheduled = true
        Task(priority: .utility) { [weak self, weak models, weak queue] in
            guard let self else { return }
            isReportScheduled = false
            guard let models, let queue else { return }
            report(models, queue)
        }
    }

    private func report(_ models: ModelManager, _ queue: StemJobQueue) {
        if models.isStateKnown {
            let line = Self.line(for: models.state, reference: models.modelReference, lastFailure: models.lastInstallFailure)
            if line != lastModelLine {
                lastModelLine = line
                write(line)
            }
        }
        var lines: [UUID: String] = [:]
        for job in queue.jobs {
            let line = Self.line(for: queue.status(for: job.takeURL))
            lines[job.id] = line
            if line != lastJobLines[job.id] { write("job \(StemsLogEvent.id(job.id)): \(line)") }
        }
        for id in lastJobLines.keys where lines[id] == nil {
            write("job \(StemsLogEvent.id(id)): \(Self.line(forDropped: queue.lastOutcome))")
        }
        lastJobLines = lines
    }

    nonisolated static func line(for state: ModelInstallState, reference: String?, lastFailure: ModelInstallFailure?) -> String {
        switch state {
        case .unavailable, .notInstalled:
            "no model is installed"
        case .waitingForRecording:
            "the model is downloaded once the open recording is saved"
        case .downloading:
            "the model is downloading"
        case .preparing:
            "the model is being prepared: checked, unpacked, compiled and warmed up"
        case .installed where lastFailure != nil:
            "the model is ready: \(reference ?? "unnamed"). But the last install had a problem: \(reason(lastFailure))"
        case .installed:
            "the model is ready: \(reference ?? "unnamed")"
        case .failed(let failure):
            "the model can't be used: \(reason(failure))"
        }
    }

    private nonisolated static func reason(_ failure: ModelInstallFailure?) -> String {
        switch failure {
        case .integrity: "the archive doesn't match its SHA-256, or holds no model package"
        case .noSpace: "there isn't enough free space"
        case .offline: "offline"
        case .downloadNotAvailable: "the host no longer has the file (404 or 410)"
        case .notWorking, .other, nil: "see the reason= of the last model.install line"
        }
    }

    nonisolated static func line(for status: StemJobStatus) -> String {
        switch status {
        case .none: "gone"
        case .queued: "waiting its turn"
        // In tenths, so that a long take doesn't fill the log.
        case .running(let fraction): "splitting, \(Int((fraction * 10).rounded(.down)) * 10)%"
        case .paused(let reason): "paused (\(reason.logToken.rawValue))"
        case .failed(let failure): "failed (\(failure.logToken))"
        case .done: "done; the stems folder is beside the take"
        }
    }

    nonisolated static func line(forDropped outcome: StemLastOutcome?) -> String {
        guard let outcome else { return "dropped" }
        return "dropped, " + outcome.outcome.rawValue + (outcome.reason.map { " (\($0))" } ?? "")
    }
}
#endif

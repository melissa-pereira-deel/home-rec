//
//  ModelInstallState.swift
//  HomeRec
//
//  The one install state the Settings row binds to and the stems queue gates
//  on, the failures it can show, the interface the UI drives it through, and
//  where an install's archive comes from.
//

import Combine
import Foundation

/// Where the separation model stands on this Mac.
nonisolated enum ModelInstallState: Equatable, Sendable {
    /// Nothing can be offered (an empty catalog, or every entry revoked) and
    /// nothing usable is installed. The Settings row is hidden.
    case unavailable
    /// A model can be downloaded; the consent row shows its size from
    /// `ModelCatalog.bundledDownloadBytes`, with no network.
    case notInstalled
    /// Download was pressed while a recording was open, or the app quitting.
    /// The request is made once the recording's file is closed.
    case waitingForRecording
    /// Bytes received of the archive's pinned size.
    case downloading(received: Int64, total: Int64)
    /// Extracting, compiling and warming up, including any wait for a take to
    /// end first.
    case preparing
    /// Ready for separation. The only state in which stems are made.
    case installed(version: String)
    case failed(ModelInstallFailure)
}

// Exhaustive with no `default`, both of them: a new state has to be decided.
nonisolated extension ModelInstallState {
    /// A model was asked for and is still coming. Not after a failure, which
    /// only the user can end.
    var isOnItsWay: Bool {
        switch self {
        case .waitingForRecording, .downloading, .preparing: true
        case .unavailable, .notInstalled, .installed, .failed: false
        }
    }

    /// What waiting recordings are waiting for is the setup: it goes on, or it
    /// failed and waits for the user. Recordings that end now are kept for it.
    var isSetupUnfinished: Bool {
        switch self {
        case .waitingForRecording, .downloading, .preparing, .failed: true
        case .unavailable, .notInstalled, .installed: false
        }
    }

    var hasFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Why an install failed, at the granularity the UI distinguishes.
nonisolated enum ModelInstallFailure: Equatable, Sendable {
    case offline
    case noSpace(requiredBytes: Int64)
    case integrity
    /// The host answered 404 or 410: it no longer has the file. Apart from
    /// `.other` because asking again can't help, only an update can.
    case downloadNotAvailable
    /// The model came, or was here already, and can't be used: Core ML or its
    /// contract refuses it, or its files can't be read or put in place.
    case notWorking
    /// Everything else that kept a model from coming.
    case other
}

/// What the stems UI needs from the model installer, and nothing more.
///
/// There is deliberately no way to remove a model from here: turning Stems
/// off keeps the model, so turning it on again needs no second download.
@MainActor
protocol ModelInstalling: AnyObject {
    /// The current state.
    var state: ModelInstallState { get }

    /// The current state followed by every change, without repeats.
    /// Download progress arrives at most four times a second.
    var statePublisher: AnyPublisher<ModelInstallState, Never> { get }

    /// The model the consent row offers, or `nil` when the state is
    /// `.unavailable`. Its `licence` is the text the row must show, and its
    /// `archiveBytes` the size.
    var offeredEntry: ModelEntry? { get }

    /// The user pressed Download under `entry`'s terms.
    ///
    /// Records that acknowledgment (id, version, the terms hash shown, the
    /// date) before anything else, then starts the download, or while a
    /// recording is open waits for its file to be closed first. The state has
    /// changed when this returns. Passing the entry the row displayed, rather
    /// than re-reading the catalog, ties the acknowledgment to the exact terms
    /// the user saw. Ignored unless the state is `.notInstalled` or `.failed`,
    /// and unless `entry` is still offered.
    func startDownload(_ entry: ModelEntry)

    /// Stops a download, the wait for one, or a preparation. The state returns
    /// to `.notInstalled` at once, even if a compile in flight finishes later;
    /// its result is discarded.
    ///
    /// If a usable model was already there, it is kept, and the state returns
    /// to `.installed` once the cancelled work has ended rather than at once:
    /// a compile or load in flight can't be interrupted, and `.installed`
    /// promises that the model can be used now.
    func cancel()
}

/// Where an install's archive comes from.
nonisolated enum ModelInstallSource: Equatable, Sendable {
    /// A catalog entry, downloaded. Holding a permit, not a bare entry, means
    /// the installer cannot start a download the user has not consented to:
    /// only the model store issues permits, and only for acknowledged terms.
    case download(ModelDownloadPermit)

    /// An archive already on this Mac, such as a locally converted model.
    ///
    /// It has no catalog entry: its id, version and contract come from the
    /// model's own embedded metadata, read by the installer. No network is
    /// involved and no acknowledgment is needed, because the person who
    /// chose the file already holds it. It installs into the same
    /// `<id>/<version>` layout as a downloaded model, and its receipt records
    /// it as local, so it is never mistaken for the catalog's entry of the
    /// same id and version.
    case localArchive(URL)

    /// How the receipt records this source.
    var receiptSource: ModelReceipt.Source {
        switch self {
        case .download: .catalog
        case .localArchive: .localArchive
        }
    }
}

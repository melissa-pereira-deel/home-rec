//
//  StemsModelStrip.swift
//  HomeRec
//
//  The strip at the bottom of the window and of the menu-bar popover, about a
//  stems model that didn't download, or doesn't work. It is about Stems and not
//  about one recording, which is why it is not on the line under Show in Finder.
//

import Foundation

/// What the strip says. There is one value for both surfaces.
nonisolated enum StemsModelStrip: Equatable, Sendable {
    case failed(StemsModelProblem)
    /// Only after a failure: a first download is the panel's to tell about.
    case downloading(StemsPercent)
    case settingUp

    nonisolated enum Action: Equatable, Sendable { case tryAgain, checkForUpdates }

    /// The first line, or all of it.
    var what: String {
        switch self {
        case .failed(.downloadNotAvailable): StemsCopy.modelNotAvailable
        case .failed(.notWorking): StemsCopy.modelNotWorking
        case .failed: StemsCopy.modelNotDownloaded
        case .downloading(let percent): StemsCopy.downloadingModel(percent)
        case .settingUp: StemsCopy.settingUpModel
        }
    }

    /// The reason, where it is known and says what to do. Or what to do, where
    /// only an update can help and there is no button for it.
    ///
    /// - Parameter action: the button beside it, if there is one.
    func why(beside action: Action?) -> String? {
        switch self {
        case .failed(.noConnection): StemsCopy.becauseNoConnection
        case .failed(.notEnoughSpace): StemsCopy.becauseNotEnoughSpace
        case .failed(.downloadNotAvailable): action == nil ? StemsCopy.downloadNotAvailableAdvice : nil
        case .failed, .downloading, .settingUp: nil
        }
    }

    /// The size, which the panel has on show.
    var tooltip: String? {
        if case .failed(let problem) = self, case .notEnoughSpace = problem { return problem.advice }
        return nil
    }

    func spokenLabel(beside action: Action?) -> String {
        switch self {
        case .failed: [what, why(beside: action)].compactMap { $0 }.joined(separator: " ")
        case .downloading: StemsCopy.spokenDownloadingModel
        case .settingUp: StemsCopy.spokenSettingUpModel
        }
    }

    var spokenValue: String? {
        if case .downloading(let percent) = self { return StemsCopy.spokenPercent(percent) }
        return nil
    }

    var action: Action? {
        guard case .failed(let problem) = self else { return nil }
        return problem.canBeTriedAgain ? .tryAgain : .checkForUpdates
    }

    /// - Parameters:
    ///   - shown: what the strip said until now, if there was one. Only a
    ///     failure brings it, and then it stays through the next try.
    ///   - holdsFailureBack: a next try has just begun, and goes on being shown
    ///     although it failed at once.
    init?(after shown: StemsModelStrip?, settings: StemsSettingsStatus, holdsFailureBack: Bool) {
        let begun = StemsModelStrip.downloading(StemsPercent(fraction: 0))
        switch settings {
        case .hidden, .off, .on(.ready): return nil
        case .on(.failed(let problem)) where !holdsFailureBack: self = .failed(problem)
        case .on(.failed):
            if let shown, shown.action == nil { self = shown } else { self = begun }
        // Until the state is known again, nothing has changed.
        case .notKnownYet: if let shown { self = shown } else { return nil }
        case .on(.waitingForRecording), .on(.downloading), .on(.settingUp):
            guard shown != nil else { return nil }
            switch settings {
            case .on(.downloading(let percent)): self = .downloading(percent)
            case .on(.settingUp): self = .settingUp
            // Nobody sees the strip before the recording is saved, and then the
            // download begins.
            default: self = begun
            }
        }
    }
}

//
//  StemsMenuEntries.swift
//  HomeRec
//
//  The Stems row of the ••• menu, which is also the icon's right-click menu:
//  what it shows, and what a click on it does.
//
//  The rows are built from a snapshot made as the menu opens. The menu may be
//  out of date by the time a row is chosen, so a row only says what the user
//  wants, and `StemsStatusModel.menuRowChosen` decides what that means by then.
//

import Foundation

/// What a row asks for.
nonisolated enum StemsMenuClick: String, CaseIterable, Sendable {
    case off, on, tryAgain

    /// The row's id in the menu.
    var rowID: String { "stems.\(rawValue)" }
}

/// What the menu shows of Stems. Where nothing of it may show, there is none.
nonisolated enum StemsMenuSnapshot: Equatable, Sendable {
    /// Whether anything is on can't be told yet.
    case notKnownYet
    /// - needsTerms: there is a model to download first.
    case off(needsTerms: Bool)
    /// - offAsks: Off would take the stems of recordings that wait for them.
    case on(Setup, offAsks: Bool)

    /// How far the model is. No percentage: an open menu wouldn't follow it.
    nonisolated enum Setup: Equatable, Sendable {
        case ready, waitingForRecording, downloading, settingUp
        /// - tryAgainAsks: Try Again may have to ask for the terms.
        case failed(StemsModelProblem, tryAgainAsks: Bool)
    }

    /// - Parameter settings: the state that every place shares, without a
    ///   question that one of them asks.
    init?(_ settings: StemsSettingsStatus, needsTerms: Bool, offAsks: Bool, tryAgainAsks: Bool) {
        switch settings {
        case .hidden: return nil
        case .notKnownYet: self = .notKnownYet
        case .off, .consent: self = .off(needsTerms: needsTerms)
        case .on(let progress):
            let setup: Setup = switch progress {
            case .ready: .ready
            case .waitingForRecording: .waitingForRecording
            case .downloading: .downloading
            case .settingUp: .settingUp
            case .failed(let problem): .failed(problem, tryAgainAsks: tryAgainAsks)
            }
            self = .on(setup, offAsks: offAsks)
        }
    }
}

// MARK: - The rows

extension OverflowMenu {

    /// The Stems row and the separator that ends it, or nothing at all.
    ///
    /// Not among the capture sources, which are hidden while recording: this
    /// row stays, and is the first one then.
    static func stemsEntries(_ context: OverflowContext,
                             onClick: @escaping @MainActor (StemsMenuClick) -> Void) -> [OverflowEntry] {
        guard let stems = context.stems else { return [] }
        let isOn = if case .on = stems { true } else { false }
        return [
            .submenu(OverflowSubmenu(
                id: "stems",
                title: stems.title,
                toolTip: StemsCopy.menuTooltip,
                isChecked: isOn,
                isSourceRow: false,
                entries: stemsRows(stems, onClick)
            )),
            .separator,
        ]
    }

    /// A title ends in "…" where the click will open the window.
    private static func stemsRows(_ stems: StemsMenuSnapshot,
                                  _ onClick: @escaping @MainActor (StemsMenuClick) -> Void) -> [OverflowEntry] {
        func row(_ click: StemsMenuClick, _ title: String, isChecked: Bool = false, isEnabled: Bool = true)
            -> OverflowEntry {
            .action(OverflowAction(id: click.rowID, title: title, isChecked: isChecked, isEnabled: isEnabled,
                                   perform: { onClick(click) }))
        }

        switch stems {
        case .notKnownYet:
            return [
                row(.off, StemsCopy.off, isEnabled: false),
                row(.on, StemsCopy.menuNewRecordings, isEnabled: false),
                .disabledNotice(StemsCopy.menuNotKnownYet),
            ]
        case .off(let needsTerms):
            return [
                row(.off, StemsCopy.off, isChecked: true),
                row(.on, needsTerms ? StemsCopy.menuNewRecordingsAsks : StemsCopy.menuNewRecordings),
            ]
        case .on(let setup, let offAsks):
            let choice = [
                row(.off, offAsks ? StemsCopy.menuOffAsks : StemsCopy.off),
                row(.on, StemsCopy.menuNewRecordings, isChecked: true),
            ]
            switch setup {
            case .ready, .failed(.downloadNotAvailable, _):
                return choice
            case .waitingForRecording:
                return choice + [.separator, .disabledNotice(StemsCopy.downloadsAfterRecording)]
            case .downloading:
                return choice + [.separator, .disabledNotice(StemsCopy.menuDownloading)]
            case .settingUp:
                return choice + [.separator, .disabledNotice(StemsCopy.menuSettingUp)]
            case .failed(_, let asks):
                return choice + [.separator, row(.tryAgain, asks ? StemsCopy.menuTryAgainAsks : StemsCopy.menuTryAgain)]
            }
        }
    }
}

private nonisolated extension StemsMenuSnapshot {
    /// The row itself says what went wrong, so that nobody has to open it to
    /// find out.
    var title: String {
        guard case .on(.failed(let problem, _), _) = self else { return StemsCopy.menuTitle }
        return switch problem {
        case .download: StemsCopy.menuTitleDownloadFailed
        case .noConnection: StemsCopy.menuTitleNoConnection
        case .notEnoughSpace: StemsCopy.menuTitleNotEnoughSpace
        case .downloadNotAvailable: StemsCopy.menuTitleDownloadNotAvailable
        }
    }
}

// MARK: - The click

extension StemsStatusModel {

    /// Carries out a click on a Stems row, by what is true now and not by what
    /// the menu showed. Asking for what is in force already, or for what is no
    /// longer possible, does nothing.
    ///
    /// So a row may do other than its title said, and always the safe thing:
    /// "Off" asks if a recording has begun to wait since, and "New Recordings…"
    /// asks nothing if a model has arrived.
    ///
    /// - Parameter showWindow: opens the small window or brings it forward.
    ///   Called only with a question open in it.
    /// - Returns: the read of the disk that Try Again… begins with, after which
    ///   the window may still open. Nil if there was none to do.
    @discardableResult
    func menuRowChosen(_ click: StemsMenuClick, showWindow: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        switch (click, menuSnapshot) {
        case (.off, .on):
            chooseOff(in: .window)
            if step?.place == .window { showWindow() }
        case (.on, .off):
            chooseOn(in: .window)
            if step?.place == .window { showWindow() }
        case (.tryAgain, .on(.failed(let problem, _), _)) where problem != .downloadNotAvailable:
            guard let reading = tryDownloadAgain(in: .window) else {
                // Either it downloads already, or the window asks already.
                showTerms(with: showWindow)
                return nil
            }
            return Task {
                await reading.value
                showTerms(with: showWindow)
            }
        case (.off, _), (.on, _), (.tryAgain, _):
            break
        }
        return nil
    }

    /// Not for an open Off question, which Try Again leaves where it is.
    private func showTerms(with showWindow: @MainActor () -> Void) {
        guard let step, step.place == .window, case .terms = step.kind else { return }
        showWindow()
    }
}

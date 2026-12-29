//
//  StemsAnnouncement.swift
//  HomeRec
//
//  What VoiceOver says about Stems by itself, whether or not a window is open:
//  how a setup ended, what Off would cost, and where the terms are once the
//  browser has closed Settings over them.
//
//  `due(from:to:)` decides what is news by comparing two moments, and
//  `StemsStatusModel` asks it after every change. One status model serves the
//  whole app, so nothing is said once for each place that shows it.
//
//  "Stems saved" isn't among these. The surface on screen says that one, and
//  with none on screen nobody does (`StemsSavedAnnouncer`).
//

import Accessibility
import Foundation

nonisolated enum StemsAnnouncement: Equatable, Sendable {
    case setupFailed(StemsModelProblem)
    case setupFinished
    /// Off would take the stems of this many recordings, and asks first.
    case offQuestion(count: Int)
    case termsWaitInSettings

    var words: String {
        switch self {
        case .setupFailed(.download): StemsCopy.announcedDownloadFailed
        case .setupFailed(.noConnection): StemsCopy.announcedNoConnection
        case .setupFailed(.notEnoughSpace): StemsCopy.announcedNotEnoughSpace
        case .setupFailed(.downloadNotAvailable): StemsCopy.announcedDownloadNotAvailable
        case .setupFinished: StemsCopy.announcedSetupFinished
        case .offQuestion(let count): StemsCopy.announcedOffQuestion(count)
        case .termsWaitInSettings: StemsCopy.announcedTermsWaiting
        }
    }
}

// MARK: - What is news

nonisolated extension StemsAnnouncement {
    /// Everything that an announcement can depend on.
    struct Moment: Equatable, Sendable {
        var settings = StemsSettingsStatus.hidden
        /// The user pressed Download or Try again since launch, and how that
        /// ended hasn't been told. A warm-up looks just like a setup in
        /// `settings`, and so does a failure from before this launch.
        var awaitsSetup = false
        var step: StemsStep?
        var unfinishedCount = 0
        /// The browser that shows the terms took Settings off the screen.
        var hasBrowserClosedSettings = false

        /// Whether the setup is still to end. Nothing more comes of one that has
        /// ended, or that Off stopped.
        var isSetupGoingOn: Bool {
            guard awaitsSetup else { return false }
            switch settings {
            case .on(.waitingForRecording), .on(.downloading), .on(.settingUp), .notKnownYet: return true
            case .on(.ready), .on(.failed), .off, .hidden: return false
            }
        }

        /// Whether the terms wait in a Settings that isn't on screen.
        var areTermsWaiting: Bool {
            guard hasBrowserClosedSettings, let step, step.place == .settings, case .terms = step.kind else { return false }
            return true
        }
    }

    /// What to say now that `old` has become `new`.
    static func due(from old: Moment, to new: Moment) -> [StemsAnnouncement] {
        var news: [StemsAnnouncement] = []
        if new.awaitsSetup {
            switch new.settings {
            case .on(.ready): news.append(.setupFinished)
            case .on(.failed(let problem)): news.append(.setupFailed(problem))
            case .on(.waitingForRecording), .on(.downloading), .on(.settingUp), .notKnownYet, .off, .hidden: break
            }
        }
        if new.step?.kind == .offQuestion, old.step?.kind != .offQuestion {
            news.append(.offQuestion(count: new.unfinishedCount))
        }
        if new.areTermsWaiting, !old.areTermsWaiting { news.append(.termsWaitInSettings) }
        return news
    }
}

// MARK: - Saying it

extension StemsAnnouncement {
    /// Has VoiceOver say `words`, with Home Rec in front or not.
    ///
    /// Not to be cut short: with most of these another app comes forward, or the
    /// keyboard moves to a button, and VoiceOver reads that out as well.
    ///
    /// Silent in a test host, which has no user to say it to.
    @MainActor
    static func say(_ words: String, in context: LaunchContext = .current,
                    post: (AttributedString) -> Void = { AccessibilityNotification.Announcement($0).post() }) {
        guard context == .app else { return }
        var words = AttributedString(words)
        words.accessibilitySpeechAnnouncementPriority = .high
        post(words)
    }
}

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
//  How a setup ended waits until no recording's file is open: capture would
//  record VoiceOver. What the user has just asked for doesn't wait.
//
//  How a split ended isn't among these: "Stems saved", "Stems failed" and "No
//  space for stems". The surface on screen says that, and with none on screen,
//  or with a recording's file open, nobody does (`StemsEndAnnouncer`).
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
        case .setupFailed(.notWorking): StemsCopy.announcedNotWorking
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
        /// A recording's file is open, or the app is quitting. Capture leaves out
        /// only what Home Rec plays, so VoiceOver would be heard in the file.
        /// What the user asked for this moment, the two below, is said all the
        /// same.
        var isSetupNewsHeld = false
        var step: StemsStep?
        var unfinishedCount = 0
        /// How often Off was chosen and had to ask. Choosing it again is asking
        /// to hear the question again, in the same place or the other one.
        var timesOffAsked = 0
        /// How often another app took Settings off the screen after the terms
        /// were opened from it.
        var timesTermsHidden = 0

        /// Whether how the setup ended is still to be told after this moment. Off
        /// leaves nothing to tell, and one that has ended is told at once,
        /// unless that has to wait. What is told then is how things are by then.
        var isSetupStillToTell: Bool {
            guard awaitsSetup else { return false }
            switch settings {
            case .on(.waitingForRecording), .on(.downloading), .on(.settingUp), .notKnownYet: return true
            case .on(.ready), .on(.failed): return isSetupNewsHeld
            case .off, .hidden: return false
            }
        }

        fileprivate var areTermsAskedInSettings: Bool {
            guard let step, step.place == .settings, case .terms = step.kind else { return false }
            return true
        }
    }

    /// What to say now that `old` has become `new`.
    static func due(from old: Moment, to new: Moment) -> [StemsAnnouncement] {
        var news: [StemsAnnouncement] = []
        if new.awaitsSetup, !new.isSetupNewsHeld {
            switch new.settings {
            case .on(.ready): news.append(.setupFinished)
            case .on(.failed(let problem)): news.append(.setupFailed(problem))
            case .on(.waitingForRecording), .on(.downloading), .on(.settingUp), .notKnownYet, .off, .hidden: break
            }
        }
        if new.timesOffAsked != old.timesOffAsked, new.step?.kind == .offQuestion {
            news.append(.offQuestion(count: new.unfinishedCount))
        }
        if new.timesTermsHidden != old.timesTermsHidden, new.areTermsAskedInSettings { news.append(.termsWaitInSettings) }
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
    static func say(_ words: String) {
        let voice = Voice.current
        guard voice.context == .app else { return }
        var words = AttributedString(words)
        words.accessibilitySpeechAnnouncementPriority = .high
        voice.post(words)
    }

    /// The way to VoiceOver. Only a test puts another in its place, for the
    /// length of one call.
    struct Voice: Sendable {
        @TaskLocal static var current = Voice()

        var context = LaunchContext.current
        var post: @MainActor @Sendable (AttributedString) -> Void = { AccessibilityNotification.Announcement($0).post() }
    }
}

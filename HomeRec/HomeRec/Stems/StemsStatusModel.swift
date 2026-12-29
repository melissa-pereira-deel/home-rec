//
//  StemsStatusModel.swift
//  HomeRec
//
//  What the stems surfaces show, and what their controls do. The section with
//  the controls reads `settings(in:)` for the place it is in, the line under a
//  recording reads `recording`, and neither reads the manager or the queue.
//
//  The model manager and the job queue know far more than is on screen, and
//  report it several times a second while they work. This turns it into two
//  small values, by two pure functions, and changes one only when what it says
//  has changed.
//
//  `@Observable`, and not an `ObservableObject` like the recorder: a view then
//  follows only the properties its body reads. The recording UI passes this
//  object down without reading it, so stems at work never redraw it, and a
//  percent on the line doesn't redraw Settings.
//
//  Nothing here touches a file, a volume or the recorder's work. While a take
//  is recorded no stems are made. Only a download already under way goes on.
//

import AppKit
import Combine
import Foundation
import Observation

// MARK: - Settings

/// The Settings section.
nonisolated enum StemsSettingsStatus: Equatable, Sendable {
    /// No section, and no gap where it would be: this Mac can't split stems, or
    /// it has not said yet, or there is no model to offer.
    case hidden
    /// Whether a model is installed, or with Stems on which recordings wait for
    /// it, can't be told yet, normally because another running copy of the app
    /// has the stems folder. Neither chip is lit.
    case notKnownYet
    case off
    /// On was clicked, and there is a model to download first. Off is still lit.
    case consent(StemsConsent)
    case on(StemsModelProgress)

    /// The lit chip: On, Off, or neither.
    var isOn: Bool? {
        switch self {
        case .hidden, .notKnownYet: nil
        case .off, .consent: false
        case .on: true
        }
    }

    /// The status under the chips.
    var text: String? {
        guard case .on(let progress) = self else { return nil }
        switch progress {
        case .ready: return nil
        case .downloading(let percent): return StemsCopy.downloading(percent)
        case .waitingForRecording: return StemsCopy.downloadsAfterRecording
        case .settingUp: return StemsCopy.settingUp
        case .failed(.download): return StemsCopy.downloadFailed
        case .failed(.noConnection): return StemsCopy.noConnection
        case .failed(.notEnoughSpace): return StemsCopy.notEnoughSpace
        case .failed(.downloadNotAvailable): return StemsCopy.downloadNotAvailable
        }
    }

    /// VoiceOver's value for the section, whose label is `StemsCopy.spokenLabel`.
    var spokenValue: String? {
        switch self {
        case .hidden, .notKnownYet: nil
        case .off: StemsCopy.off
        case .consent(let consent): consent.spokenValue
        case .on(.ready): StemsCopy.on
        case .on(.downloading(let percent)): StemsCopy.spokenDownloading(percent)
        case .on(.waitingForRecording): StemsCopy.downloadsAfterRecording
        case .on(.settingUp): StemsCopy.spokenSettingUp
        case .on(.failed(.download)): StemsCopy.spokenDownloadFailed
        case .on(.failed(.noConnection)): StemsCopy.spokenNoConnection
        case .on(.failed(.notEnoughSpace)): StemsCopy.spokenNotEnoughSpace
        case .on(.failed(.downloadNotAvailable)): StemsCopy.downloadNotAvailable
        }
    }

    /// Setting up has no ✕: it takes seconds, and Off stops it.
    var offersCancel: Bool {
        switch self {
        case .on(.waitingForRecording), .on(.downloading): true
        case .on(.ready), .on(.settingUp), .on(.failed), .hidden, .notKnownYet, .off, .consent: false
        }
    }

    var offersTryAgain: Bool {
        if case .on(.failed) = self { return true }
        return false
    }
}

/// How far the model is, with Stems on.
nonisolated enum StemsModelProgress: Equatable, Sendable {
    case ready
    /// The download starts once the recording that is open has been saved.
    case waitingForRecording
    case downloading(StemsPercent)
    case settingUp
    case failed(StemsModelProblem)
}

nonisolated enum StemsModelProblem: Equatable, Sendable {
    /// Anything Try again may help with, a damaged archive included.
    case download
    case noConnection
    case notEnoughSpace
    /// The host no longer has the file.
    case downloadNotAvailable
}

/// What the user is asked to agree to before the first download.
nonisolated struct StemsConsent: Equatable, Sendable {
    let explanation = StemsCopy.consent
    /// The model's own sentence. Its link is `StemsCopy.readTheTerms`.
    let terms: String
    let downloadTitle: String
    let spokenDownloadTitle: String
    let spokenValue: String

    init(_ entry: ModelEntry) {
        terms = entry.licence.statement
        downloadTitle = StemsCopy.download(bytes: entry.archiveBytes)
        spokenDownloadTitle = StemsCopy.spokenDownload(bytes: entry.archiveBytes)
        spokenValue = StemsCopy.spokenDownloadAvailable(bytes: entry.archiveBytes)
    }
}

nonisolated extension StemsSettingsStatus {
    /// Everything the section depends on.
    struct Facts: Equatable, Sendable {
        /// False too while this Mac has not been asked.
        var canSplitStems: Bool
        /// Nil until the store has been read, and with Stems on the queue too.
        var model: ModelInstallState?
        var isWanted: Bool
        var isDownloadOffered: Bool
        /// The model being asked about, while consent is open.
        var asking: ModelEntry?
    }

    init(_ facts: Facts) {
        guard facts.canSplitStems else { self = .hidden; return }
        guard let model = facts.model else { self = .notKnownYet; return }
        switch model {
        case .unavailable:
            self = .hidden
        case .notInstalled:
            // Off, whatever is wanted: On over a missing model would promise
            // stems that never come.
            self = facts.asking.map { .consent(StemsConsent($0)) } ?? .off
        case .waitingForRecording:
            self = facts.isWanted ? .on(.waitingForRecording) : .off
        case .downloading(let received, let total):
            self = facts.isWanted ? .on(.downloading(StemsPercent(received: received, total: total))) : .off
        case .preparing:
            self = facts.isWanted ? .on(.settingUp) : .off
        case .installed:
            self = facts.isWanted ? .on(.ready) : .off
        case .failed(let failure):
            if let asking = facts.asking {
                self = .consent(StemsConsent(asking))
            } else if facts.isWanted {
                self = .on(.failed(StemsModelProblem(failure)))
            } else {
                self = facts.isDownloadOffered ? .off : .hidden
            }
        }
    }
}

nonisolated extension StemsModelProblem {
    init(_ failure: ModelInstallFailure) {
        switch failure {
        case .offline: self = .noConnection
        case .noSpace: self = .notEnoughSpace
        case .downloadNotAvailable: self = .downloadNotAvailable
        case .integrity, .other: self = .download
        }
    }
}

// MARK: - The last recording

/// The recording shown under the Record button, as far as stems go.
nonisolated enum StemsRecordingStatus: Equatable, Sendable {
    case nothing
    case line(StemsLine)
    /// Finished. No line; Show in Finder selects this folder too. It is where
    /// the stems were put, which the recording's name alone doesn't tell.
    case saved(folder: URL)
}

/// The line under Show in Finder. It always offers a ✕.
nonisolated enum StemsLine: Equatable, Sendable {
    case waiting(for: StemsWait)
    case making(StemsPercent)
    case paused(StemsLinePause)
    case failed
    case noSpace(requiredBytes: Int64)

    var text: String {
        switch self {
        case .waiting: StemsCopy.waiting
        case .making(let percent): StemsCopy.making(percent)
        case .paused(.battery): StemsCopy.pausedOnBattery
        case .paused(.lowPowerMode): StemsCopy.pausedInLowPowerMode
        case .paused(.busyOrHot): StemsCopy.paused
        case .failed: StemsCopy.failed
        case .noSpace: StemsCopy.noSpace
        }
    }

    var tooltip: String? {
        switch self {
        case .waiting(for: .setup): StemsCopy.waitingForSetupTooltip
        case .waiting(for: .anotherRecording): StemsCopy.waitingTooltip
        case .waiting(for: .itsTurn), .making, .failed: nil
        case .paused(.battery): StemsCopy.pausedOnBatteryTooltip
        case .paused(.lowPowerMode): StemsCopy.pausedInLowPowerModeTooltip
        case .paused(.busyOrHot): StemsCopy.pausedTooltip
        case .noSpace(let bytes): StemsCopy.noSpaceTooltip(requiredBytes: bytes)
        }
    }

    /// VoiceOver's value for the line, whose label is `StemsCopy.spokenLabel`.
    var spokenValue: String {
        switch self {
        case .waiting: StemsCopy.spokenWaiting
        case .making(let percent): StemsCopy.spokenPercent(percent)
        case .paused(.battery): StemsCopy.spokenPausedOnBattery
        case .paused(.lowPowerMode): StemsCopy.spokenPausedInLowPowerMode
        case .paused(.busyOrHot): StemsCopy.spokenPaused
        case .failed: StemsCopy.spokenFailed
        case .noSpace: StemsCopy.spokenNotEnoughSpace
        }
    }

    var offersTryAgain: Bool {
        switch self {
        case .failed, .noSpace: true
        case .waiting, .making, .paused: false
        }
    }
}

/// What a recording that says "waiting" is waiting for.
nonisolated enum StemsWait: Equatable, Sendable {
    /// The model isn't ready, or its setup failed.
    case setup
    case anotherRecording
    /// Nothing: it is next, and about to start.
    case itsTurn

    /// The model first: until it is ready, no recording is being split that
    /// this one could be behind.
    init(model: ModelInstallState, isBehindAnother: Bool) {
        self = model.isSetupUnfinished ? .setup : isBehindAnother ? .anotherRecording : .itsTurn
    }
}

/// Why the line says paused. Only what the user can end has a name.
nonisolated enum StemsLinePause: Equatable, Sendable {
    case battery, lowPowerMode, busyOrHot
}

nonisolated extension StemsRecordingStatus {
    /// - Parameters:
    ///   - job: the queue's status for the recording on show, and no other.
    ///   - wait: what it waits for, if it is waiting. The setup comes before a
    ///     pause, whose end would start nothing yet.
    init(job: StemJobStatus, waitingFor wait: StemsWait, canSplitStems: Bool) {
        guard canSplitStems else { self = .nothing; return }
        switch job {
        case .none: self = .nothing
        case .queued: self = .line(.waiting(for: wait))
        case .running(let fraction): self = .line(.making(StemsPercent(fraction: fraction)))
        // Record is on screen then, and nothing else should be.
        case .paused(.recording): self = .nothing
        case .paused where wait == .setup: self = .line(.waiting(for: .setup))
        case .paused(.battery): self = .line(.paused(.battery))
        case .paused(.lowPowerMode): self = .line(.paused(.lowPowerMode))
        case .paused(.sleep), .paused(.thermal), .paused(.memoryPressure): self = .line(.paused(.busyOrHot))
        case .failed(.engine), .failed(.writeFailed): self = .line(.failed)
        case .failed(.insufficientSpace(let bytes)): self = .line(.noSpace(requiredBytes: bytes))
        case .done(let folder): self = .saved(folder: folder)
        }
    }
}

// MARK: - The question

/// A place that shows the stems controls, and can ask a question in them.
nonisolated enum StemsPlace: CaseIterable, Sendable {
    /// The popover behind the main window's gear.
    case settings
    /// The small window that the menu opens.
    case window
}

/// What the controls are asking, and where.
///
/// The question and its place are one value, so that two places can never ask
/// at once. A place that isn't asking shows the state under the question.
nonisolated struct StemsStep: Equatable, Sendable {
    nonisolated enum Kind: Equatable, Sendable {
        /// Whether to agree to this model's terms and download it: what is
        /// agreed to is what is downloaded.
        case terms(ModelEntry)
        /// Whether to turn Stems off although recordings are waiting for it.
        /// How many is `StemsStatusModel.unfinishedCount`, which goes on
        /// changing while this is asked.
        case offQuestion

        /// Whether there is still something to ask, with the model like this
        /// and this many recordings waiting for it. A nil model is "not known
        /// yet".
        func hasReason(with model: ModelInstallState?, unfinishedJobs: Int) -> Bool {
            switch self {
            case .terms:
                switch model {
                case .notInstalled, .failed: true
                case .unavailable, .waitingForRecording, .downloading, .preparing, .installed, nil: false
                }
            case .offQuestion: unfinishedJobs > 0
            }
        }
    }

    let place: StemsPlace
    let kind: Kind
    /// The terms were opened from Settings. The browser that shows them comes
    /// forward, and Settings closes by itself: that close is no answer.
    fileprivate(set) var outlivesNextClose = false
}

// MARK: - The model

/// One for the whole app, made by `StemsComponents` and shared by the window
/// and the menu-bar popover. Where stems don't exist there is none.
@MainActor
@Observable
final class StemsStatusModel {

    /// The user's choice, kept by whoever owns the preference.
    struct Preference {
        /// Whether Stems should be on, with or without a model to do it.
        var isOn: @MainActor () -> Bool
        /// Stores the choice and applies it.
        var set: @MainActor (Bool) -> Void
    }

    /// The same for every place. While a question is open it is the state under
    /// it; `settings(in:)` is what a place shows.
    private(set) var settings = StemsSettingsStatus.hidden
    /// The open question, if there is one. Set only here: a place opens one with
    /// `chooseOn(in:)`, `tryDownloadAgain(in:)` or `chooseOff(in:)`, and ends it
    /// with an answer, `dismissStep(in:)` or by closing, `placeDidClose(_:)`.
    private(set) var step: StemsStep?
    /// How many recordings Off would take the stems of: what the Off question
    /// says. The one being recorded isn't among them.
    private(set) var unfinishedCount = 0
    private(set) var recording = StemsRecordingStatus.nothing
    /// Goes up when the stems of the recording on show are finished, while this
    /// app watched. The moment to call `claimSavedAnnouncement()`.
    private(set) var savedCount = 0

    /// The line under Show in Finder, when there is one.
    var line: StemsLine? {
        if case .line(let line) = recording { return line }
        return nil
    }

    /// What Show in Finder selects beside the recording, when there is one. It
    /// may have been moved or deleted since.
    var savedFolder: URL? {
        if case .saved(let folder) = recording { return folder }
        return nil
    }

    @ObservationIgnored private let models: ModelManager
    @ObservationIgnored private let queue: StemJobQueue
    @ObservationIgnored private let preference: Preference
    @ObservationIgnored private let canSplitStems: @MainActor () -> Bool
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void

    /// The recording on show.
    @ObservationIgnored private var take: URL?
    /// Where Try again was pressed last, while the disk is read to learn whether
    /// the terms have to be asked. Nil once that place has closed or the user
    /// has settled it some other way: the answer then opens nothing.
    @ObservationIgnored private var placeAwaitingAnswer: StemsPlace? {
        didSet { if placeAwaitingAnswer == nil { whenAsked = nil } }
    }
    /// What that press wants done once its terms are asked. Let go of with it.
    @ObservationIgnored private var whenAsked: (@MainActor () -> Void)?
    /// The model the user agreed to since launch. Try again asks no second time
    /// for it, and never starts any other without asking.
    @ObservationIgnored private var agreedTo: ModelEntry?
    /// The job of the recording on show was last seen waiting or running.
    @ObservationIgnored private var isUnderWay = false
    @ObservationIgnored private var isSavedUnclaimed = false
    @ObservationIgnored private var isActing = false
    @ObservationIgnored private var isRefreshScheduled = false
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []

    init(models: ModelManager, queue: StemJobQueue, preference: Preference,
         canSplitStems: @escaping @MainActor () -> Bool, openURL: @escaping @MainActor (URL) -> Void) {
        self.models = models
        self.queue = queue
        self.preference = preference
        self.canSplitStems = canSplitStems
        self.openURL = openURL
    }

    /// Starts following the two objects and the recording on show.
    func follow(lastRecording: some Publisher<URL?, Never>) {
        guard subscriptions.isEmpty else { return }
        // Its value is set by the time it is delivered.
        models.statePublisher.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }.store(in: &subscriptions)
        queue.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }.store(in: &subscriptions)
        // In the same turn, so that one recording's stems are never shown under
        // another's name. The publisher speaks before its property changes,
        // which is why the value is taken from it.
        lastRecording.sink { [weak self] url in
            MainActor.assumeIsolated { self?.show(url) }
        }.store(in: &subscriptions)
    }

    // MARK: Following

    private func show(_ url: URL?) {
        if url != take {
            take = url
            isUnderWay = false
            isSavedUnclaimed = false
        }
        refresh()
    }

    /// The queue announces a change before making it, and several may come in
    /// one turn: it is read once, after the turn.
    private func scheduleRefresh() {
        guard !isRefreshScheduled else { return }
        isRefreshScheduled = true
        Task { [weak self] in
            self?.isRefreshScheduled = false
            self?.refresh()
        }
    }

    /// Reads everything again and publishes what is different. For a change
    /// that neither object announces: this Mac's answer, or the preference.
    func refresh() {
        // An action's own steps pass through states that nobody should see.
        guard !isActing else { return }
        refreshSettings()
        refreshRecording()
    }

    private func refreshSettings() {
        let isWanted = preference.isOn()
        // While Stems is on, not before the queue has read its jobs either: Off
        // would drop them without a word. Only the file: looking at the takes
        // themselves can take for ever.
        let state = models.isStateKnown && (!isWanted || queue.hasReadFile) ? models.state : nil
        let count = queue.unfinishedJobs.count
        if count != unfinishedCount { unfinishedCount = count }
        // Nothing left to ask, and the question must not come back later.
        if let step, !step.kind.hasReason(with: state, unfinishedJobs: unfinishedCount) { self.step = nil }
        let new = StemsSettingsStatus(.init(
            canSplitStems: canSplitStems(),
            model: state,
            isWanted: isWanted,
            isDownloadOffered: models.offeredEntry != nil
        ))
        if new != settings { settings = new }
    }

    private func refreshRecording() {
        let job = take.map(queue.status) ?? .none
        let wait = StemsWait(model: models.state, isBehindAnother: isTakeBehindAnother)
        let new = StemsRecordingStatus(job: job, waitingFor: wait, canSplitStems: canSplitStems())
        if new != recording { recording = new }

        // Only stems seen being made are news. A finished job is remembered
        // for the next launch, which has nothing to announce.
        switch job {
        case .queued, .running, .paused:
            isUnderWay = true
        case .done where isUnderWay:
            isUnderWay = false
            isSavedUnclaimed = true
            savedCount += 1
        case .none, .failed, .done:
            isUnderWay = false
        }
    }

    private var isTakeBehindAnother: Bool {
        let next = queue.jobs.first { job in
            queue.currentAttempt.map { $0.jobID == job.id }
                ?? (job.phase == .queued && !queue.awayJobIDs.contains(job.id))
        }
        guard let take, let next else { return false }
        return next.takePath != StemPath.canonical(take)
    }

    /// Runs one user action, and shows its result before returning.
    private func act(_ body: () -> Void) {
        isActing = true
        body()
        isActing = false
        refresh()
    }

    // MARK: The question

    /// What the controls in `place` show: the terms if they are asked there,
    /// otherwise the state that every place shares.
    func settings(in place: StemsPlace) -> StemsSettingsStatus {
        guard let step, step.place == place, case .terms(let entry) = step.kind else { return settings }
        return .consent(StemsConsent(entry))
    }

    /// Asks in `place`, and no longer anywhere else: the last question asked
    /// wins, over one of the other kind too. Asking again where it is asked
    /// already changes nothing.
    private func ask(_ kind: StemsStep.Kind, in place: StemsPlace) {
        placeAwaitingAnswer = nil
        guard step?.place != place || step?.kind != kind else { return }
        step = StemsStep(place: place, kind: kind)
    }

    /// Not now, Keep on, or Escape: ends the question asked in `place`. Nothing
    /// is stored by it, and nothing stops.
    func dismissStep(in place: StemsPlace) {
        guard step?.place == place else { return }
        step = nil
    }

    /// `place` closed, in whatever way. Its question ends with it, unanswered,
    /// except the first time after the terms were opened from Settings; one
    /// asked elsewhere stays, and a download goes on.
    func placeDidClose(_ place: StemsPlace) {
        if placeAwaitingAnswer == place { placeAwaitingAnswer = nil }
        guard let step, step.place == place else { return }
        if step.outlivesNextClose {
            self.step?.outlivesNextClose = false
        } else {
            self.step = nil
        }
    }

    // MARK: Settings actions

    /// The On chip in `place`. With a model on this Mac Stems is on at once, for
    /// new recordings; without one this only asks for the terms there.
    func chooseOn(in place: StemsPlace) {
        guard settings == .off else { return }
        act {
            if models.isModelInstalled {
                preference.set(true)
            } else if let entry = models.offeredEntry {
                ask(.terms(entry), in: place)
            }
        }
    }

    /// The Off chip in `place`. Turns Stems off at once if no recording loses
    /// its stems by it, and otherwise asks there first.
    ///
    /// Nothing before it is known what is on and what is waiting. Nor where Off
    /// is in force already, unless that place is asking for the terms, or about
    /// to: a click in one place must not end the other's question.
    func chooseOff(in place: StemsPlace) {
        guard let isOn = settings.isOn else { return }
        guard isOn || step?.place == place || placeAwaitingAnswer == place else { return }
        act {
            // The queue is asked, not `unfinishedCount`, which is a turn behind.
            if isOn, !queue.unfinishedJobs.isEmpty {
                ask(.offQuestion, in: place)
            } else {
                turnOff()
            }
        }
    }

    /// Turn off, under the Off question.
    func confirmOff() {
        guard step?.kind == .offQuestion else { return }
        act { turnOff() }
    }

    /// Ends the question, stops a download, the wait for one or the setting up,
    /// and drops every unfinished job. The model and finished stems stay.
    private func turnOff() {
        placeAwaitingAnswer = nil
        step = nil
        // First, so that the queue is cleared because of the user's choice and
        // not because the cancelled model went away.
        preference.set(false)
        // With a model installed, what may be in progress is its warm-up, which
        // the preference has just dealt with.
        if !models.isModelInstalled { models.cancel() }
    }

    /// The Download button under the terms, for exactly the model they are of.
    /// Stems is on from here, through the download, the setting up and any
    /// failure.
    func confirmDownload() {
        guard case .terms(let entry) = step?.kind else { return }
        act { startDownload(of: entry) }
    }

    /// The ✕ beside the download, or the wait for one, in `place`. The same as
    /// Off: nothing would be on.
    func cancelDownload(in place: StemsPlace) {
        guard settings.offersCancel else { return }
        chooseOff(in: place)
    }

    /// Try again after a failed download, pressed in `place`.
    ///
    /// Without asking for a model agreed to since launch. A failure left from
    /// before that may only be a store that could not be read, so that is read
    /// again first. If a download is what it takes, the terms are asked in the
    /// last place that Try again was pressed in, unless that place closed
    /// meanwhile: they would be there, unasked for, the next time.
    ///
    /// Where the terms are asked already they stay, and a press elsewhere that
    /// still waits for its answer doesn't take them away: this one came later.
    ///
    /// - Parameter whenAsked: called as the terms are asked because of this
    ///   press, by whichever reading, or at once if `place` asks them already.
    ///   Not for a question that anything else opened, which may be the one on
    ///   show when a slow reading ends.
    /// - Returns: that reading, or nil if there was none to do.
    @discardableResult
    func tryDownloadAgain(in place: StemsPlace, whenAsked: @escaping @MainActor () -> Void = {}) -> Task<Void, Never>? {
        guard settings.offersTryAgain else { return nil }
        if let step, step.place == place, case .terms = step.kind {
            placeAwaitingAnswer = nil
            whenAsked()
            return nil
        }
        if let agreedTo, agreedTo == models.offeredEntry {
            act { startDownload(of: agreedTo) }
            return nil
        }
        placeAwaitingAnswer = place
        self.whenAsked = whenAsked
        return Task {
            await models.refresh()
            // Any reading answers for the last press, and only once.
            guard let place = placeAwaitingAnswer else { return }
            let whenAsked = self.whenAsked
            placeAwaitingAnswer = nil
            guard let entry = models.offeredEntry else { return }
            let terms = StemsStep.Kind.terms(entry)
            guard terms.hasReason(with: models.state, unfinishedJobs: unfinishedCount) else { return }
            ask(terms, in: place)
            whenAsked?()
        }
    }

    /// The link under the terms, in the user's browser, and only to a web page
    /// that can't be tampered with on the way. The question stays open for the
    /// user to come back to.
    func openTerms() {
        guard let step, case .terms(let entry) = step.kind,
              entry.licence.url.scheme?.lowercased() == "https" else { return }
        // The window stays open behind the browser, and has no close to outlive.
        if step.place == .settings { self.step?.outlivesNextClose = true }
        openURL(entry.licence.url)
    }

    /// The preference is stored only once a download has begun, or waits for a
    /// recording to end: with no model and none on its way, On is taken back as
    /// soon as it is stored.
    private func startDownload(of entry: ModelEntry) {
        models.startDownload(entry)
        guard models.state.isOnItsWay else { return }
        placeAwaitingAnswer = nil
        // Not the Off question: a download is no answer to that one.
        if case .terms = step?.kind { step = nil }
        agreedTo = entry
        preference.set(true)
    }

    // MARK: The menu

    /// What the ••• menu shows if it opens now: the state that every place
    /// shares, whatever is being asked. Nil where nothing of Stems may show.
    var menuSnapshot: StemsMenuSnapshot? {
        StemsMenuSnapshot(
            settings,
            needsTerms: !models.isModelInstalled,
            // As in `chooseOff(in:)`: `unfinishedCount` is a turn behind.
            offAsks: !queue.unfinishedJobs.isEmpty,
            // As in `tryDownloadAgain(in:)`.
            tryAgainAsks: agreedTo == nil || agreedTo != models.offeredEntry
        )
    }

    // MARK: Line actions

    /// The ✕ on the line: this recording gets no stems. On a failure, takes the
    /// line away. No other recording is affected.
    func cancelStems() {
        guard let take else { return }
        act { queue.cancel(mix: take) }
    }

    /// Try again on the line. Only a job that failed is queued again.
    func tryStemsAgain() {
        guard let take else { return }
        act { queue.retry(mix: take) }
    }

    /// What VoiceOver should say now that the stems are finished: once for each
    /// `savedCount`, whichever surface asks first, and nil after that. Call it
    /// when `savedCount` changes, and only from a surface that is on screen.
    func claimSavedAnnouncement() -> String? {
        guard isSavedUnclaimed else { return nil }
        isSavedUnclaimed = false
        return StemsCopy.spokenSaved
    }
}

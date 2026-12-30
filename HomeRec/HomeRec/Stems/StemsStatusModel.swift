//
//  StemsStatusModel.swift
//  HomeRec
//
//  What the stems surfaces show, and what their controls do. The panel, in
//  Settings and in the window, reads `settings` and what `step` asks in its
//  place; the line under a recording reads `recording`; the strip about a model
//  that didn't download reads `strip`; the ••• menu reads `menuSnapshot` as it
//  opens. None of them reads the manager or the queue.
//  What VoiceOver says by itself is decided here too, from the same values
//  (`StemsAnnouncement`).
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
//  Nothing here touches a file, a volume or the recorder's work. During a
//  recording there is no line, no stems are made and no model is set up. The
//  menu's row and the small window go on working: a download already under way
//  continues, and one asked for then waits until the recording is saved. How a
//  setup ended is announced only after that too.
//

import AppKit
import Combine
import Foundation
import Observation

// MARK: - The panel

/// The state that the panel shows, the same in Settings and in the window.
nonisolated enum StemsSettingsStatus: Equatable, Sendable {
    /// No panel, and no gap where it would be: this Mac can't split stems, or
    /// it has not said yet, or there is no model to offer.
    case hidden
    /// Whether a model is installed, or with Stems on which recordings wait for
    /// it, can't be told yet, normally because another running copy of the app
    /// has the stems folder. There is no control then.
    case notKnownYet
    /// `StemsStatusModel.isModelHere` tells whether On needs a download.
    case off
    case on(StemsModelProgress)

    /// On, Off, or not known.
    var isOn: Bool? {
        switch self {
        case .hidden, .notKnownYet: nil
        case .off: false
        case .on: true
        }
    }

    /// The line under the label. Nil where it says something else: what Stems
    /// adds, or which model is in use.
    var text: String? {
        guard case .on(let progress) = self else { return nil }
        switch progress {
        case .ready: return nil
        case .downloading(let percent): return StemsCopy.downloading(percent)
        case .waitingForRecording: return StemsCopy.downloadsAfterRecording
        case .settingUp: return StemsCopy.settingUp
        case .failed(let problem): return problem.text
        }
    }

    /// What VoiceOver reads for `text`.
    var spokenValue: String? {
        guard case .on(let progress) = self else { return nil }
        return switch progress {
        case .ready: nil
        case .downloading(let percent): StemsCopy.spokenDownloading(percent)
        case .waitingForRecording: StemsCopy.downloadsAfterRecording
        case .settingUp: StemsCopy.spokenSettingUp
        case .failed(let problem): problem.spokenValue
        }
    }

    /// The line under `text`, where the user has something to do before a button
    /// can help, or there is none that would. Not a tooltip: that is there only
    /// for a pointer that rests on the words.
    var advice: String? {
        if case .on(.failed(let problem)) = self { return problem.advice }
        return nil
    }

    /// The switch's.
    var switchTooltip: String { isDownloading ? StemsCopy.stopsDownloadTooltip : StemsCopy.switchTooltip }

    /// The download goes on, or waits for a recording to end. Not the setting
    /// up after it.
    var isDownloading: Bool {
        switch self {
        case .on(.waitingForRecording), .on(.downloading): true
        case .on(.ready), .on(.settingUp), .on(.failed), .hidden, .notKnownYet, .off: false
        }
    }

    var isFailure: Bool {
        if case .on(.failed) = self { return true }
        return false
    }

    var offersTryAgain: Bool {
        if case .on(.failed(let problem)) = self { return problem.canBeTriedAgain }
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
    /// It didn't come, or what came was damaged.
    case download
    case noConnection
    /// With what the download needs free.
    case notEnoughSpace(requiredBytes: Int64)
    /// The host no longer has the file.
    case downloadNotAvailable
    /// The model is here, or was all there, and can't be used.
    case notWorking

    /// In the panel, under "Split new recordings into stems".
    var text: String {
        switch self {
        case .download: StemsCopy.downloadFailed
        case .notWorking: StemsCopy.notWorking
        case .noConnection: StemsCopy.noConnection
        case .notEnoughSpace: StemsCopy.notEnoughSpace
        case .downloadNotAvailable: StemsCopy.downloadNotAvailable
        }
    }

    /// What VoiceOver reads there, after "Stems".
    var spokenValue: String {
        switch self {
        case .download: StemsCopy.downloadFailed
        case .notWorking: StemsCopy.notWorking
        case .noConnection: StemsCopy.spokenNoConnection
        case .notEnoughSpace: StemsCopy.spokenNotEnoughSpace
        case .downloadNotAvailable: StemsCopy.downloadNotAvailable
        }
    }

    /// What the user has to do about it, or know to do it, beyond Try again.
    var advice: String? {
        switch self {
        case .download, .noConnection, .notWorking: nil
        case .notEnoughSpace(let bytes): StemsCopy.notEnoughSpaceAdvice(requiredBytes: bytes)
        case .downloadNotAvailable: StemsCopy.downloadNotAvailableAdvice
        }
    }

    /// Not a file that is gone: only an update can help then.
    var canBeTriedAgain: Bool { self != .downloadNotAvailable }
}

/// What the user is told about a model before agreeing to download it. All of
/// it comes from the entry.
nonisolated struct StemsConsent: Equatable, Sendable {
    let credit: String
    let facts: String
    /// The title of the link to the terms.
    let license: String
    let downloadTitle: String
    let spokenDownloadTitle: String

    init(_ entry: ModelEntry) {
        credit = StemsCopy.credit(model: entry.displayName, publisher: entry.publisher)
        facts = StemsCopy.runsHere(trainingData: entry.trainingData)
        license = StemsCopy.licenseLink(entry.licence.statement)
        downloadTitle = StemsCopy.download(bytes: entry.archiveBytes)
        spokenDownloadTitle = StemsCopy.spokenDownload(bytes: entry.archiveBytes)
    }
}

/// The model in use, as its receipt names it: the catalog may have moved on.
nonisolated struct StemsInstalledModel: Equatable, Sendable {
    let credit: String
    let termsURL: URL

    /// Nil for a receipt that doesn't have all of it: one from before the facts
    /// were kept, or of a developer's own archive. Nor for one whose terms are at
    /// an address that would not be opened: its link would do nothing.
    init?(_ receipt: ModelReceipt) {
        guard let name = receipt.displayName, !name.isEmpty,
              let publisher = receipt.publisher, !publisher.isEmpty,
              let termsURL = receipt.termsURL, ModelLicence.canOpen(termsURL) else { return nil }
        credit = StemsCopy.credit(model: name, publisher: publisher)
        self.termsURL = termsURL
    }
}

nonisolated extension StemsSettingsStatus {
    /// Everything the state depends on.
    struct Facts: Equatable, Sendable {
        /// False too while this Mac has not been asked.
        var canSplitStems: Bool
        /// Nil until the store has been read, and with Stems on the queue too.
        var model: ModelInstallState?
        var isWanted: Bool
        var isDownloadOffered: Bool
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
            self = .off
        case .waitingForRecording:
            self = facts.isWanted ? .on(.waitingForRecording) : .off
        case .downloading(let received, let total):
            self = facts.isWanted ? .on(.downloading(StemsPercent(received: received, total: total))) : .off
        case .preparing:
            self = facts.isWanted ? .on(.settingUp) : .off
        case .installed:
            self = facts.isWanted ? .on(.ready) : .off
        case .failed(let failure):
            if facts.isWanted {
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
        case .noSpace(let bytes): self = .notEnoughSpace(requiredBytes: bytes)
        case .downloadNotAvailable: self = .downloadNotAvailable
        case .notWorking: self = .notWorking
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

/// The line under Show in Finder: progress, a pause, or a failure of this
/// recording's own. It always offers a ✕. A recording that only waits has no
/// line, whatever it waits for: nothing is wrong and nothing is asked.
nonisolated enum StemsLine: Equatable, Sendable {
    case making(StemsPercent)
    case paused(StemsLinePause)
    case failed
    case noSpace(requiredBytes: Int64)

    var text: String {
        switch self {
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
        case .making, .failed: nil
        case .paused(.battery): StemsCopy.pausedOnBatteryTooltip
        case .paused(.lowPowerMode): StemsCopy.pausedInLowPowerModeTooltip
        case .paused(.busyOrHot): StemsCopy.pausedTooltip
        case .noSpace(let bytes): StemsCopy.noSpaceTooltip(requiredBytes: bytes)
        }
    }

    /// VoiceOver's value for the line, whose label is `StemsCopy.spokenLabel`.
    var spokenValue: String {
        switch self {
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
        case .making, .paused: false
        }
    }
}

/// Why the line says paused. Only what the user can end has a name.
nonisolated enum StemsLinePause: Equatable, Sendable {
    case battery, lowPowerMode, busyOrHot
}

nonisolated extension StemsRecordingStatus {
    /// - Parameters:
    ///   - job: the queue's status for the recording on show, and no other.
    ///   - model: until it is ready a pause isn't what holds the recording up,
    ///     and its end would start nothing. A split that failed with the model
    ///     waits for it too: the strip has the button that helps.
    init(job: StemJobStatus, model: ModelInstallState, canSplitStems: Bool) {
        guard canSplitStems else { self = .nothing; return }
        switch job {
        case .none, .queued: self = .nothing
        case .running(let fraction): self = .line(.making(StemsPercent(fraction: fraction)))
        // Record is on screen then, and nothing else should be.
        case .paused(.recording): self = .nothing
        case .paused where model.isSetupUnfinished: self = .nothing
        case .paused(.battery): self = .line(.paused(.battery))
        case .paused(.lowPowerMode): self = .line(.paused(.lowPowerMode))
        case .paused(.sleep), .paused(.thermal), .paused(.memoryPressure): self = .line(.paused(.busyOrHot))
        case .failed(.engine) where model.hasFailed: self = .nothing
        case .failed(.engine), .failed(.writeFailed): self = .line(.failed)
        case .failed(.insufficientSpace(let bytes)): self = .line(.noSpace(requiredBytes: bytes))
        case .done(let folder): self = .saved(folder: folder)
        }
    }

    /// What VoiceOver says as a split ends like this: for a failure the words
    /// of the line itself.
    var endWords: String? {
        switch self {
        case .saved: StemsCopy.spokenSaved
        case .line(let line): line.text
        case .nothing: nil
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
    /// it.
    private(set) var settings = StemsSettingsStatus.hidden
    /// Whether On needs no download. Off is a switch then, and a button to set
    /// Stems up otherwise.
    private(set) var isModelHere = false
    /// What the panel says of the model that is ready, if its receipt tells.
    private(set) var installedModel: StemsInstalledModel?
    /// The open question, if there is one. Set only here: a place opens one with
    /// `chooseOn(in:)`, `tryDownloadAgain(in:)` or `chooseOff(in:)`, and ends it
    /// with an answer, `dismissStep(in:)` or by closing, `placeDidClose(_:)`.
    private(set) var step: StemsStep?
    /// How many recordings Off would take the stems of: what the Off question
    /// says. The one being recorded isn't among them.
    private(set) var unfinishedCount = 0
    private(set) var recording = StemsRecordingStatus.nothing
    /// What the strip at the bottom of the window and the popover says, if there
    /// is one: whether a surface has room for it is for the surface.
    private(set) var strip: StemsModelStrip?
    /// Goes up when the stems of the recording on show are finished, or have
    /// failed, while this app watched. The moment to call
    /// `claimEndAnnouncement()`.
    private(set) var endCount = 0

    /// Whether the menu-bar popover is open, once it has opened all the way. Its
    /// views learn it here: they are kept while it is closed, and SwiftUI doesn't
    /// promise to tell them. See `follow(_:)`.
    private(set) var isPopoverOpen = false

    /// The line under Show in Finder, when there is one. A surface that shows the
    /// strip leaves it out.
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

    /// Opens the small window or brings it forward, for the terms that Try again
    /// on the strip may have to ask. Set by whoever has the window.
    @ObservationIgnored var showWindow: @MainActor () -> Void = {}

    /// Runs the updater's own check, for a model that only an update can bring.
    /// Set by whoever has the updater, with whether it can be asked now.
    @ObservationIgnored var checkForUpdates: @MainActor () -> Void = {}
    @ObservationIgnored var canCheckForUpdates: @MainActor () -> Bool = { false }

    /// In seconds, on the strip.
    private static let shortestTry: TimeInterval = 0.6

    @ObservationIgnored private let models: ModelManager
    @ObservationIgnored private let queue: StemJobQueue
    @ObservationIgnored private let preference: Preference
    @ObservationIgnored private let canSplitStems: @MainActor () -> Bool
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void
    @ObservationIgnored private let isAppActive: @MainActor () -> Bool
    @ObservationIgnored private let announce: @MainActor (String) -> Void
    /// Also what the popover waits by.
    @ObservationIgnored let clock: any PollClock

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
    /// The wait that keeps a failure off the strip, while there is one.
    @ObservationIgnored private var failureWait: Task<Void, Never>?
    /// These three as in `StemsAnnouncement.Moment`.
    @ObservationIgnored private var awaitsSetup = false
    @ObservationIgnored private var timesOffAsked = 0
    @ObservationIgnored private var timesTermsHidden = 0
    /// The gate's last value, and what announcing goes by. See `bind`.
    @ObservationIgnored private var isRecordingGateOpen = false
    @ObservationIgnored private var isRecordingFileOpen = true
    @ObservationIgnored private var isQuitting: @MainActor () -> Bool = { false }
    @ObservationIgnored private var recordingGateCancellable: AnyCancellable?
    @ObservationIgnored private var popoverCancellable: AnyCancellable?
    /// How things were when it was last decided whether to announce something.
    @ObservationIgnored private var lastMoment = StemsAnnouncement.Moment()
    /// The job of the recording on show was last seen waiting or running.
    @ObservationIgnored private var isUnderWay = false
    /// How its split ended, for VoiceOver, until a surface has said it.
    @ObservationIgnored private var unclaimedWords: String?
    @ObservationIgnored private var isActing = false
    @ObservationIgnored private var isRefreshScheduled = false
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []

    init(models: ModelManager, queue: StemJobQueue, preference: Preference,
         canSplitStems: @escaping @MainActor () -> Bool, openURL: @escaping @MainActor (URL) -> Void,
         isAppActive: @escaping @MainActor () -> Bool, announce: @escaping @MainActor (String) -> Void,
         clock: any PollClock = SystemPollClock()) {
        self.models = models
        self.queue = queue
        self.preference = preference
        self.canSplitStems = canSplitStems
        self.openURL = openURL
        self.isAppActive = isAppActive
        self.announce = announce
        self.clock = clock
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

    /// Keeps how a setup ended to itself while a recording's file is open:
    /// VoiceOver would be heard in it. Pass
    /// `RecorderViewModel.allowsProcessTerminationPublisher` as it is, with no
    /// `receive(on:)`, which would let something be said after a take had
    /// begun. Until the first value a file counts as open.
    ///
    /// A gate that closes holds everything from that moment. One that opens
    /// lets go a turn later, if it is still open then: the recorder is not done
    /// with its own turn, and what else it changes there has `refresh()` look
    /// for news.
    ///
    /// - Parameter isQuitting: a recording that Quit closes opens the gate too,
    ///   and nothing is said then.
    func bind(recordingGate: AnyPublisher<Bool, Never>, isQuitting: @escaping @MainActor () -> Bool) {
        self.isQuitting = isQuitting
        recordingGateCancellable = recordingGate.sink { [weak self] isOpen in
            MainActor.assumeIsolated {
                self?.isRecordingGateOpen = isOpen
                guard isOpen else {
                    self?.isRecordingFileOpen = true
                    return
                }
                Task { [weak self] in
                    guard let self, isRecordingGateOpen else { return }
                    isRecordingFileOpen = false
                    announceNews()
                }
            }
        }
    }

    /// Follows the popover that the menu bar's icon opens.
    ///
    /// By what AppKit posts, which it does on the main thread and in the same
    /// turn. Not as the popover begins to open: its views are laid out then, with
    /// what changed while nobody saw them, and that is to be there at once.
    func follow(_ popover: NSPopover) {
        isPopoverOpen = popover.isShown
        let center = NotificationCenter.default
        popoverCancellable = center.publisher(for: NSPopover.didShowNotification, object: popover)
            .merge(with: center.publisher(for: NSPopover.didCloseNotification, object: popover))
            .sink { [weak self] notification in
                let isOpen = notification.name == NSPopover.didShowNotification
                MainActor.assumeIsolated { self?.isPopoverOpen = isOpen }
            }
    }

    // MARK: Following

    private func show(_ url: URL?) {
        if url != take {
            take = url
            isUnderWay = false
            unclaimedWords = nil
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
        announceNews()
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
        refreshStrip()
        if models.isModelInstalled != isModelHere { isModelHere = models.isModelInstalled }
        let installed = models.readyModel.flatMap { StemsInstalledModel($0.installed.receipt) }
        if installed != installedModel { installedModel = installed }
    }

    private func refreshStrip() {
        let new = StemsModelStrip(after: strip, settings: settings, holdsFailureBack: failureWait != nil)
        if new == nil { endFailureWait() }
        if new != strip { strip = new }
    }

    /// Shows the next try for a moment even if it fails at once, as it does with
    /// no connection: a click after which nothing changes looks like no click.
    /// Only the strip waits. The download, the panel and what is announced
    /// don't.
    private func holdFailureBack() {
        endFailureWait()
        failureWait = Task { [weak self, clock] in
            guard (try? await clock.sleep(for: Self.shortestTry)) != nil, !Task.isCancelled else { return }
            self?.failureWait = nil
            self?.refreshStrip()
        }
    }

    private func endFailureWait() {
        failureWait?.cancel()
        failureWait = nil
    }

    private func refreshRecording() {
        let job = take.map(queue.status) ?? .none
        let new = StemsRecordingStatus(job: job, model: models.state, canSplitStems: canSplitStems())
        if new != recording { recording = new }

        // Only stems seen being made are news. A finished or failed job is
        // remembered for the next launch, which has nothing to announce.
        switch job {
        case .queued, .running, .paused:
            isUnderWay = true
            unclaimedWords = nil
        case .none:
            isUnderWay = false
            unclaimedWords = nil
        case .done, .failed:
            guard isUnderWay else { return }
            isUnderWay = false
            // None for a split that failed with its model, which has no line
            // either: how the model's setup ended is announced by itself.
            guard let words = new.endWords else { return }
            unclaimedWords = words
            endCount += 1
        }
    }

    /// Runs one user action, and shows its result before returning.
    private func act(_ body: () -> Void) {
        isActing = true
        body()
        isActing = false
        refresh()
    }

    // MARK: Announcing

    /// Has VoiceOver say what is new since the last call.
    private func announceNews() {
        let now = StemsAnnouncement.Moment(
            settings: settings, awaitsSetup: awaitsSetup, isSetupNewsHeld: isRecordingFileOpen || isQuitting(), step: step,
            unfinishedCount: unfinishedCount, timesOffAsked: timesOffAsked, timesTermsHidden: timesTermsHidden
        )
        let news = StemsAnnouncement.due(from: lastMoment, to: now)
        awaitsSetup = now.isSetupStillToTell
        lastMoment = now
        for announcement in news { announce(announcement.words) }
    }

    // MARK: The question

    /// The model whose terms are asked in `place`, if they are.
    func entryAskedAbout(in place: StemsPlace) -> ModelEntry? {
        guard let step, step.place == place, case .terms(let entry) = step.kind else { return nil }
        return entry
    }

    func isAskingOff(in place: StemsPlace) -> Bool { step?.place == place && step?.kind == .offQuestion }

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
            // Not said to a user who closed Settings: Home Rec is still in front
            // then. A turn later, because AppKit may close a popover before it
            // calls the app inactive.
            Task {
                guard !isAppActive() else { return }
                timesTermsHidden += 1
                announceNews()
            }
        } else {
            self.step = nil
        }
    }

    // MARK: The panel's actions

    /// On, or "Set up…", in `place`. With a model on this Mac Stems is on at
    /// once, for new recordings; without one this only asks for the terms there.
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

    /// Off in `place`. Turns Stems off at once if no recording loses its stems
    /// by it, and otherwise asks there first.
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
                timesOffAsked += 1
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

    /// Try again after a failed download, pressed in `place`.
    ///
    /// Without asking for a model agreed to since launch. A failure left from
    /// before that may only be a store that could not be read, so that is read
    /// again first. If a download is what it takes, the terms are asked in the
    /// last place that Try again was pressed in, unless that place closed
    /// meanwhile: they would be there, unasked for, the next time.
    ///
    /// The recording on show may have failed because the model wouldn't load. It
    /// has no line then, and no Try again of its own, and is queued again with
    /// this one.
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
        if let take, queue.status(for: take) == .failed(.engine) { act { queue.retry(mix: take) } }
        if entryAskedAbout(in: place) != nil {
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

    /// The licence link of the terms, in the user's browser. The question stays
    /// open for the user to come back to.
    func openTerms() {
        guard let step, case .terms(let entry) = step.kind, ModelLicence.canOpen(entry.licence.url) else { return }
        // The browser can close Settings before openURL returns. The window stays open.
        if step.place == .settings { self.step?.outlivesNextClose = true }
        openURL(entry.licence.url)
    }

    /// "Terms", beside the name of the model in use.
    func openInstalledTerms() {
        // StemsInstalledModel validates the address before offering the link.
        if let installedModel { openURL(installedModel.termsURL) }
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
        awaitsSetup = true
        if strip != nil { holdFailureBack() }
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

    // MARK: The strip's action

    /// The strip's button, if it has one that does something. Asked as the strip
    /// is drawn, and once more as the button is pressed.
    var stripAction: StemsModelStrip.Action? {
        guard let action = strip?.action, action != .checkForUpdates || canCheckForUpdates() else { return nil }
        return action
    }

    /// Try again is for the model, for every recording that waits. The strip has
    /// no room for the terms: where they have to be asked, the window opens with
    /// them, as from the menu.
    func runStripAction() {
        switch stripAction {
        case .tryAgain: tryDownloadAgain(in: .window, whenAsked: showWindow)
        case .checkForUpdates: checkForUpdates()
        case nil: break
        }
    }

    // MARK: Line actions

    /// The ✕ on the line: this recording gets no stems. On a failure, takes the
    /// line away. No other recording is affected.
    func cancelStems() {
        guard let take else { return }
        act { queue.cancel(mix: take) }
    }

    /// Try again on the line, for this recording.
    func tryStemsAgain() {
        guard let take else { return }
        act { queue.retry(mix: take) }
    }

    /// What VoiceOver should say now that the split has ended: once for each
    /// `endCount`, whichever surface asks first, and nil after that. Call it
    /// when `endCount` changes, and only from a surface that is on screen.
    ///
    /// Nil too while a recording's file is open, or about to be: VoiceOver would
    /// be heard in it. Dropped and not kept for later, when it would be about a
    /// recording that is no longer on show.
    func claimEndAnnouncement() -> String? {
        defer { unclaimedWords = nil }
        return isRecordingFileOpen ? nil : unclaimedWords
    }
}

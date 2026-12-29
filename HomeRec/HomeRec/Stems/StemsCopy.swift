//
//  StemsCopy.swift
//  HomeRec
//
//  Every word the stems feature shows or speaks, in one place.
//
//  Sentence case everywhere, and "license", as Apple spells it in English.
//
//  Numbers. The app is in English whatever the Mac's language is, and a size
//  formatted for the user's region would put "84,3 MB" in an English sentence.
//  So sizes and percentages are always written the English way.
//

import Foundation

nonisolated enum StemsCopy {

    // MARK: The panel, in Settings and in the window

    /// The menu's. The panel has a switch, which the system names.
    static let off = "Off"

    /// Also the switch's spoken name.
    static let panelLabel = "Split new recordings into stems"
    /// Also the tooltip of New Recordings in the menu.
    static let addsFiles = "Adds 4 files: vocals, drums, bass, other."
    /// Before the first download only. Afterwards it is in the switch's tooltip.
    static let noMicrophoneRecordings = "Microphone recordings aren't split."
    static let setUp = "Set up…"
    static let switchTooltip = "Microphone recordings and recordings under 10 seconds aren't split."
    static let stopsDownloadTooltip = "Turning this off stops the download."

    /// What the button that agrees to the terms says before the size. The name
    /// that is shown and the one that is spoken are both made from this line.
    private static let agree = "Agree and Download"
    static func download(bytes: Int64) -> String { "\(agree) \(size(bytes))" }
    static func spokenDownload(bytes: Int64) -> String {
        "\(agree.prefix(1))\(agree.dropFirst().lowercased()) \(spokenSize(bytes))"
    }
    static let notNow = "Not now"

    /// Before the download and while it is on: the same model, the same words.
    static func credit(model: String, publisher: String) -> String { "\(model) by \(publisher)" }
    static func runsHere(trainingData: String) -> String { "Runs on this Mac. Learned from \(trainingData)." }
    static func licenseLink(_ license: String) -> String { "\(license), stated by the publisher" }
    static let terms = "Terms"

    /// Shown and spoken, and in the menu.
    static let downloadsAfterRecording = "Downloads after this recording"
    static func downloading(_ percent: StemsPercent) -> String { "Downloading \(percent.value)%" }
    /// Also in the menu.
    static let settingUp = "Setting up…"
    /// Shown and spoken.
    static let downloadFailed = "Model didn't download"
    /// Shown and spoken. For a model that is here.
    static let notWorking = "Model not working"
    static let noConnection = "No connection"
    static let notEnoughSpace = "Not enough space"
    /// On a line of its own, like the advice below: the user has to know how much
    /// before "Try again" can help.
    static func notEnoughSpaceAdvice(requiredBytes: Int64) -> String {
        "Stems need \(size(requiredBytes)) free, plus room for your next recording."
    }
    /// Shown and spoken.
    static let downloadNotAvailable = "Model not available"
    /// On a line of its own, always, and in the menu: there is no button here.
    static let downloadNotAvailableAdvice = "Check for an update to Home Rec."
    /// Also on the strip, and on the line under a recording.
    static let tryAgain = "Try again"

    static let keepOn = "Keep on"
    static let turnOff = "Turn off"

    /// The Off question, in two sentences.
    static func notSplitYet(_ count: Int) -> String {
        count == 1 ? "1 recording isn't split yet." : "\(count) recordings aren't split yet."
    }
    static func lostByTurningOff(_ count: Int) -> String {
        "If you turn this off, \(count == 1 ? "it" : "they") can't be split later."
    }

    static func spokenTurnOffHint(_ count: Int) -> String {
        "\(count == 1 ? "1 recording" : "\(count) recordings") won't be split, now or later."
    }

    // MARK: The line under a recording

    static let pausedOnBattery = "Stems paused on battery"
    static let pausedOnBatteryTooltip = "Stems start again when your Mac is plugged in."
    static let pausedInLowPowerMode = "Stems paused in Low Power Mode"
    static let pausedInLowPowerModeTooltip = "Stems start again when Low Power Mode is off."
    static let paused = "Stems paused"
    static let pausedTooltip = "Your Mac is busy or hot. Stems start again by themselves."
    static let failed = "Stems failed"
    static let noSpace = "No space for stems"

    static func making(_ percent: StemsPercent) -> String { "Stems \(percent.value)%" }

    static func noSpaceTooltip(requiredBytes: Int64) -> String {
        "Stems for this recording need \(size(requiredBytes)) free, plus room for your next recording."
    }

    // MARK: The strip, for a model that didn't download or doesn't work

    // Whole sentences, like the announcements, which are made of these.
    static let modelNotDownloaded = "Stems model didn't download."
    static let modelNotWorking = "Stems model isn't working."
    static let modelNotAvailable = "Stems model isn't available."
    static let becauseNoConnection = "\(spokenNoConnection)."
    static let becauseNotEnoughSpace = "\(notEnoughSpace)."
    static let checkForUpdates = "Check for updates"
    static func downloadingModel(_ percent: StemsPercent) -> String { "\(spokenDownloadingModel)… \(percent.value)%" }
    static let settingUpModel = "\(spokenSettingUpModel)…"

    // MARK: VoiceOver

    /// Of the panel, the window and the line.
    static let spokenLabel = "Stems"
    static let spokenCancelStems = "Cancel stems for this recording"
    static let spokenLinkHint = "Opens in your browser"
    static let spokenTryDownloadAgainHint = "Downloads the model again"
    static let spokenTryStemsAgainHint = "Makes stems for this recording again"
    static let spokenSaved = "Stems saved"

    static let spokenSettingUp = "Setting up"
    static let spokenDownloadingModel = "Downloading stems model"
    static let spokenSettingUpModel = "Setting up stems model"
    static let spokenNoConnection = "No internet connection"
    static let spokenNotEnoughSpace = "Not enough disk space"
    static let spokenPausedOnBattery = "Paused on battery"
    static let spokenPausedInLowPowerMode = "Paused in Low Power Mode"
    static let spokenPaused = "Paused"
    static let spokenFailed = "Failed"

    // Said by itself, in whole sentences: nothing on screen gives the context.
    static let announcedDownloadFailed = modelNotDownloaded
    static let announcedNotWorking = modelNotWorking
    static let announcedNoConnection = "\(modelNotDownloaded) \(becauseNoConnection)"
    static let announcedNotEnoughSpace = "\(modelNotDownloaded) \(becauseNotEnoughSpace)"
    static let announcedDownloadNotAvailable = "\(modelNotAvailable) \(downloadNotAvailableAdvice)"
    static let announcedSetupFinished = "Stems setup is finished."
    static let announcedTermsWaiting = "The stems terms are waiting in Settings, in the Home Rec window."
    /// The Off question as it is shown.
    static func announcedOffQuestion(_ count: Int) -> String { "\(notSplitYet(count)) \(lostByTurningOff(count))" }

    static func spokenDownloading(_ percent: StemsPercent) -> String { "Downloading, \(spokenPercent(percent))" }

    /// In steps of ten, so that VoiceOver doesn't read out every percent.
    static func spokenPercent(_ percent: StemsPercent) -> String { "\(percent.value / 10 * 10) percent" }

    // MARK: Sizes

    private static let locale = Locale(identifier: "en_US")

    /// Decimal units, as Finder counts.
    static func size(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file).locale(locale))
    }

    /// The same number with its unit spelled out.
    static func spokenSize(_ bytes: Int64) -> String {
        let units = ["kB": "kilobytes", "MB": "megabytes", "GB": "gigabytes", "TB": "terabytes"]
        // The formatter may separate the unit with a no-break space.
        return size(bytes).split(whereSeparator: \.isWhitespace)
            .map { units[String($0)] ?? String($0) }
            .joined(separator: " ")
    }
}

/// Progress as it is shown: whole percents from 0 to 99.
///
/// Rounded down, and never 100: at 100 a user would expect to be finished, and
/// the last step is still to come.
nonisolated struct StemsPercent: Equatable, Sendable {
    let value: Int

    init(fraction: Double) {
        value = fraction.isFinite ? min(99, Int(min(max(fraction, 0), 1) * 100)) : 0
    }

    init(received: Int64, total: Int64) {
        self.init(fraction: Double(received) / Double(total))
    }
}

// MARK: - The ••• menu

/// The menu's own words, in title case like its other rows. A title that ends
/// in "…" opens the small window. The words it shares with the panel are above.
nonisolated extension StemsCopy {
    static let menuTitle = "Split into Stems"
    static let menuTitleDownloadFailed = "Split into Stems (model didn't download)"
    static let menuTitleNotWorking = "Split into Stems (model not working)"
    static let menuTitleNoConnection = "Split into Stems (no connection)"
    static let menuTitleNotEnoughSpace = "Split into Stems (not enough space)"
    static let menuTitleDownloadNotAvailable = "Split into Stems (model not available)"

    static let menuOffAsks = "Off…"
    static let menuNewRecordings = "New Recordings"
    static let menuNewRecordingsAsks = "New Recordings…"
    static let menuTryAgain = "Try Again"
    static let menuTryAgainAsks = "Try Again…"

    static let menuDownloading = "Downloading…"
    static let menuNotKnownYet = "Checking whether a model is on this Mac."
}

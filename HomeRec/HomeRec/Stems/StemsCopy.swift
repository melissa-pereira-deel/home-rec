//
//  StemsCopy.swift
//  HomeRec
//
//  Every word the stems feature shows or speaks, in one place.
//
//  Settings writes its status in lowercase, like the rest of that popover; the
//  line under a recording uses sentence case, like the filename above it.
//
//  Numbers. The app is in English whatever the Mac's language is, and a size
//  formatted for the user's region would put "84,3 MB" in an English sentence.
//  So sizes and percentages are always written the English way.
//

import Foundation

nonisolated enum StemsCopy {

    // MARK: Settings

    static let settingsLabel = "stems"
    static let off = "Off"
    static let on = "On"
    static let onTooltip = "Microphone recordings and recordings under 10 seconds aren't split."

    static let consent = "Splits each new recording into vocals, drums, bass and other, on this Mac."
    static let readTheTerms = "Read the terms"
    /// Shown and spoken.
    static let downloadsAfterRecording = "Downloads after this recording"
    static let settingUp = "setting up…"
    static let downloadFailed = "download failed"
    static let noConnection = "no connection"
    static let notEnoughSpace = "not enough space"
    /// Shown and spoken.
    static let downloadNotAvailable = "Download not available"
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

    static func download(bytes: Int64) -> String { "Download \(size(bytes))" }
    static func downloading(_ percent: StemsPercent) -> String { "downloading \(percent.value)%" }

    // MARK: The line under a recording

    static let waiting = "Stems waiting"
    static let waitingTooltip = "Splitting another recording first."
    static let waitingForSetupTooltip = "Stems start when setup is finished."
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

    // MARK: VoiceOver

    /// Both parts have this label; what differs is the value.
    static let spokenLabel = "Stems"
    static let spokenCancelDownload = "Cancel download"
    static let spokenCancelStems = "Cancel stems for this recording"
    static let spokenReadTheTermsHint = "Opens in your browser"
    static let spokenTryDownloadAgainHint = "Downloads the model again"
    static let spokenTryStemsAgainHint = "Makes stems for this recording again"
    static let spokenSaved = "Stems saved"

    static let spokenSettingUp = "Setting up"
    static let spokenDownloadFailed = "Download failed"
    static let spokenNoConnection = "No internet connection"
    static let spokenNotEnoughSpace = "Not enough disk space"
    static let spokenWaiting = "Waiting"
    static let spokenPausedOnBattery = "Paused on battery"
    static let spokenPausedInLowPowerMode = "Paused in Low Power Mode"
    static let spokenPaused = "Paused"
    static let spokenFailed = "Failed"

    static func spokenDownload(bytes: Int64) -> String { "Download \(spokenSize(bytes))" }
    static func spokenDownloadAvailable(bytes: Int64) -> String { "Off. Download available, \(spokenSize(bytes))" }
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
/// in "…" opens the small window.
nonisolated extension StemsCopy {
    static let menuTitle = "Split into Stems"
    static let menuTitleDownloadFailed = "Split into Stems (download failed)"
    static let menuTitleNoConnection = "Split into Stems (no connection)"
    static let menuTitleNotEnoughSpace = "Split into Stems (not enough space)"
    static let menuTitleDownloadNotAvailable = "Split into Stems (download not available)"
    static let menuTooltip = "Adds 4 files: vocals, drums, bass, other."

    static let menuOffAsks = "Off…"
    static let menuNewRecordings = "New Recordings"
    static let menuNewRecordingsAsks = "New Recordings…"
    static let menuTryAgain = "Try Again"
    static let menuTryAgainAsks = "Try Again…"

    static let menuDownloading = "Downloading…"
    static let menuSettingUp = "Setting up…"
    static let menuNotKnownYet = "Checking whether a model is on this Mac."
}

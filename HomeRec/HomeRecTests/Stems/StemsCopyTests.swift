//
//  StemsCopyTests.swift
//  HomeRecTests
//
//  What stems says, against the words it should say. The expected
//  strings are written out here, and never taken from `StemsCopy`: a table that
//  compared a constant with itself would pass whatever it said.
//

import Foundation
import Testing
@testable import HomeRec

struct StemsCopyTests {

    private static func facts(_ model: ModelInstallState?, isWanted: Bool = true) -> StemsSettingsStatus.Facts {
        StemsSettingsStatus.Facts(canSplitStems: true, model: model, isWanted: isWanted, isDownloadOffered: true)
    }

    // MARK: - Every word

    private static let bytes: Int64 = 48_000_000
    private static let percent = StemsPercent(fraction: 0.34)

    /// All of `StemsCopy`. Which state the menu says what in is in a table with the menu.
    private static let words: [(String, String)] = [
        (StemsCopy.panelLabel, "Split new recordings into stems"),
        (StemsCopy.addsFiles, "Adds 4 files: vocals, drums, bass, other."),
        (StemsCopy.noMicrophoneRecordings, "Microphone recordings aren't split."),
        (StemsCopy.setUp, "Set up…"),
        (StemsCopy.credit(model: "Model", publisher: "Maker"), "Model by Maker"),
        (StemsCopy.runsHere(trainingData: "MUSIC"), "Runs on this Mac. Learned from MUSIC."),
        (StemsCopy.licenseLink("MIT license"), "MIT license, stated by the publisher"),
        // One constant makes both.
        (StemsCopy.download(bytes: bytes), "Agree and Download 48 MB"),
        (StemsCopy.spokenDownload(bytes: bytes), "Agree and download 48 megabytes"),
        (StemsCopy.notNow, "Not now"),
        (StemsCopy.downloadsAfterRecording, "Downloads after this recording"),
        (StemsCopy.downloading(percent), "Downloading 34%"),
        (StemsCopy.settingUp, "Setting up…"),
        (StemsCopy.terms, "Terms"),
        (StemsCopy.downloadFailed, "Model didn't download"),
        (StemsCopy.noConnection, "No connection"),
        (StemsCopy.notEnoughSpace, "Not enough space"),
        (StemsCopy.downloadNotAvailable, "Model not available"),
        (StemsCopy.tryAgain, "Try again"),
        (StemsCopy.notSplitYet(2), "2 recordings aren't split yet."),
        (StemsCopy.lostByTurningOff(2), "If you turn this off, they can't be split later."),
        (StemsCopy.keepOn, "Keep on"),
        (StemsCopy.turnOff, "Turn off"),
        (StemsCopy.spokenTurnOffHint(2), "2 recordings won't be split, now or later."),
        (StemsCopy.switchTooltip, "Microphone recordings and recordings under 10 seconds aren't split."),
        (StemsCopy.stopsDownloadTooltip, "Turning this off stops the download."),
        (StemsCopy.downloadNotAvailableAdvice, "Check for an update to Home Rec."),
        (StemsCopy.notEnoughSpaceAdvice(requiredBytes: 224_000_000),
         "Stems need 224 MB free, plus room for your next recording."),
        (StemsCopy.spokenLabel, "Stems"),
        (StemsCopy.spokenDownloading(percent), "Downloading, 30 percent"),
        (StemsCopy.spokenSettingUp, "Setting up"),
        (StemsCopy.spokenNoConnection, "No internet connection"),
        (StemsCopy.spokenNotEnoughSpace, "Not enough disk space"),
        (StemsCopy.spokenLinkHint, "Opens in your browser"),
        (StemsCopy.spokenTryDownloadAgainHint, "Downloads the model again"),
        // Said by itself.
        (StemsCopy.announcedDownloadFailed, "Stems model didn't download."),
        (StemsCopy.announcedNoConnection, "Stems model didn't download. No internet connection."),
        (StemsCopy.announcedNotEnoughSpace, "Stems model didn't download. Not enough space."),
        (StemsCopy.announcedDownloadNotAvailable, "Stems model isn't available. Check for an update to Home Rec."),
        (StemsCopy.announcedSetupFinished, "Stems setup is finished."),
        (StemsCopy.announcedTermsWaiting, "The stems terms are waiting in Settings, in the Home Rec window."),
        (StemsCopy.announcedOffQuestion(2), "2 recordings aren't split yet. If you turn this off, they can't be split later."),
        (StemsCopy.announcedOffQuestion(1), "1 recording isn't split yet. If you turn this off, it can't be split later."),
        // The menu's.
        (StemsCopy.off, "Off"),
        (StemsCopy.menuTitle, "Split into Stems"),
        (StemsCopy.menuTitleDownloadFailed, "Split into Stems (model didn't download)"),
        (StemsCopy.menuTitleNoConnection, "Split into Stems (no connection)"),
        (StemsCopy.menuTitleNotEnoughSpace, "Split into Stems (not enough space)"),
        (StemsCopy.menuTitleDownloadNotAvailable, "Split into Stems (model not available)"),
        (StemsCopy.menuOffAsks, "Off…"),
        (StemsCopy.menuNewRecordings, "New Recordings"),
        (StemsCopy.menuNewRecordingsAsks, "New Recordings…"),
        (StemsCopy.menuTryAgain, "Try Again"),
        (StemsCopy.menuTryAgainAsks, "Try Again…"),
        (StemsCopy.menuDownloading, "Downloading…"),
        (StemsCopy.menuNotKnownYet, "Checking whether a model is on this Mac."),
        // The line's.
        (StemsCopy.waiting, "Stems waiting"),
        (StemsCopy.waitingTooltip, "Splitting another recording first."),
        (StemsCopy.waitingForSetupTooltip, "Stems start when setup is finished."),
        (StemsCopy.making(percent), "Stems 34%"),
        (StemsCopy.pausedOnBattery, "Stems paused on battery"),
        (StemsCopy.pausedOnBatteryTooltip, "Stems start again when your Mac is plugged in."),
        (StemsCopy.pausedInLowPowerMode, "Stems paused in Low Power Mode"),
        (StemsCopy.pausedInLowPowerModeTooltip, "Stems start again when Low Power Mode is off."),
        (StemsCopy.paused, "Stems paused"),
        (StemsCopy.pausedTooltip, "Your Mac is busy or hot. Stems start again by themselves."),
        (StemsCopy.failed, "Stems failed"),
        (StemsCopy.noSpace, "No space for stems"),
        (StemsCopy.noSpaceTooltip(requiredBytes: 1_200_000_000),
         "Stems for this recording need 1.2 GB free, plus room for your next recording."),
        (StemsCopy.spokenCancelStems, "Cancel stems for this recording"),
        (StemsCopy.spokenTryStemsAgainHint, "Makes stems for this recording again"),
        (StemsCopy.spokenSaved, "Stems saved"),
        (StemsCopy.spokenWaiting, "Waiting"),
        (StemsCopy.spokenPausedOnBattery, "Paused on battery"),
        (StemsCopy.spokenPausedInLowPowerMode, "Paused in Low Power Mode"),
        (StemsCopy.spokenPaused, "Paused"),
        (StemsCopy.spokenFailed, "Failed"),
    ]

    /// That none of the first design's words is back, whatever its name, is for
    /// `scripts/check-docs.sh`: only that sees all of the file.
    @Test("Every word is the approved one")
    func everyWord() {
        for (word, approved) in Self.words { #expect(word.replacing("\u{a0}", with: " ") == approved) }
    }

    /// Off keeps nothing for later, and On looks back for nothing: which
    /// recording is the first one is not a promise to make in words.
    @Test("No text says from which recording on")
    func noTextNamesTheNextRecording() {
        for (word, _) in Self.words {
            #expect(!word.localizedCaseInsensitiveContains("from the next recording"), "\(word)")
            #expect(!word.localizedCaseInsensitiveContains("from now on"), "\(word)")
        }
    }

    // MARK: - The panel

    struct SettingsRow: Sendable, CustomTestStringConvertible {
        let status: StemsSettingsStatus
        var text: String?
        /// As the text, where nothing else is said.
        var spoken: String?
        /// A second line, on show like the first.
        var advice: String?
        var retries = false
        var stopsDownload = false
        var testDescription: String { text ?? "\(status)" }
    }

    static let settingsRows: [SettingsRow] = [
        SettingsRow(status: .notKnownYet),
        SettingsRow(status: .off),
        SettingsRow(status: .on(.ready)),
        SettingsRow(status: .on(.waitingForRecording), text: "Downloads after this recording", stopsDownload: true),
        SettingsRow(status: .on(.downloading(StemsPercent(fraction: 0.34))), text: "Downloading 34%",
                    spoken: "Downloading, 30 percent", stopsDownload: true),
        SettingsRow(status: .on(.settingUp), text: "Setting up…", spoken: "Setting up"),
        SettingsRow(status: .on(.failed(.download)), text: "Model didn't download", retries: true),
        SettingsRow(status: .on(.failed(.noConnection)), text: "No connection", spoken: "No internet connection",
                    retries: true),
        SettingsRow(status: .on(.failed(.notEnoughSpace(requiredBytes: 224_000_000))), text: "Not enough space",
                    spoken: "Not enough disk space",
                    advice: "Stems need 224 MB free, plus room for your next recording.", retries: true),
        // Only an update can bring the file back.
        SettingsRow(status: .on(.failed(.downloadNotAvailable)), text: "Model not available",
                    advice: "Check for an update to Home Rec."),
    ]

    @Test("Each state has its words, its second line and its Try again", arguments: settingsRows)
    func settingsRow(_ row: SettingsRow) {
        #expect(row.status.text == row.text)
        #expect(row.status.spokenValue == row.spoken ?? row.text)
        #expect(row.status.advice?.replacing("\u{a0}", with: " ") == row.advice)
        #expect(row.status.offersTryAgain == row.retries)
        #expect(row.status.switchTooltip == (row.stopsDownload ? "Turning this off stops the download."
            : "Microphone recordings and recordings under 10 seconds aren't split."))
    }

    @Test("The terms step has the entry's own facts and the exact size of its download")
    func consent() {
        let consent = StemsConsent(ModelFixtures.entry(archiveBytes: 84_345_678))
        #expect(consent.credit == "Model htdemucs-4s by Publisher of htdemucs-4s")
        #expect(consent.facts == "Runs on this Mac. Learned from songs for htdemucs-4s.")
        #expect(consent.license == "License of htdemucs-4s, stated by the publisher")
        #expect(consent.downloadTitle.replacing("\u{a0}", with: " ") == "Agree and Download 84.3 MB")
        #expect(consent.spokenDownloadTitle == "Agree and download 84.3 megabytes")
    }

    @Test("The model in use is named by its receipt, and not at all by one without every fact")
    @MainActor func installedModel() {
        let url = URL(string: "https://example.com/terms")
        func model(_ name: String?, _ publisher: String?, _ url: URL?) -> StemsInstalledModel? {
            StemsInstalledModel(StemsSettingsRig.receipt(name: name, publisher: publisher, termsURL: url))
        }
        #expect(model("Model", "Maker", url)?.credit == "Model by Maker")
        #expect(model("Model", "Maker", url)?.termsURL == url)
        #expect(model(nil, nil, nil) == nil)
        #expect(model(nil, "Maker", url) == nil && model("Model", nil, url) == nil && model("Model", "Maker", nil) == nil)
        #expect(model("", "Maker", url) == nil && model("Model", "", url) == nil)
        // A link that opens nothing is no link.
        for address in ["http://example.com/terms", "file:///etc/hosts", "terms.html"] {
            #expect(model("Model", "Maker", URL(string: address)) == nil, "\(address)")
        }
    }

    @Test("The Off question counts the recordings it is about, and says what they lose", arguments: [
        (1, "1 recording isn't split yet.", "If you turn this off, it can't be split later."),
        (2, "2 recordings aren't split yet.", "If you turn this off, they can't be split later."),
        (50, "50 recordings aren't split yet.", "If you turn this off, they can't be split later."),
    ])
    func offQuestion(count: Int, notSplit: String, lost: String) {
        #expect(StemsCopy.notSplitYet(count) == notSplit)
        #expect(StemsCopy.lostByTurningOff(count) == lost)
        #expect(StemsCopy.keepOn == "Keep on")
        #expect(StemsCopy.turnOff == "Turn off")
    }

    // MARK: - The line

    struct LineRow: Sendable, CustomTestStringConvertible {
        let line: StemsLine
        let text: String
        var tooltip: String?
        let spoken: String
        var retries = false
        var testDescription: String { text }
    }

    static let lineRows: [LineRow] = [
        LineRow(line: .waiting(for: .anotherRecording), text: "Stems waiting",
                tooltip: "Splitting another recording first.", spoken: "Waiting"),
        // Next in line, and about to start: there is no other recording to name.
        LineRow(line: .waiting(for: .itsTurn), text: "Stems waiting", spoken: "Waiting"),
        LineRow(line: .waiting(for: .setup), text: "Stems waiting",
                tooltip: "Stems start when setup is finished.", spoken: "Waiting"),
        // Under a recording's name, so each says that it is about stems. The
        // panel stands under "Split new recordings into stems" and needn't.
        LineRow(line: .waiting(for: .failedSetup(.download)), text: "Stems download failed", spoken: "Model didn't download",
                retries: true),
        LineRow(line: .waiting(for: .failedSetup(.noConnection)), text: "Stems download failed",
                tooltip: "No internet connection", spoken: "No internet connection", retries: true),
        LineRow(line: .waiting(for: .failedSetup(.notEnoughSpace(requiredBytes: 224_000_000))), text: "No space for stems",
                tooltip: "Stems need 224 MB free, plus room for your next recording.",
                spoken: "Not enough disk space", retries: true),
        LineRow(line: .waiting(for: .failedSetup(.downloadNotAvailable)), text: "Stems download not available",
                tooltip: "Check for an update to Home Rec.", spoken: "Model not available"),
        LineRow(line: .making(StemsPercent(fraction: 0.34)), text: "Stems 34%", spoken: "30 percent"),
        LineRow(line: .paused(.battery), text: "Stems paused on battery",
                tooltip: "Stems start again when your Mac is plugged in.", spoken: "Paused on battery"),
        LineRow(line: .paused(.lowPowerMode), text: "Stems paused in Low Power Mode",
                tooltip: "Stems start again when Low Power Mode is off.", spoken: "Paused in Low Power Mode"),
        LineRow(line: .paused(.busyOrHot), text: "Stems paused",
                tooltip: "Your Mac is busy or hot. Stems start again by themselves.", spoken: "Paused"),
        LineRow(line: .failed, text: "Stems failed", spoken: "Failed", retries: true),
        LineRow(line: .noSpace(requiredBytes: 1_200_000_000), text: "No space for stems",
                tooltip: "Stems for this recording need 1.2 GB free, plus room for your next recording.",
                spoken: "Not enough disk space", retries: true),
    ]

    @Test("Each line has the design's words, tooltip and controls", arguments: lineRows)
    func lineRow(_ row: LineRow) {
        #expect(row.line.text == row.text)
        #expect(row.line.tooltip?.replacing("\u{a0}", with: " ") == row.tooltip?.replacing("\u{a0}", with: " "))
        #expect(row.line.spokenValue == row.spoken)
        #expect(row.line.offersTryAgain == row.retries)
    }

    // MARK: - Numbers

    /// Whatever region this Mac is set to: the comparison is with English text,
    /// so a Mac that writes 84,3 fails here if the user's region gets in.
    @Test("Sizes are written the English way, in Finder's units", arguments: [
        (Int64(84_300_000), "84.3 MB", "84.3 megabytes"),
        (84_000_000, "84 MB", "84 megabytes"),
        (1_234_000_000, "1.23 GB", "1.23 gigabytes"),
        (12_345, "12 kB", "12 kilobytes"),
    ])
    func sizes(bytes: Int64, written: String, spoken: String) {
        #expect(StemsCopy.size(bytes).replacingOccurrences(of: "\u{a0}", with: " ") == written)
        #expect(StemsCopy.spokenSize(bytes) == spoken)
    }

    @Test("A percentage is rounded down and never reaches 100", arguments: [
        (0.0, 0), (0.349, 34), (0.9999, 99), (1.0, 99), (1.7, 99), (-0.2, 0), (.nan, 0), (.infinity, 0),
    ] as [(Double, Int)])
    func percents(fraction: Double, shown: Int) {
        #expect(StemsPercent(fraction: fraction).value == shown)
    }

    @Test("A download's percentage survives a total of zero")
    func downloadPercents() {
        #expect(StemsPercent(received: 34, total: 100).value == 34)
        #expect(StemsPercent(received: 100, total: 100).value == 99)
        #expect(StemsPercent(received: 0, total: 0).value == 0)
    }

    @Test("VoiceOver hears tens: ten different values in a whole run")
    func spokenPercentsStepByTen() {
        let spoken = (0...100).map { StemsCopy.spokenPercent(StemsPercent(fraction: Double($0) / 100)) }
        #expect(NSOrderedSet(array: spoken).array as? [String]
                == ["0 percent", "10 percent", "20 percent", "30 percent", "40 percent",
                    "50 percent", "60 percent", "70 percent", "80 percent", "90 percent"])
        #expect(StemsCopy.spokenPercent(StemsPercent(fraction: 0.39)) == "30 percent")
    }

    // MARK: - From what stems knows

    @Test("Settings shows what the model is doing", arguments: [
        (.unavailable, .hidden, .hidden),
        (.notInstalled, .off, .off),
        (.waitingForRecording, .on(.waitingForRecording), .off),
        (.downloading(received: 34, total: 100), .on(.downloading(StemsPercent(fraction: 0.34))), .off),
        (.preparing, .on(.settingUp), .off),
        (.installed(version: "1.0.0"), .on(.ready), .off),
        (.failed(.offline), .on(.failed(.noConnection)), .off),
        (.failed(.noSpace(requiredBytes: 1)), .on(.failed(.notEnoughSpace(requiredBytes: 1))), .off),
        (.failed(.integrity), .on(.failed(.download)), .off),
        (.failed(.other), .on(.failed(.download)), .off),
        (.failed(.downloadNotAvailable), .on(.failed(.downloadNotAvailable)), .off),
    ] as [(ModelInstallState, StemsSettingsStatus, StemsSettingsStatus)])
    func settingsMapping(model: ModelInstallState, wanted: StemsSettingsStatus, notWanted: StemsSettingsStatus) {
        #expect(StemsSettingsStatus(Self.facts(model)) == wanted)
        #expect(StemsSettingsStatus(Self.facts(model, isWanted: false)) == notWanted)
    }

    @Test("On stays on from the download through setting up and every failure", arguments: [
        ModelInstallState.waitingForRecording, .downloading(received: 0, total: 1), .preparing, .installed(version: "1"),
        .failed(.offline), .failed(.noSpace(requiredBytes: 1)), .failed(.integrity), .failed(.other),
        .failed(.downloadNotAvailable),
    ])
    func onStaysLit(_ model: ModelInstallState) {
        #expect(StemsSettingsStatus(Self.facts(model)).isOn == true)
    }

    @Test("What can't be told yet is neither On nor Off, and offers nothing")
    func notKnownYet() {
        for isWanted in [true, false] {
            let status = StemsSettingsStatus(Self.facts(nil, isWanted: isWanted))
            #expect(status == .notKnownYet)
            #expect(status.isOn == nil && status.text == nil && status.spokenValue == nil)
            #expect(!status.isDownloading && !status.offersTryAgain)
        }
    }

    @Test("A Mac that can't split stems has no section, whatever else is true", arguments: [
        nil, .notInstalled, .installed(version: "1"), .preparing, .failed(.other), .downloading(received: 1, total: 2),
    ] as [ModelInstallState?])
    func unsupportedHasNoSection(_ model: ModelInstallState?) {
        var facts = Self.facts(model)
        facts.canSplitStems = false
        #expect(StemsSettingsStatus(facts) == .hidden)
        #expect(StemsSettingsStatus.hidden.isOn == nil)
    }

    @Test("A failure with nothing to download instead shows no Off that On couldn't leave")
    func failureWithNothingOffered() {
        var facts = Self.facts(.failed(.other), isWanted: false)
        facts.isDownloadOffered = false
        #expect(StemsSettingsStatus(facts) == .hidden)
    }

    static let folder = URL(fileURLWithPath: "/tmp/recording stems", isDirectory: true)

    @Test("The line shows what the recording's job is doing", arguments: [
        (.none, .nothing),
        (.queued, .line(.waiting(for: .anotherRecording))),
        (.running(fraction: 0.349), .line(.making(StemsPercent(fraction: 0.34)))),
        (.paused(.recording), .nothing),
        (.paused(.battery), .line(.paused(.battery))),
        (.paused(.lowPowerMode), .line(.paused(.lowPowerMode))),
        (.paused(.thermal), .line(.paused(.busyOrHot))),
        (.paused(.memoryPressure), .line(.paused(.busyOrHot))),
        (.paused(.sleep), .line(.paused(.busyOrHot))),
        (.failed(.engine), .line(.failed)),
        (.failed(.writeFailed), .line(.failed)),
        (.failed(.insufficientSpace(requiredBytes: 7)), .line(.noSpace(requiredBytes: 7))),
        (.done(folder: folder), .saved(folder: folder)),
    ] as [(StemJobStatus, StemsRecordingStatus)])
    func lineMapping(job: StemJobStatus, shown: StemsRecordingStatus) {
        #expect(StemsRecordingStatus(job: job, waitingFor: .anotherRecording, canSplitStems: true) == shown)
        #expect(StemsRecordingStatus(job: job, waitingFor: .anotherRecording, canSplitStems: false) == .nothing)
    }
}

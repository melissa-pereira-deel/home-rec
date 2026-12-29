//
//  StemsCopyTests.swift
//  HomeRecTests
//
//  What stems says, against the words of the approved design. The expected
//  strings are written out here, and never taken from `StemsCopy`: a table that
//  compared a constant with itself would pass whatever it said.
//

import Foundation
import Testing
@testable import HomeRec

struct StemsCopyTests {

    static func entry(bytes: Int64 = 84_300_000) -> ModelEntry { ModelFixtures.entry(archiveBytes: bytes) }

    private static func facts(_ model: ModelInstallState?, isWanted: Bool = true, asking: ModelEntry? = nil)
        -> StemsSettingsStatus.Facts {
        StemsSettingsStatus.Facts(canSplitStems: true, model: model, isWanted: isWanted,
                                  isDownloadOffered: true, asking: asking)
    }

    // MARK: - Settings

    struct SettingsRow: Sendable, CustomTestStringConvertible {
        let status: StemsSettingsStatus
        var text: String?
        let spoken: String
        var cancels = false
        var retries = false
        var testDescription: String { spoken }
    }

    static let settingsRows: [SettingsRow] = [
        SettingsRow(status: .off, spoken: "Off"),
        SettingsRow(status: .consent(StemsConsent(entry())), spoken: "Off. Download available, 84.3 megabytes"),
        SettingsRow(status: .on(.ready), spoken: "On"),
        SettingsRow(status: .on(.waitingForRecording), text: "Downloads after this recording",
                    spoken: "Downloads after this recording", cancels: true),
        SettingsRow(status: .on(.downloading(StemsPercent(fraction: 0.34))), text: "downloading 34%",
                    spoken: "Downloading, 30 percent", cancels: true),
        SettingsRow(status: .on(.settingUp), text: "setting up…", spoken: "Setting up"),
        SettingsRow(status: .on(.failed(.download)), text: "download failed", spoken: "Download failed", retries: true),
        SettingsRow(status: .on(.failed(.noConnection)), text: "no connection", spoken: "No internet connection", retries: true),
        SettingsRow(status: .on(.failed(.notEnoughSpace)), text: "not enough space", spoken: "Not enough disk space", retries: true),
        // The panel's own item takes "Try again" away.
        SettingsRow(status: .on(.failed(.downloadNotAvailable)), text: "Download not available",
                    spoken: "Download not available", retries: true),
    ]

    @Test("Each Settings state has the design's words and controls", arguments: settingsRows)
    func settingsRow(_ row: SettingsRow) {
        #expect(row.status.text == row.text)
        #expect(row.status.spokenValue == row.spoken)
        #expect(row.status.offersCancel == row.cancels)
        #expect(row.status.offersTryAgain == row.retries)
    }

    @Test("Settings' fixed words are the design's")
    func settingsWords() {
        #expect(StemsCopy.settingsLabel == "stems")
        #expect(StemsCopy.off == "Off")
        #expect(StemsCopy.on == "On")
        #expect(StemsCopy.tryAgain == "Try again")
        #expect(StemsCopy.readTheTerms == "Read the terms")
        #expect(StemsCopy.onTooltip == "Microphone recordings and recordings under 10 seconds aren't split.")
    }

    @Test("Consent carries the model's own terms and the exact size of its download")
    func consent() {
        let consent = StemsConsent(Self.entry(bytes: 84_345_678))
        #expect(consent.explanation == "Splits each new recording into vocals, drums, bass and other, on this Mac.")
        #expect(consent.terms == "License of htdemucs-4s")
        #expect(consent.downloadTitle == "Download 84.3 MB")
        #expect(consent.spokenDownloadTitle == "Download 84.3 megabytes")
        #expect(StemsConsent(Self.entry(bytes: 131_000_000)).downloadTitle == "Download 131 MB")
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
        #expect(row.line.tooltip == row.tooltip)
        #expect(row.line.spokenValue == row.spoken)
        #expect(row.line.offersTryAgain == row.retries)
    }

    @Test("The buttons and the announcement have the design's spoken names")
    func spokenWords() {
        #expect(StemsCopy.spokenLabel == "Stems")
        #expect(StemsCopy.spokenCancelDownload == "Cancel download")
        #expect(StemsCopy.spokenCancelStems == "Cancel stems for this recording")
        #expect(StemsCopy.spokenSaved == "Stems saved")
        #expect(StemsCopy.spokenReadTheTermsHint == "Opens in your browser")
        #expect(StemsCopy.spokenTryDownloadAgainHint == "Downloads the model again")
        #expect(StemsCopy.spokenTryStemsAgainHint == "Makes stems for this recording again")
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
        (.failed(.noSpace(requiredBytes: 1)), .on(.failed(.notEnoughSpace)), .off),
        (.failed(.integrity), .on(.failed(.download)), .off),
        (.failed(.other), .on(.failed(.download)), .off),
        (.failed(.downloadNotAvailable), .on(.failed(.downloadNotAvailable)), .off),
    ] as [(ModelInstallState, StemsSettingsStatus, StemsSettingsStatus)])
    func settingsMapping(model: ModelInstallState, wanted: StemsSettingsStatus, notWanted: StemsSettingsStatus) {
        #expect(StemsSettingsStatus(Self.facts(model)) == wanted)
        #expect(StemsSettingsStatus(Self.facts(model, isWanted: false)) == notWanted)
    }

    @Test("Only a missing model is asked about, and Off stays lit while asking")
    func consentMapping() {
        let asking = Self.entry()
        for isWanted in [true, false] {
            for model in [ModelInstallState.notInstalled, .failed(.offline)] {
                let status = StemsSettingsStatus(Self.facts(model, isWanted: isWanted, asking: asking))
                #expect(status == .consent(StemsConsent(asking)))
                #expect(status.isOn == false)
            }
            for model in [ModelInstallState.waitingForRecording, .preparing, .installed(version: "1"),
                          .downloading(received: 0, total: 1)] {
                let status = StemsSettingsStatus(Self.facts(model, isWanted: isWanted, asking: asking))
                #expect(status.isOn == isWanted, "\(model)")
            }
        }
    }

    @Test("On stays lit from the download through setting up and every failure", arguments: [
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
            let status = StemsSettingsStatus(Self.facts(nil, isWanted: isWanted, asking: Self.entry()))
            #expect(status == .notKnownYet)
            #expect(status.isOn == nil && status.text == nil && status.spokenValue == nil)
            #expect(!status.offersCancel && !status.offersTryAgain)
        }
    }

    @Test("A Mac that can't split stems has no section, whatever else is true", arguments: [
        nil, .notInstalled, .installed(version: "1"), .preparing, .failed(.other), .downloading(received: 1, total: 2),
    ] as [ModelInstallState?])
    func unsupportedHasNoSection(_ model: ModelInstallState?) {
        var facts = Self.facts(model, asking: Self.entry())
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

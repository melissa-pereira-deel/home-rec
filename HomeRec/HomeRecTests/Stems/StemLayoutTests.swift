//
//  StemLayoutTests.swift
//  HomeRecTests
//
//  Names, name limits, the format rule and the disk estimate. Planning is
//  pure, so most of these need no disk; the estimator is also checked against
//  files the real encoders write.
//

import Testing
import Foundation
import AVFoundation
@testable import HomeRec

struct StemLayoutTests {

    private let parent = URL(fileURLWithPath: "/Users/someone/Desktop", isDirectory: true)

    private func plan(
        _ mixName: String,
        format: AudioFormat = .wav,
        stems: [StemKind] = StemKind.standardSet,
        in directory: URL? = nil
    ) throws -> StemLayout {
        try StemLayout.plan(
            forMix: (directory ?? parent).appendingPathComponent(mixName),
            stems: stems,
            format: format
        )
    }

    /// Every name a layout can produce, as the file system will receive it.
    private func everyName(_ layout: StemLayout) -> [String] {
        (0...StemLayout.maximumCollisionSuffix).map { layout.folderName(collisionSuffix: $0) }
            + layout.stems.map(layout.fileName(for:))
    }

    /// A name's size as the kernel receives it (Foundation decomposes).
    private func storedSize(_ name: String) -> (bytes: Int, utf16: Int) {
        URL(fileURLWithPath: "/").appendingPathComponent(name).withUnsafeFileSystemRepresentation { pointer in
            let stored = String(cString: pointer!).dropFirst()
            return (stored.utf8.count, stored.utf16.count)
        }
    }

    // MARK: - Names

    struct NamingCase: Sendable, CustomTestStringConvertible {
        let mix: String
        let format: AudioFormat
        let folder: String
        let files: [String]
        var testDescription: String { "\(mix) (\(format))" }
    }

    static let namingCases: [NamingCase] = [
        NamingCase(
            mix: "recording_2026-12-17_10-00-00.wav", format: .wav,
            folder: "recording_2026-12-17_10-00-00 stems",
            files: ["vocals", "drums", "bass", "other"].map { "recording_2026-12-17_10-00-00 - \($0).wav" }
        ),
        NamingCase(
            mix: "recording_2026-12-17_10-00-00 (1).flac", format: .flac,
            folder: "recording_2026-12-17_10-00-00 (1) stems",
            files: ["vocals", "drums", "bass", "other"].map { "recording_2026-12-17_10-00-00 (1) - \($0).flac" }
        ),
        NamingCase(
            mix: "Band practice.m4a", format: .m4a,
            folder: "Band practice stems",
            files: ["vocals", "drums", "bass", "other"].map { "Band practice - \($0).wav" }
        ),
        NamingCase(
            mix: "take.final.wav", format: .wav,
            folder: "take.final stems",
            files: ["vocals", "drums", "bass", "other"].map { "take.final - \($0).wav" }
        ),
    ]

    @Test(arguments: namingCases)
    func namesFollowTheMixAndTheStemList(_ naming: NamingCase) throws {
        let layout = try plan(naming.mix, format: naming.format)

        #expect(layout.folderName(collisionSuffix: 0) == naming.folder)
        #expect(layout.folderName(collisionSuffix: 1) == naming.folder + " (1)")
        #expect(layout.folderName(collisionSuffix: 99) == naming.folder + " (99)")
        #expect(layout.stems.map(layout.fileName(for:)) == naming.files)
        #expect(layout.folderURL(collisionSuffix: 0) == parent.appendingPathComponent(naming.folder, isDirectory: true))
    }

    @Test func theStemListIsDataNotFourHardCodedNames() throws {
        let stems = try ["piano", "guitar", "lead-vocals"].map { try #require(StemKind(rawValue: $0)) }
        let layout = try plan("take.wav", stems: stems)
        #expect(layout.stems.map(layout.fileName(for:)) == [
            "take - piano.wav", "take - guitar.wav", "take - lead-vocals.wav",
        ])
    }

    @Test func everythingLivesInTheMixsOwnFolder() throws {
        let elsewhere = URL(fileURLWithPath: "/Volumes/Music/Old takes", isDirectory: true)
        let layout = try plan("recording_x.wav", in: elsewhere)

        #expect(layout.parentDirectory == elsewhere)
        #expect(layout.folderURL(collisionSuffix: 0).deletingLastPathComponent() == elsewhere)
        #expect(layout.temporaryDirectory.deletingLastPathComponent() == elsewhere)
        #expect(layout.temporaryFileURL(for: .vocals).deletingLastPathComponent() == layout.temporaryDirectory)
        #expect(layout.temporaryFileURL(for: .vocals).lastPathComponent == "recording_x - vocals.wav")
    }

    @Test func theTemporaryFolderIsHiddenAndNamedExactly() throws {
        let id = UUID()
        let layout = try StemLayout.plan(
            forMix: parent.appendingPathComponent("take.wav"), stems: StemKind.standardSet,
            format: .wav, temporaryID: id
        )
        #expect(layout.temporaryDirectory.lastPathComponent == ".homerec-stems-\(id.uuidString)")
        #expect(StemLayout.isTemporaryDirectoryName(layout.temporaryDirectory.lastPathComponent))
        // A fresh folder per attempt by default.
        #expect(try plan("take.wav").temporaryDirectory != plan("take.wav").temporaryDirectory)
    }

    @Test func planningTouchesNoDisk() throws {
        let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/deeper", isDirectory: true)
        let layout = try plan("take.wav", in: missing)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        #expect(!FileManager.default.fileExists(atPath: layout.temporaryDirectory.path))
    }

    @Test func planRefusesWhatItCannotName() throws {
        #expect(throws: StemLayoutError.ineligibleFormat) { try plan("take.mp3", format: .mp3) }
        #expect(throws: StemLayoutError.noStems) { try plan("take.wav", stems: []) }
        #expect(throws: StemLayoutError.duplicateStems) { try plan("take.wav", stems: [.vocals, .drums, .vocals]) }
        #expect(throws: StemLayoutError.invalidMixName) {
            try StemLayout.plan(forMix: URL(string: "https://example.com/take.wav")!, stems: StemKind.standardSet, format: .wav)
        }
    }

    // MARK: - The stems folder can never look like a recording

    /// `RecoveryScanner` lists the stems folder's own entry and rejects it only
    /// because `AudioFormat(rawValue: pathExtension)` fails. Every folder name
    /// ends in " stems" or " stems (n)", so whatever follows its last dot
    /// contains a space. Adversarial bases try to put an audio extension at the
    /// end anyway, including one where truncation stops right after ".wav".
    @Test func noFolderNameEverEndsInAnAudioExtension() throws {
        let truncatedRightAfterExtension = String(repeating: "a", count: 238) + ".wav" + "bbbbbbbbbb"
        let mixes = [
            "x.wav.wav", "x.WAV.flac", "x.m4a.m4a", "x.mp3.wav", "x..wav", "x.wav", "x..flac",
            "recording_2026-12-17_10-00-00.flac.wav", "x .wav.wav", "x.wav (1).wav",
            truncatedRightAfterExtension + ".wav",
        ]
        for mix in mixes {
            for format in AudioFormat.available {
                let layout = try plan(mix, format: format)
                #expect(layout.folderNamesNeverLookLikeAudio, "\(mix)")
                for suffix in 0...StemLayout.maximumCollisionSuffix {
                    // Exactly as RecoveryScanner computes it.
                    let folder = layout.folderURL(collisionSuffix: suffix)
                    let pathExtension = folder.pathExtension.lowercased()
                    #expect(AudioFormat(rawValue: pathExtension) == nil, "\(folder.lastPathComponent)")
                    #expect(!AudioFormat.allCases.map(\.fileExtension).contains(pathExtension))
                }
            }
        }
        // The truncation case really does cut right after ".wav".
        let cut = try plan(truncatedRightAfterExtension + ".wav")
        #expect(cut.baseName.hasSuffix(".wav"))
    }

    // MARK: - Name limits

    struct LimitCase: Sendable, CustomTestStringConvertible {
        let label: String
        let base: String
        let format: AudioFormat
        var testDescription: String { label }
    }

    static let limitCases: [LimitCase] = [
        LimitCase(label: "250 bytes of NFD é", base: String(repeating: "e\u{0301}", count: 84), format: .wav),
        LimitCase(label: "NFD é, FLAC", base: String(repeating: "e\u{0301}", count: 84), format: .flac),
        LimitCase(label: "NFC é, which the file system receives decomposed",
                  base: String(repeating: "\u{00E9}", count: 125), format: .wav),
        LimitCase(label: "emoji ZWJ families", base: String(repeating: "👨‍👩‍👧‍👦", count: 20), format: .flac),
        LimitCase(label: "flags and skin tones",
                  base: String(repeating: "🇫🇷👍🏽🏳️‍🌈", count: 30), format: .wav),
        LimitCase(label: "300 ASCII", base: String(repeating: "a", count: 300), format: .wav),
        LimitCase(label: "CJK", base: String(repeating: "録音", count: 60), format: .flac),
    ]

    @Test(arguments: limitCases)
    func everyNameFitsAndNoGraphemeIsSplit(_ limit: LimitCase) throws {
        let layout = try plan(limit.base + "." + limit.format.fileExtension, format: limit.format)

        for name in everyName(layout) {
            let size = storedSize(name)
            #expect(size.bytes <= 255, "\(size.bytes) bytes")
            #expect(size.utf16 <= 255, "\(size.utf16) UTF-16 units")
        }
        // A prefix of the original, cut between grapheme clusters.
        let original = Array(URL(fileURLWithPath: "/").appendingPathComponent(limit.base).lastPathComponent)
        let kept = Array(layout.baseName)
        #expect(!kept.isEmpty)
        try #require(kept.count < original.count, "this case is meant to need truncation")
        #expect(original.starts(with: kept))
        #expect(kept.allSatisfy { original.contains($0) })
        // And as long as it can be: one more grapheme would not fit.
        let oneMore = String(original[...kept.count])
        let longest = (oneMore + " - vocals.\(layout.fileFormat.fileExtension)")
        #expect(storedSize(longest).bytes > 255)
    }

    @Test func aNameThatFitsIsKeptWhole() throws {
        // 255 − " - vocals.wav" (13) = 242 bytes is the WAV budget.
        let exactly = String(repeating: "a", count: 242)
        #expect(try plan(exactly + ".wav").baseName == exactly)
        #expect(try plan(String(repeating: "a", count: 243) + ".wav").baseName == exactly)
        // FLAC's longest suffix is a byte longer.
        #expect(try plan(String(repeating: "a", count: 242) + ".flac", format: .flac).baseName.count == 241)
    }

    @Test func theBudgetFollowsTheLongestStemName() throws {
        let long = try #require(StemKind(rawValue: String(repeating: "s", count: 32)))
        let layout = try plan(String(repeating: "a", count: 300) + ".wav", stems: [.vocals, long])
        // " - " + 32 + ".wav" = 39 bytes, longer than the folder's " stems (99)".
        #expect(layout.baseName.count == 255 - 39)
        #expect(storedSize(layout.fileName(for: long)).bytes == 255)
    }

    @Test func aPathOverPathMaxIsRefused() throws {
        let component = String(repeating: "d", count: 200)
        var deep = URL(fileURLWithPath: "/", isDirectory: true)
        for _ in 0..<4 { deep.appendPathComponent(component, isDirectory: true) }   // ~804 bytes
        #expect(throws: Never.self) { try plan("take.wav", in: deep) }

        // The stem path inside "<base> stems (99)" crosses 1024 bytes.
        let base = String(repeating: "b", count: 100)
        #expect(throws: StemLayoutError.pathTooLong) { try plan(base + ".wav", in: deep) }
        // So does a short name in a deeper folder.
        deep.appendPathComponent(component, isDirectory: true)
        #expect(throws: StemLayoutError.pathTooLong) { try plan("take.wav", in: deep) }
    }

    // MARK: - Format rule

    @Test func stemFormatFollowsTheMix() {
        #expect(StemFileFormat.for(mix: .wav) == .wav16)
        #expect(StemFileFormat.for(mix: .flac) == .flac24)
        #expect(StemFileFormat.for(mix: .m4a) == .wav16)
        #expect(StemFileFormat.for(mix: .mp3) == nil)
        #expect(StemFileFormat.wav16.fileExtension == "wav")
        #expect(StemFileFormat.flac24.fileExtension == "flac")
        #expect(StemFileFormat.wav16.bitsPerSample == 16)
        #expect(StemFileFormat.flac24.bitsPerSample == 24)
    }

    // MARK: - Temporary folder names

    @Test func onlyTheExactPatternIsATemporaryFolderName() {
        let uuid = UUID().uuidString
        #expect(StemLayout.isTemporaryDirectoryName(".homerec-stems-\(uuid)"))
        #expect(StemLayout.isTemporaryDirectoryName(".homerec-stems-00000000-0000-0000-0000-000000000000"))

        let lookalikes = [
            ".homerec-stems-notauuid",
            ".homerec-stems-\(uuid.lowercased())",
            ".homerec-stems-\(uuid)x",
            ".homerec-stems-\(uuid) ",
            ".homerec-stems-\(uuid)/",
            ".homerec-stems-\(uuid.replacingOccurrences(of: "-", with: ""))",
            ".homerec-stems-{\(uuid)}",
            ".homerec-stems-",
            ".homerec-stems--\(uuid)",
            "x.homerec-stems-\(uuid)",
            "homerec-stems-\(uuid)",
            ".homerec-repair-\(uuid)",
            ".HOMEREC-STEMS-\(uuid)",
            ".homerec-stems-\(String(uuid.dropLast()))G",
            // Full-width digits look like hex but are not ASCII.
            ".homerec-stems-\(String(uuid.dropLast()))\u{FF10}",
            ".homerec-stems-\(String(uuid.dropLast()))0\u{0301}",
            "",
        ]
        for name in lookalikes {
            #expect(!StemLayout.isTemporaryDirectoryName(name), "\(name)")
        }
    }

    // MARK: - Disk estimate

    @Test func estimateForWAVStemsIsExact() {
        // 1 s at 48 kHz, stereo, four stems: 4 × (44 + 48 000 × 4).
        #expect(StemLayout.estimatedBytes(frames: 48_000, mixFormat: .wav, stemCount: 4, channelCount: 2) == 768_176)
        #expect(StemLayout.estimatedBytes(frames: 0, mixFormat: .wav, stemCount: 4, channelCount: 2) == 176)
    }

    @Test func estimateForM4ATakesIsWAVAtTheTakesOwnLength() {
        // 1 s of a 44.1 kHz M4A take, whose stems are 16-bit WAV.
        #expect(StemLayout.estimatedBytes(frames: 44_100, mixFormat: .m4a, stemCount: 4, channelCount: 2) == 705_776)
    }

    @Test func estimateForFLACStemsIsA24BitUpperBound() {
        // Per file: ⌈48 000 × 2 × 3 × 1.02⌉ + 4096 = 293 760 + 4096.
        #expect(StemLayout.estimatedBytes(frames: 48_000, mixFormat: .flac, stemCount: 4, channelCount: 2) == 1_191_424)
        // More than WAV: FLAC stems are 24-bit.
        let flac = StemLayout.estimatedBytes(frames: 48_000, mixFormat: .flac, stemCount: 4, channelCount: 2)!
        let wav = StemLayout.estimatedBytes(frames: 48_000, mixFormat: .wav, stemCount: 4, channelCount: 2)!
        #expect(flac > wav)
        // A short take is padded to the encoder's minimum: ⌈4608 × 6 × 1.02⌉ + 4096 = 28 201 + 4096.
        #expect(StemLayout.estimatedBytes(frames: 1, mixFormat: .flac, stemCount: 1, channelCount: 2) == 32_297)
        #expect(StemLayout.estimatedBytes(frames: 0, mixFormat: .flac, stemCount: 1, channelCount: 2) == 32_297)
    }

    @Test(arguments: [1, 2, 4, 6])
    func estimateScalesWithTheEnginesStemCount(_ stemCount: Int) throws {
        for format in AudioFormat.available {
            let one = try #require(StemLayout.estimatedBytes(frames: 96_000, mixFormat: format, stemCount: 1, channelCount: 2))
            #expect(StemLayout.estimatedBytes(frames: 96_000, mixFormat: format, stemCount: stemCount, channelCount: 2)
                    == one * Int64(stemCount))
        }
    }

    @Test func estimateRefusesIneligibleTakesAndNeverOverflows() throws {
        #expect(StemLayout.estimatedBytes(frames: 48_000, mixFormat: .mp3, stemCount: 4, channelCount: 2) == nil)
        #expect(StemLayout.estimatedBytes(frames: .max, mixFormat: .wav, stemCount: 4, channelCount: 2) == .max)
        #expect(StemLayout.estimatedBytes(frames: .max, mixFormat: .flac, stemCount: 4, channelCount: 2) == .max)
    }

    @Test func layoutEstimateUsesItsOwnFormatAndStems() throws {
        let stems = try ["a", "b"].map { try #require(StemKind(rawValue: $0)) }
        let flac = try plan("take.flac", format: .flac, stems: stems)
        #expect(flac.estimatedBytes(frames: 48_000, channelCount: 2)
                == StemLayout.estimatedBytes(frames: 48_000, mixFormat: .flac, stemCount: 2, channelCount: 2))
        let m4a = try plan("take.m4a", format: .m4a)
        #expect(m4a.estimatedBytes(frames: 44_100, channelCount: 2) == 705_776)
    }

    @MainActor
    @Test func wavHeaderSizeMatchesTheWriter() {
        #expect(StemLayout.wavHeaderBytes == Int64(WAVWriter.headerByteCount))
    }

    /// The estimate against what the real encoders write: exact for WAV, and
    /// an upper bound for FLAC even on full-scale white noise, which does not
    /// compress, including a take shorter than one FLAC packet.
    @Test func estimateHoldsForFilesTheRealEncodersWrite() throws {
        let directory = try StemLayoutFixtures.makeDirectory("estimate")
        defer { StemLayoutFixtures.remove(directory) }
        var random = SystemRandomNumberGenerator()

        for (format, frames) in [(AudioFormat.wav, 10_000), (.flac, 1), (.flac, 4_608), (.flac, 48_000)] {
            let url = directory.appendingPathComponent("\(frames).\(format.fileExtension)")
            let encoder = try format.makeEncoder()
            try encoder.createFile(at: url, sampleRate: StemLayoutFixtures.sampleRate, channels: 2)
            var written = 0
            while written < frames {
                let count = min(4_096, frames - written)
                try encoder.writeBuffer(SampleBufferFixtures.makePCMBuffer(
                    channels: 2, frames: count, sampleRate: StemLayoutFixtures.sampleRate, interleaved: false
                ) { _, _ in Float.random(in: -1...1, using: &random) })
                written += count
            }
            try encoder.finalize()

            let size = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64)
            let estimate = try #require(StemLayout.estimatedBytes(
                frames: Int64(frames), mixFormat: format, stemCount: 1, channelCount: 2
            ))
            if format == .wav {
                #expect(size == estimate)
            } else {
                #expect(size <= estimate, "\(frames) frames: \(size) > \(estimate)")
            }
        }
    }
}

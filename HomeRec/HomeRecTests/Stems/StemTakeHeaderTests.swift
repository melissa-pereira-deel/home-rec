//
//  StemTakeHeaderTests.swift
//  HomeRecTests
//
//  The stems queue reads a take's header with code of its own, because the
//  recovery detectors run on the main actor. The two must agree on every file,
//  so each row here is put to both.
//

import Foundation
import Testing
@testable import HomeRec

@MainActor
struct StemTakeHeaderTests {

    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        let format: AudioFormat
        let bytes: Data
        let isUnfinalized: Bool
        var testDescription: String { "\(format.rawValue): \(name)" }
    }

    private nonisolated static func wav(dataSize: UInt32, payload: Int, magic: String = "RIFF") -> Data {
        var bytes = Data(magic.utf8) + Data(count: 40)
        for shift in 0..<4 { bytes[40 + shift] = UInt8(truncatingIfNeeded: dataSize >> (8 * shift)) }
        return bytes + Data(repeating: 1, count: payload)
    }

    private nonisolated static func box(_ type: String, payload: Int, size: UInt32? = nil) -> Data {
        let size = size ?? UInt32(8 + payload)
        return Data((0..<4).map { UInt8(truncatingIfNeeded: size >> (24 - 8 * $0)) }) + Data(type.utf8) + Data(count: payload)
    }

    /// A box whose size is written in 64 bits.
    private nonisolated static func longBox(_ type: String, payload: Int, size: UInt64? = nil) -> Data {
        let size = size ?? UInt64(16 + payload)
        return box(type, payload: 0, size: 1)
            + Data((0..<8).map { UInt8(truncatingIfNeeded: size >> (56 - 8 * $0)) }) + Data(count: payload)
    }

    nonisolated static let rows: [Row] = [
        .init(name: "closed", format: .wav, bytes: wav(dataSize: 70_000, payload: 70_000), isUnfinalized: false),
        .init(name: "header behind the data", format: .wav, bytes: wav(dataSize: 900, payload: 1_000), isUnfinalized: true),
        .init(name: "header alone", format: .wav, bytes: wav(dataSize: 0, payload: 0), isUnfinalized: true),
        .init(name: "not a WAV", format: .wav, bytes: wav(dataSize: 1_000, payload: 1_000, magic: "RIFX"), isUnfinalized: true),
        .init(name: "empty", format: .wav, bytes: Data(), isUnfinalized: true),

        .init(name: "closed", format: .m4a, bytes: box("ftyp", payload: 20) + box("mdat", payload: 500) + box("moov", payload: 90), isUnfinalized: false),
        .init(name: "fragments", format: .m4a, bytes: box("ftyp", payload: 20) + box("moov", payload: 90) + box("moof", payload: 30) + box("mdat", payload: 500), isUnfinalized: true),
        .init(name: "a fragment after a 64-bit box", format: .m4a, bytes: box("ftyp", payload: 20) + longBox("mdat", payload: 500) + box("moof", payload: 30), isUnfinalized: true),
        .init(name: "a 64-bit box too small to be one", format: .m4a, bytes: longBox("mdat", payload: 50, size: 15) + box("moof", payload: 30), isUnfinalized: false),
        .init(name: "a box that runs to the end", format: .m4a, bytes: box("mdat", payload: 50, size: 0) + box("moof", payload: 30), isUnfinalized: false),
        .init(name: "a box longer than the file", format: .m4a, bytes: box("mdat", payload: 50, size: 5_000) + box("moof", payload: 30), isUnfinalized: false),
        .init(name: "\"moof\" inside a box", format: .m4a, bytes: box("mdat", payload: 0, size: 24) + Data("moofmoofmoofmoof".utf8), isUnfinalized: false),

        .init(name: "closed", format: .flac, bytes: Data("fLaC".utf8) + Data(repeating: 3, count: 100), isUnfinalized: false),
        .init(name: "blank stream information", format: .flac, bytes: Data("fLaC".utf8) + Data(count: 38) + Data(repeating: 3, count: 100), isUnfinalized: true),
        .init(name: "cut short", format: .flac, bytes: Data("fLaC".utf8) + Data(repeating: 3, count: 37), isUnfinalized: true),
        .init(name: "not a FLAC", format: .flac, bytes: Data("OggS".utf8) + Data(repeating: 3, count: 100), isUnfinalized: true),

        .init(name: "never ours", format: .mp3, bytes: Data("ID3".utf8), isUnfinalized: false),
    ]

    /// What the recovery detector makes of it; a file it can't read counts as
    /// unfinalized.
    private func recoverysAnswer(_ url: URL, _ format: AudioFormat) -> Bool {
        guard let recovery = format.recovery else { return false }
        return (try? recovery.isUnfinalized(at: url)) != false
    }

    @Test("The header check gives the recovery detectors' answer", arguments: rows)
    func agreesWithRecovery(_ row: Row) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stems-header-\(UUID().uuidString).\(row.format.fileExtension)", isDirectory: false)
        try row.bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(StemTakeHeader.isUnfinalized(atPath: url.path, format: row.format) == row.isUnfinalized)
        #expect(recoverysAnswer(url, row.format) == row.isUnfinalized)
    }

    @Test("It tells the app's own finished WAV from a crashed one, and refuses a file it can't open")
    func realFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stems-header-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pair = try StemsWAVFixtures.makeFinalizedAndCrashed(in: dir)
        #expect(!StemTakeHeader.isUnfinalized(atPath: pair.finalized.path, format: .wav))
        #expect(StemTakeHeader.isUnfinalized(atPath: pair.crashed.path, format: .wav))
        for format in [AudioFormat.wav, .m4a, .flac] {
            #expect(StemTakeHeader.isUnfinalized(atPath: dir.path + "/missing", format: format))
        }
    }
}

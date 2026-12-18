//
//  StemLayoutFixtures.swift
//  HomeRecTests
//
//  Real-disk fixtures for the stem layout, commit, sweep and Recovery tests.
//
//  Audio files are generated at runtime by the REAL encoders, as in
//  `AudioFileRecoveryTests`: a "crash snapshot" is the file copied aside while
//  its encoder is still open, which is byte for byte what a force-quit leaves.
//  The recipe is repeated here rather than shared because this item may only
//  add files; `AudioFileRecoveryTests.makePair` is the original.
//

import Foundation
import AVFoundation
import CryptoKit
@testable import HomeRec

nonisolated enum StemLayoutFixtures {

    static let sampleRate: Double = 48_000
    static let channels = 2
    static let framesPerBuffer = 1_024
    /// Comfortably more than one FLAC packet (4608 frames), and not a multiple
    /// of `WAVWriter.headerUpdateInterval` (32), so a WAV snapshot's header
    /// lags its data and reads as unfinalized.
    static let crashBufferCount = 120

    /// A fresh, empty directory. Returned with symbolic links resolved
    /// (`/private/var/…`, by `realpath`; `resolvingSymlinksInPath` would strip
    /// `/private`), the spelling directory listings use.
    static func makeDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stems-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let real = realpath(url.path, nil) else { return url }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    static func buffer(_ index: Int, frames: Int = framesPerBuffer, sampleRate: Double = sampleRate) -> AVAudioPCMBuffer {
        SampleBufferFixtures.makePCMBuffer(
            channels: channels, frames: frames, sampleRate: sampleRate, interleaved: false
        ) { channel, frame in
            let n = index * frames + frame
            let value = Float(sin(Double(n) * 0.02)) * 0.4
            return channel == 0 ? value : -value * 0.5
        }
    }

    /// Writes and finalizes a file of `bufferCount` buffers.
    static func writeFinalized(_ format: AudioFormat, to url: URL, bufferCount: Int = 8) async throws {
        let encoder = try format.makeEncoder()
        try encoder.createFile(at: url, sampleRate: sampleRate, channels: channels)
        for index in 0..<bufferCount { try encoder.writeBuffer(buffer(index)) }
        try await encoder.finalizeAndWaitForClose()
    }

    /// Leaves at `url` what a crash in the middle of writing it would: the file
    /// copied while its encoder is still open. WAV and FLAC only (an M4A
    /// snapshot needs a real-time wait for its fragment interval).
    static func writeUnfinalized(_ format: AudioFormat, to url: URL) throws {
        precondition(format == .wav || format == .flac, "WAV and FLAC only")
        let scratch = try makeDirectory("live")
        defer { remove(scratch) }
        let live = scratch.appendingPathComponent("live.\(format.fileExtension)")

        let encoder = try format.makeEncoder()
        try encoder.createFile(at: live, sampleRate: sampleRate, channels: channels)
        for index in 0..<crashBufferCount { try encoder.writeBuffer(buffer(index)) }
        try FileManager.default.copyItem(at: live, to: url)
        try? encoder.finalize()
    }

    /// The non-hidden names directly inside `directory`, what a user sees.
    static func visibleNames(in directory: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.filter { !$0.hasPrefix(".") })
    }

    /// Every name directly inside `directory`, hidden ones included.
    static func allNames(in directory: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
    }

    /// Every item under `url` (itself included) by relative path: its type, and
    /// a file's bytes. Two equal snapshots mean nothing was added, removed,
    /// replaced or rewritten.
    static func snapshot(of url: URL) -> [String: String] {
        var result: [String: String] = [:]
        func visit(_ item: URL, _ relative: String) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: item.path)
            let type = attributes?[.type] as? FileAttributeType
            switch type {
            case .typeDirectory?:
                result[relative] = "dir"
                for name in (try? FileManager.default.contentsOfDirectory(atPath: item.path)) ?? [] {
                    visit(item.appendingPathComponent(name), relative + "/" + name)
                }
            case .typeRegular?:
                let data = (try? Data(contentsOf: item)) ?? Data()
                result[relative] = "file:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            case .typeSymbolicLink?:
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: item.path)) ?? "?"
                result[relative] = "link:\(target)"
            default:
                result[relative] = "missing"
            }
        }
        visit(url, "")
        return result
    }

    /// A small foreign folder: something the user put there.
    static func makeForeignFolder(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data("the user's notes".utf8).write(to: url.appendingPathComponent("notes.txt"))
    }

    static func request(for mix: URL, frames: Int64) -> SeparationRequest {
        SeparationRequest(mixURL: mix, frameCount: frames, sampleRate: sampleRate, channelCount: channels)
    }
}

/// A stand-in for h2's writer, just enough to put real stem files where the
/// layout says: one encoder per stem in the temporary folder, fed from an
/// engine's blocks. Owned by one task, like the encoders it drives.
final class LayoutDrivenStemWriter {
    let layout: StemLayout
    private var encoders: [StemKind: any AudioFileEncoder] = [:]

    /// Creates the temporary folder and one open file per stem.
    init(layout: StemLayout) throws {
        self.layout = layout
        try layout.createTemporaryDirectory()
        for stem in layout.stems {
            let encoder = try layout.fileFormat.encoderFormat.makeEncoder()
            try encoder.createFile(
                at: layout.temporaryFileURL(for: stem),
                sampleRate: StemLayoutFixtures.sampleRate,
                channels: StemLayoutFixtures.channels
            )
            encoders[stem] = encoder
        }
    }

    func write(_ block: StemBlock) throws {
        for stem in layout.stems {
            guard let channels = block.samples[stem], let encoder = encoders[stem] else { continue }
            let buffer = SampleBufferFixtures.makePCMBuffer(
                channels: block.channelCount, frames: block.frameCount,
                sampleRate: block.sampleRate, interleaved: false
            ) { channel, frame in channels[channel][frame] }
            try encoder.writeBuffer(buffer)
        }
    }

    func finalize() throws {
        for stem in layout.stems { try encoders[stem]?.finalize() }
        encoders = [:]
    }
}

//
//  StemRenderFixtures.swift
//  HomeRecTests
//
//  Shared pieces for the stem writer and render-job tests: real mixes written
//  by the real take encoders, a request measured from them the way the queue
//  will measure it, readers for the stems that come back, and encoders that
//  fail or corrupt on cue.
//

import Testing
import Foundation
import AVFoundation
import os
@testable import HomeRec

nonisolated enum StemRenderFixtures {

    /// A finished take of `seconds` in `format`, written by the format's own
    /// encoder into `directory`, and the request the queue would build for it
    /// (`AVAudioFile(forReading:)`'s length, rate and channel count).
    static func makeMix(
        _ format: AudioFormat,
        in directory: URL,
        name: String = "recording_X",
        seconds: Double = 0.5
    ) async throws -> (url: URL, request: SeparationRequest) {
        let url = directory.appendingPathComponent("\(name).\(format.fileExtension)")
        let buffers = Int((seconds * StemLayoutFixtures.sampleRate / Double(StemLayoutFixtures.framesPerBuffer)).rounded(.up))
        try await StemLayoutFixtures.writeFinalized(format, to: url, bufferCount: buffers)
        return (url, try request(forMix: url))
    }

    static func request(forMix url: URL) throws -> SeparationRequest {
        let file = try AVAudioFile(forReading: url)
        return SeparationRequest(
            mixURL: url,
            frameCount: file.length,
            sampleRate: file.processingFormat.sampleRate,
            channelCount: Int(file.processingFormat.channelCount)
        )
    }

    /// A request for a mix that does not need to exist: the fake engine never
    /// reads it, and the writer only uses its folder.
    static func request(mixIn directory: URL, frames: Int64, rate: Double = 48_000, channels: Int = 2) -> SeparationRequest {
        SeparationRequest(
            mixURL: directory.appendingPathComponent("recording_X.wav"),
            frameCount: frames,
            sampleRate: rate,
            channelCount: channels
        )
    }

    /// The layout as the runner hands it to a render: planned for the mix,
    /// its temporary folder created and empty. The folder is the caller's; a
    /// render writes inside it and never creates or removes it.
    static func layout(for request: SeparationRequest, format: AudioFormat, stems: [StemKind] = StemKind.standardSet) throws -> StemLayout {
        let layout = try StemLayout.plan(forMix: request.mixURL, stems: stems, format: format)
        try layout.createTemporaryDirectory()
        return layout
    }

    /// What a render that ended early leaves in `directory`, besides `others`:
    /// the caller's temporary folder, still there and empty, and nothing else.
    static func leavesOnlyAnEmptyTemporaryFolder(in directory: URL, besides others: Set<String> = []) -> Bool {
        let names = StemLayoutFixtures.allNames(in: directory).subtracting(others)
        guard names.count == 1, let name = names.first, StemLayout.isTemporaryDirectoryName(name) else { return false }
        return StemLayoutFixtures.allNames(in: directory.appendingPathComponent(name)).isEmpty
    }

    /// The folder's inode, so a test can tell "the same folder" from "a folder
    /// of the same name made again".
    static func fileNumber(of url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? UInt64
    }

    /// Free space that comfortably passes every check.
    static let plentyOfSpace: StemRenderJob.AvailableBytes = { _ in Int64(1) << 50 }

    /// `[channel][frame]` of a stem file, decoded to Float32.
    static func read(_ url: URL) throws -> [[Float]] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channels = try #require(buffer.floatChannelData)
        return (0..<Int(file.processingFormat.channelCount)).map { channel in
            Array(UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength)))
        }
    }

    /// The 16-bit codes of a WAV stem, frame-major, read from the file's bytes.
    static func pcm16Codes(_ url: URL) throws -> [Int16] {
        let data = try Data(contentsOf: url)
        return data.dropFirst(Int(StemLayout.wavHeaderBytes)).withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Int16.self))
        }
    }

    /// `(bitsPerSample, sampleRate)` from a WAV header.
    static func wavHeader(_ url: URL) throws -> (bits: Int, rate: Int) {
        let data = try Data(contentsOf: url)
        let bytes = [UInt8](data.prefix(44))
        let rate = Int(bytes[24]) | Int(bytes[25]) << 8 | Int(bytes[26]) << 16 | Int(bytes[27]) << 24
        return (Int(bytes[34]) | Int(bytes[35]) << 8, rate)
    }

    /// `(bitsPerSample, sampleRate, totalFrames)` from a FLAC file's STREAMINFO,
    /// which the format requires to be the first metadata block.
    static func flacStreamInfo(_ url: URL) throws -> (bits: Int, rate: Int, frames: Int64) {
        let bytes = [UInt8](try Data(contentsOf: url).prefix(42))
        guard bytes.count == 42, bytes[0...3] == [0x66, 0x4C, 0x61, 0x43], bytes[4] & 0x7F == 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let info = Array(bytes[8...])
        let rate = Int(info[10]) << 12 | Int(info[11]) << 4 | Int(info[12]) >> 4
        let bits = (Int(info[12] & 0x01) << 4 | Int(info[13]) >> 4) + 1
        var frames = Int64(info[13] & 0x0F)
        for byte in info[14...17] { frames = frames << 8 | Int64(byte) }
        return (bits, rate, frames)
    }

    /// RMS ratio in dB of `reference` to `reference − actual`.
    static func snr(_ reference: [Float], _ actual: [Float]) -> Double {
        precondition(reference.count == actual.count)
        var signal = 0.0, noise = 0.0
        for (r, a) in zip(reference, actual) {
            signal += Double(r) * Double(r)
            noise += (Double(r) - Double(a)) * (Double(r) - Double(a))
        }
        return 10 * log10(signal / max(noise, .leastNonzeroMagnitude))
    }

    /// What the fake engine emits for `stem` at `outputGain`, `[channel][frame]`,
    /// computed exactly as the fake computes it.
    static func expectedStem(
        _ stem: StemKind,
        script: FakeSeparationEngine.Script,
        request: SeparationRequest,
        outputGain: Float = 1
    ) -> [[Float]] {
        let mix = FakeSeparationEngine.syntheticMix(request, startFrame: 0, frameCount: Int(request.frameCount))
        let gain = (script.gains[stem] ?? 0) * outputGain
        return mix.map { $0.map { $0 * gain } }
    }

    /// Whether `engine` accepts a new run's first pull right now, rather than
    /// refusing it as `.busy` because an earlier run is still active.
    static func engineAcceptsNewRun(_ engine: FakeSeparationEngine) async -> Bool {
        let run = engine.separate(SeparationRequest(
            mixURL: URL(fileURLWithPath: "/nonexistent/probe.wav"), frameCount: 8, sampleRate: 48_000, channelCount: 2
        ))
        var iterator = run.makeAsyncIterator()
        do {
            _ = try await iterator.next()
            await run.cancel()
            return true
        } catch {
            await run.cancel()
            return false
        }
    }
}

// MARK: - Scripted encoders

/// Wraps a real encoder and fails or corrupts on cue, so a test can prove what
/// the render job does when a disk misbehaves.
nonisolated final class ScriptedStemEncoder: AudioFileEncoder {

    struct Script: Sendable {
        /// Throw from `createFile`.
        var failCreate = false
        /// Throw from the `writeBuffer` call with this zero-based index.
        var failWrite: Int?
        /// Throw from `finalize`, after the real one ran.
        var failFinalize = false
        /// After a successful finalize, cut this many bytes off the file's end.
        var truncateBytes = 0
    }

    private let inner: any AudioFileEncoder
    var createdFile: RecordingDrag? { inner.createdFile }
    private let script: Script
    private var url: URL?
    private var writes = 0

    init(inner: any AudioFileEncoder, script: Script) {
        self.inner = inner
        self.script = script
    }

    struct Failure: Error {}

    func createFile(at url: URL, sampleRate: Double, channels: Int) throws {
        if script.failCreate { throw Failure() }
        self.url = url
        try inner.createFile(at: url, sampleRate: sampleRate, channels: channels)
    }

    func writeBuffer(_ buffer: AVAudioPCMBuffer) throws {
        defer { writes += 1 }
        if script.failWrite == writes { throw Failure() }
        try inner.writeBuffer(buffer)
    }

    func finalize() throws {
        try inner.finalize()
        if script.failFinalize { throw Failure() }
        if script.truncateBytes > 0, let url {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            try handle.truncate(atOffset: size - UInt64(script.truncateBytes))
        }
    }

    /// A factory whose first encoder follows `script` and whose others are
    /// plain, so exactly one stem misbehaves.
    static func factory(firstEncoder script: Script) -> StemRenderJob.EncoderFactory {
        let made = OSAllocatedUnfairLock(initialState: 0)
        return { format in
            let index = made.withLock { count -> Int in
                defer { count += 1 }
                return count
            }
            let inner = StemWriter.defaultEncoder(for: format)
            return index == 0 ? ScriptedStemEncoder(inner: inner, script: script) : inner
        }
    }
}

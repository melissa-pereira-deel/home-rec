//
//  Separate.swift
//  StemsSpike
//
//  `stems-spike separate`: one real audio file through the same pipeline the
//  measurements use, written as one WAV per stem. It serves two purposes: the
//  Swift path's output can be scored against PyTorch, and two models can be
//  listened to on the same recording.
//
//  Input is anything AVAudioFile reads (WAV, FLAC, M4A), converted to 44.1 kHz
//  stereo. Stems are written as 32-bit float at 44.1 kHz, so nothing clips.
//

import AVFAudio
import Foundation

enum SeparateError: Error, CustomStringConvertible {
    case unreadable(String)
    case empty

    var description: String {
        switch self {
        case .unreadable(let why): return "unreadable audio: \(why)"
        case .empty: return "empty audio"
        }
    }
}

/// Decodes up to `limitSeconds` of a file to 44.1 kHz stereo; also returns the file's full length in seconds.
func loadTrack(_ url: URL, limitSeconds: Double?) throws -> (track: LoadedTrack, fileSeconds: Double) {
    let file: AVAudioFile
    do {
        file = try AVAudioFile(forReading: url)
    } catch {
        throw SeparateError.unreadable("\(error.localizedDescription)")
    }
    let source = file.processingFormat
    let fileSeconds = Double(file.length) / source.sampleRate
    guard file.length > 0 else { throw SeparateError.empty }
    let wanted = min(file.length, limitSeconds.map { AVAudioFramePosition($0 * source.sampleRate) } ?? file.length)
    guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(wanted)) else {
        throw SeparateError.unreadable("no buffer")
    }
    // One read may return less than asked for with compressed files.
    let block = AVAudioFrameCount(1 << 20)
    guard let piece = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: block) else {
        throw SeparateError.unreadable("no buffer")
    }
    while input.frameLength < AVAudioFrameCount(wanted), file.framePosition < file.length {
        do {
            try file.read(into: piece, frameCount: min(block, AVAudioFrameCount(wanted) - input.frameLength))
        } catch {
            throw SeparateError.unreadable("\(error.localizedDescription)")
        }
        if piece.frameLength == 0 { break }
        for channel in 0..<Int(source.channelCount) {
            (input.floatChannelData![channel] + Int(input.frameLength))
                .update(from: piece.floatChannelData![channel], count: Int(piece.frameLength))
        }
        input.frameLength += piece.frameLength
    }
    guard input.frameLength > 0 else { throw SeparateError.empty }

    var samples = input
    if source.sampleRate != 44_100 {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: source.channelCount),
              let converter = AVAudioConverter(from: source, to: format)
        else { throw SeparateError.unreadable("cannot convert \(source)") }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        let capacity = AVAudioFrameCount(Double(input.frameLength) * 44_100 / source.sampleRate) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw SeparateError.unreadable("no buffer")
        }
        nonisolated(unsafe) var handed = false
        nonisolated(unsafe) let whole = input
        var problem: NSError?
        converter.convert(to: output, error: &problem) { _, status in
            if handed { status.pointee = .endOfStream; return nil }
            handed = true
            status.pointee = .haveData
            return whole
        }
        if let problem { throw SeparateError.unreadable(problem.localizedDescription) }
        samples = output
    }
    let count = Int(samples.frameLength)
    let left = Array(UnsafeBufferPointer(start: samples.floatChannelData![0], count: count))
    let right = samples.format.channelCount > 1
        ? Array(UnsafeBufferPointer(start: samples.floatChannelData![1], count: count)) : left
    guard (left.allSatisfy(\.isFinite) && right.allSatisfy(\.isFinite)) else {
        throw SeparateError.unreadable("it holds invalid samples")
    }
    return (LoadedTrack(left: left, right: right), fileSeconds)
}

/// Collects one stem's two channels, which arrive one after the other, and appends them to a WAV.
private final class StemWriter {
    private let file: AVAudioFile
    private let format: AVAudioFormat
    private var left: [Float] = []

    init(_ url: URL) throws {
        format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func append(channel: Int, _ samples: UnsafeBufferPointer<Float>) throws {
        guard channel == 1 else { left = Array(samples); return }
        guard !samples.isEmpty else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        left.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        buffer.floatChannelData![1].update(from: samples.baseAddress!, count: samples.count)
        try file.write(from: buffer)
    }
}

/// `separate --model <package or .mlmodelc> --in <audio> --out <folder> [--overlap X] [--target-rms dBFS]
///  [--units U] [--limit-seconds S]`
func runSeparate(_ args: Arguments) async throws {
    let modelURL = URL(fileURLWithPath: try args.string("model"))
    let out = URL(fileURLWithPath: try args.string("out"))
    let limit = try args.double("limit-seconds", default: 0)
    let (track, fileSeconds) = try loadTrack(URL(fileURLWithPath: try args.string("in")),
                                             limitSeconds: limit > 0 ? limit : nil)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    // What the models were given, so a listener compares stems with exactly that.
    let mixWriter = try StemWriter(out.appendingPathComponent("mix.wav"))
    try track.left.withUnsafeBufferPointer { try mixWriter.append(channel: 0, $0) }
    try track.right.withUnsafeBufferPointer { try mixWriter.append(channel: 1, $0) }
    var compiled = modelURL
    if modelURL.pathExtension == "mlpackage" { compiled = try await MLModelCompiler.compile(modelURL) }
    defer { if compiled != modelURL { try? FileManager.default.removeItem(at: compiled) } }
    tuning = Set((args.values["tune"] ?? "").split(separator: ",").map(String.init))
    let writers = try ["drums", "bass", "other", "vocals"].map { try StemWriter(out.appendingPathComponent("\($0).wav")) }
    let options = PipelineOptions(
        minutes: 0, master: .normal, units: Units(rawValue: args.values["units"] ?? "cpuAndGPU") ?? .cpuAndGPU,
        useBackings: true, drainPools: true, windowMinutes: 1_000, leakMBPerSegment: 0,
        overlap: args.values["overlap"].flatMap(Double.init),
        targetRMSDBFS: args.values["target-rms"].flatMap(Double.init))
    let result = try await runPipeline(compiledModel: compiled, options: options, track: track,
                                       sink: { stem, channel, samples in
                                           try writers[stem].append(channel: channel, samples)
                                       }, log: { _ in })
    let summary: [String: Any] = [
        "fileSeconds": fileSeconds, "separatedSeconds": result.audioSeconds, "frames": result.frames,
        "secondsTaken": result.predictSeconds + result.overheadSeconds,
        "peakFootprintMB": Double(result.footprint.ledgerPeakBytes) / 1_048_576,
        "mixPeakDBFS": result.mixPeakDBFS.isFinite ? result.mixPeakDBFS : -999,
    ]
    let data = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: out.appendingPathComponent("separate.json"))
}

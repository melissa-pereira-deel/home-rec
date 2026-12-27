//
//  StemRenderJobTests.swift
//  HomeRecTests
//
//  The render job end to end on real files, with the fake engine: the format
//  each take format gets, exact lengths, stems that sum back to the mix, and
//  progress that never goes down.
//
//  Clipping, the disk guard and every early exit have their own suites
//  (`StemClippingTests`, `StemRenderSafetyTests`).
//

import Testing
import Foundation
import AVFoundation
import os
@testable import HomeRec

struct StemRenderJobTests {

    // MARK: Formats and lengths

    struct FormatCase: Sendable, CustomTestStringConvertible {
        let take: AudioFormat
        let stemFormat: StemFileFormat
        let rate: Double
        let bits: Int
        var testDescription: String { take.rawValue }
    }

    /// Exhaustive over the formats a take can be recorded in.
    static let formatCases: [FormatCase] = AudioFormat.available.map { take in
        switch take {
        case .wav: FormatCase(take: take, stemFormat: .wav16, rate: 48_000, bits: 16)
        case .flac: FormatCase(take: take, stemFormat: .flac24, rate: 48_000, bits: 24)
        case .m4a: FormatCase(take: take, stemFormat: .wav16, rate: 44_100, bits: 16)
        case .mp3: preconditionFailure("MP3 takes have no encoder, so no stems")
        }
    }

    @Test(arguments: formatCases)
    func eachTakeFormatGetsItsStemFormatAtTheMixLengthAndRate(_ format: FormatCase) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("format")
        defer { StemLayoutFixtures.remove(directory) }
        let (mixURL, request) = try await StemRenderFixtures.makeMix(format.take, in: directory)
        #expect(request.sampleRate == format.rate)
        let engine = FakeSeparationEngine()
        let layout = try StemRenderFixtures.layout(for: request, format: format.take, stems: engine.stems)
        #expect(layout.fileFormat == format.stemFormat)

        let result = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: layout, ditherSeed: 1)

        #expect(result.prepared.layout == layout)
        #expect(result.outputGain == 1)
        #expect(result.engineRuns == 1)
        #expect(result.clampedSamples == 0)
        let names = try FileManager.default.contentsOfDirectory(atPath: layout.temporaryDirectory.path)
        #expect(Set(names) == Set(layout.stems.map(layout.fileName(for:))))
        for stem in layout.stems {
            let url = layout.temporaryFileURL(for: stem)
            let file = try AVAudioFile(forReading: url)
            #expect(file.length == request.frameCount, "\(stem)")
            #expect(file.fileFormat.sampleRate == format.rate)
            #expect(file.fileFormat.channelCount == 2)
            switch format.stemFormat {
            case .wav16:
                let header = try StemRenderFixtures.wavHeader(url)
                #expect(header.bits == format.bits)
                #expect(header.rate == Int(format.rate))
                let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)
                #expect(size.int64Value == 44 + request.frameCount * 4)
            case .flac24:
                let info = try StemRenderFixtures.flacStreamInfo(url)
                #expect(info.bits == format.bits)
                #expect(info.rate == Int(format.rate))
                #expect(info.frames == request.frameCount)
            }
        }
        // Nothing beside the mix but the hidden folder: commit is the queue's.
        #expect(StemLayoutFixtures.visibleNames(in: directory) == [mixURL.lastPathComponent])
    }

    // MARK: Sum back to the mix

    /// The fake's stems sum to its mix. Decoded and summed, the files must
    /// too, to within what quantisation allows: 16-bit TPDF leaves 1/4 LSB² of
    /// noise per stem (measured 80.7 dB here), 24-bit rounding far less
    /// (measured 134.4 dB). Each bar is at least 10 dB under what was
    /// measured, the margin rule for these oracles; a lost, swapped or
    /// mis-scaled stem lands tens of dB lower.
    @Test(arguments: [(AudioFormat.wav, 70.0), (.flac, 120.0)])
    func decodedStemsSumBackToTheMix(_ format: AudioFormat, minimumSNR: Double) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("sum")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 30_000)
        let engine = FakeSeparationEngine()
        let layout = try StemRenderFixtures.layout(for: request, format: format)
        _ = try await StemRenderJob(engine: engine, availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: layout, ditherSeed: 3)

        let mix = FakeSeparationEngine.syntheticMix(request, startFrame: 0, frameCount: Int(request.frameCount))
        var sum = Array(repeating: Array(repeating: Float(0), count: Int(request.frameCount)), count: 2)
        for stem in layout.stems {
            let decoded = try StemRenderFixtures.read(layout.temporaryFileURL(for: stem))
            for channel in 0..<2 {
                for frame in 0..<Int(request.frameCount) { sum[channel][frame] += decoded[channel][frame] }
            }
        }
        for channel in 0..<2 {
            let snr = StemRenderFixtures.snr(mix[channel], sum[channel])
            #expect(snr >= minimumSNR, "channel \(channel): \(snr) dB")
        }
    }

    // MARK: Progress

    @Test func progressRisesToOneWithoutEverGoingDown() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("progress")
        defer { StemLayoutFixtures.remove(directory) }
        let request = StemRenderFixtures.request(mixIn: directory, frames: 20_000)
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 2_000
        let reports = OSAllocatedUnfairLock(initialState: [Double]())
        _ = try await StemRenderJob(engine: FakeSeparationEngine(script: script), availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), ditherSeed: 1,
                 onProgress: { value in reports.withLock { $0.append(value) } })

        let values = reports.withLock { $0 }
        #expect(values.first == 0)
        #expect(values.last == 1)
        #expect(values == values.sorted())
        #expect(Set(values).count == values.count, "no repeated reports")
        // One per block, plus the start: a bar that moves, not one that jumps.
        #expect(values.count == 11)
    }

    @Test func progressMapping() {
        let reports = OSAllocatedUnfairLock(initialState: [Double]())
        var progress = StemRenderProgress { value in reports.withLock { $0.append(value) } }
        progress.engineReported(0)
        progress.engineReported(0.25)
        // Pass A passes the ceiling at a quarter: the rest of pass A (0.75)
        // and a whole re-run (1) share the remaining 0.75.
        progress.addPass()
        progress.engineReported(1)
        progress.nextPass()
        progress.engineReported(0)
        progress.engineReported(0.5)
        progress.engineReported(0.4)   // never backwards
        progress.engineReported(1)
        progress.finished()

        let p1 = 0.25 + 0.75 * 0.75 / 1.75
        let expected = [0, 0.25, p1, p1 + (1 - p1) * 0.5, 1]
        let values = reports.withLock { $0 }
        #expect(values.count == expected.count)
        for (value, want) in zip(values, expected) { #expect(abs(value - want) < 1e-12) }
    }

    // MARK: Threading

    /// Records the dispatch queue of every call it sees, and forwards to the
    /// real encoder.
    private final class QueueProbeEncoder: AudioFileEncoder {
        private let inner: any AudioFileEncoder
        var createdFile: RecordingDrag? { inner.createdFile }
        private let labels: OSAllocatedUnfairLock<[String]>

        init(inner: any AudioFileEncoder, labels: OSAllocatedUnfairLock<[String]>) {
            self.inner = inner
            self.labels = labels
        }

        private func note() {
            let label = String(cString: __dispatch_queue_get_label(nil))
            labels.withLock { $0.append(label) }
        }

        func createFile(at url: URL, sampleRate: Double, channels: Int) throws {
            note()
            try inner.createFile(at: url, sampleRate: sampleRate, channels: channels)
        }

        func writeBuffer(_ buffer: AVAudioPCMBuffer) throws {
            note()
            try inner.writeBuffer(buffer)
        }

        func finalize() throws {
            note()
            try inner.finalize()
        }
    }

    /// Every blocking call (create, write, finalize, the free-space reads),
    /// across a clipping pass A and its re-run, happens on the writer's own
    /// serial queue, never on a concurrency-pool thread.
    @Test func everyBlockingCallRunsOnTheWritersQueue() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("queue")
        defer { StemLayoutFixtures.remove(directory) }
        var script = FakeSeparationEngine.Script()
        script.gains = [.vocals: 0.4, .drums: 3.2, .bass: 0.2, .other: 0.1]
        script.blockFrames = 2_000
        let request = StemRenderFixtures.request(mixIn: directory, frames: 10_000)
        let labels = OSAllocatedUnfairLock(initialState: [String]())
        let spaceLabels = OSAllocatedUnfairLock(initialState: [String]())

        let result = try await StemRenderJob(
            engine: FakeSeparationEngine(script: script),
            availableBytes: { _ in
                let label = String(cString: __dispatch_queue_get_label(nil))
                spaceLabels.withLock { $0.append(label) }
                return Int64(1) << 50
            },
            diskCheckIntervalBytes: 0,
            encoderFactory: { QueueProbeEncoder(inner: StemWriter.defaultEncoder(for: $0), labels: labels) }
        ).run(request, layout: try StemRenderFixtures.layout(for: request, format: .wav), ditherSeed: 1)

        #expect(result.engineRuns == 2)
        let seen = labels.withLock { $0 }
        let space = spaceLabels.withLock { $0 }
        #expect(seen.count >= 8 + 20, "both passes' creates, the re-run's writes and finalizes")
        #expect(space.count >= 2)
        #expect(Set(seen + space) == [StemWriterQueue.label])
    }
}

//
//  StagedStandIn.swift
//  HomeRecTests
//
//  The Swift half of `standin-staged` (`tools/stems/python/make_fixtures.py`): a
//  second family of model, registered by the tests and never by the app. It
//  differs from HTDemucs in everything a family may differ in: spectrogram in
//  and out with no waveform, its own framing and frame count, a loudness target
//  instead of the track's mean and deviation, 50 % overlap, and three stages in
//  one Core ML pipeline.
//
//  The constants must change together with the script's `STAGED_…`.
//

import Foundation
@testable import HomeRec

nonisolated enum StagedStandIn {
    static let id = "standin-staged-v1"
    static let segmentFrames = 11_025
    static let targetRMSDBFS = -20.0
    /// What the model multiplies its input by, per source; the sum is 1.
    static let gains: [StemKind: Double] = [.drums: 0.25, .bass: 0.375, .other: 0.125, .vocals: 0.25]

    static let family = StemModelFamily(
        id: id,
        framing: SegmentFraming(
            name: "blocks",
            frameCount: { length, nfft, _ in (length + nfft / 2 - 1) / (nfft / 2) },
            makeSpectrogram: { BlockSpectrogram(config: $0) }
        ),
        hasWaveform: false,
        hasLoudnessTarget: true
    )

    static let metadata = [
        "homerec.io": id, "homerec.sampleRate": "44100", "homerec.segmentFrames": "11025",
        "homerec.nfft": "1024", "homerec.hop": "256", "homerec.overlap": "0.5",
        "homerec.sources": "drums,bass,other,vocals", "homerec.framing": "blocks",
        "homerec.targetRMSDBFS": "-20", "homerec.stages": "1,2",
    ]
}

/// Consecutive blocks of `nfft / 2` samples, one block per frame, written to the
/// real planes as they are. No transform at all, so what comes back is exactly
/// what went in and the expected stems can be written down.
nonisolated final class BlockSpectrogram: SegmentSpectrogram {
    private let config: SpectrogramConfig
    let scratchGrowthCount = 0
    let scratchCapacity = 0

    init(config: SpectrogramConfig) { self.config = config }

    private func layout(_ length: Int) -> CaCLayout {
        CaCLayout(audioChannels: config.audioChannels, bins: config.frequencyBins,
                  frames: config.frameCount(forLength: length))
    }

    func forward(_ chunk: UnsafeBufferPointer<Float>, length: Int, into cac: UnsafeMutableBufferPointer<Float>) {
        let layout = layout(length)
        cac.update(repeating: 0)
        for channel in 0..<config.audioChannels {
            for i in 0..<length {
                cac[layout.index(channel: channel, part: .real, bin: i % layout.bins, frame: i / layout.bins)]
                    = chunk[channel * length + i]
            }
        }
    }

    func inverse(_ cac: UnsafeBufferPointer<Float>, stem: Int, length: Int,
                 into output: UnsafeMutableBufferPointer<Float>) {
        let layout = layout(length)
        for channel in 0..<config.audioChannels {
            for i in 0..<length {
                output[channel * length + i] = cac[layout.index(source: stem, channel: channel, part: .real,
                                                                bin: i % layout.bins, frame: i / layout.bins)]
            }
        }
    }
}

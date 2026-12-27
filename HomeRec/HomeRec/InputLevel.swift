//
//  InputLevel.swift
//  HomeRec
//
//  Tells VoiceOver whether sound is arriving during a take (BL-142a).
//
//  The live waveform is the only sign that audio is reaching the recorder, and
//  the vendored view hides it from assistive technology because a picture of
//  bars says nothing out loud. This is the same fact in words, as one element
//  laid over the waveform.
//
//  Three pieces: the rule (pure), the monitor that feeds it, and the element.
//

import Combine
import SwiftUI

/// Whether sound is arriving, changing at most once a second.
///
/// A value rather than a view model so the timing can be tested by passing in
/// monotonic instants. Nothing here reads a clock.
nonisolated struct InputLevel: Equatable, Sendable {

    enum Reading: Equatable, Sendable {
        case receivingSound
        case noSound

        var text: String {
            switch self {
            case .receivingSound: return "Receiving sound"
            case .noSound:        return "No sound"
            }
        }
    }

    /// How long the input stays quiet before that is worth saying. Shorter, and
    /// the gaps between words would read as a fault.
    static let quietPeriod: Duration = .seconds(1)

    /// The least time between two changes, so a sound that comes and goes
    /// can't turn the element into a flicker of words.
    static let minimumInterval: Duration = .seconds(1)

    /// Starts at `.noSound`: until a sound has arrived, claiming one would be
    /// the one lie a recorder must not tell.
    private(set) var reading: Reading = .noSound
    private var lastSound: ContinuousClock.Instant?
    private var lastChange: ContinuousClock.Instant?

    /// Takes in one buffer's worth of samples.
    mutating func hear(_ samples: [Float], at now: ContinuousClock.Instant) {
        if Self.isSound(samples) { lastSound = now }
        update(at: now)
    }

    /// Re-reads the level with no new samples. Needed because "nothing has
    /// arrived for a second" is a fact no buffer will come to announce.
    mutating func update(at now: ContinuousClock.Instant) {
        let isRecent = lastSound.map { $0.duration(to: now) < Self.quietPeriod } ?? false
        let next: Reading = isRecent ? .receivingSound : .noSound
        guard next != reading else { return }
        if let lastChange, lastChange.duration(to: now) < Self.minimumInterval { return }
        reading = next
        lastChange = now
    }

    /// Sound is whatever the waveform draws above its resting line, by the
    /// waveform's own conversion, so what is said and what is shown agree.
    static func isSound(_ samples: [Float]) -> Bool {
        RecorderWaveformAdapter.magnitudes(samples, bucketedTo: 1).contains { $0 > 0 }
    }
}

/// Feeds the recorder's samples to `InputLevel` and publishes only its changes.
///
/// The recorder publishes samples at the audio buffer rate, about 47 times a
/// second. Nothing here is `@Published` except the reading, so whoever observes
/// this object redraws at most once a second.
@MainActor
final class InputLevelMonitor: ObservableObject {

    @Published private(set) var reading: InputLevel.Reading

    private var level = InputLevel()
    private let clock: DurationClock
    // Wall-clock corrections must never extend the life of a sample.
    private let now: () -> ContinuousClock.Instant
    private var samples: AnyCancellable?

    /// Finer than the one-second rule, so "No sound" isn't said a second late
    /// when buffers stop coming altogether.
    private static let checkInterval: TimeInterval = 0.25

    init(clock: DurationClock? = nil, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        self.clock = clock ?? SystemDurationClock()
        self.reading = level.reading
    }

    /// `samples` must publish on the main actor, as `$waveformSamples` does.
    func start(_ samples: some Publisher<[Float], Never>) {
        level = InputLevel()
        publish()
        self.samples = samples.sink { [weak self] in
            guard let self else { return }
            level.hear($0, at: now())
            publish()
        }
        clock.startTicking(every: Self.checkInterval) { [weak self] in
            guard let self else { return }
            level.update(at: now())
            publish()
        }
    }

    func stop() {
        samples = nil
        clock.stopTicking()
    }

    /// `@Published` announces every assignment, equal or not.
    private func publish() {
        if reading != level.reading { reading = level.reading }
    }
}

/// The spoken counterpart of the live waveform. Lay it over the waveform, inside
/// whatever condition shows the waveform.
struct InputLevelElement: View {

    // Both surfaces observe the same take, even when one opens mid-silence.
    @ObservedObject var monitor: InputLevelMonitor

    var body: some View {
        Color.clear
            .accessibilityElement()
            .accessibilityLabel("Input level")
            .accessibilityValue(monitor.reading.text)
            // Static text, or the element has no role and AppKit drops its value.
            // `updatesFrequently` asks to be read when looked at. Nothing posts
            // an announcement: a voice talking over the take is the last thing
            // a recorder should cause.
            .accessibilityAddTraits([.isStaticText, .updatesFrequently])
    }
}

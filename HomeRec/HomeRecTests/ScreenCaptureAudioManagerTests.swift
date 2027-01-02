//
//  ScreenCaptureAudioManagerTests.swift
//  HomeRecTests
//
//  The real `ScreenCaptureAudioManager`'s sample path, also under Thread
//  Sanitizer (TD-013), and the receiver each recording gets of its own (BL-186c).
//  A receiver's state is written on the main actor and read on the queue
//  ScreenCaptureKit delivers buffers on; these tests run both sides at once.
//
//  Buffers enter through the receiver's delegate method, the one ScreenCaptureKit
//  calls, on the manager's own `audioQueue`. The `SCStream` is a real one with an
//  empty filter: building it and adding outputs needs no permission and raises no
//  prompt. ⚠️ Never call `startCapture` or `SCShareableContent` here: they need
//  Screen Recording permission (absent on CI) and can raise the system prompt on
//  a developer's Mac. What this cannot reach is ScreenCaptureKit's delivery
//  itself, `setupCapture` as a whole, and `didStopWithError`.
//

import Testing
import Foundation
import AVFoundation
import CoreMedia
import ScreenCaptureKit
import os
@testable import HomeRec

@MainActor
struct ScreenCaptureAudioManagerTests {

    // MARK: - Helpers

    /// The left channel of every buffer a recording was given, in order. Behind
    /// a lock, so a test can also read it without going through `audioQueue` and
    /// thereby waiting for what it wants to catch.
    private final class Heard: Sendable {
        private let store = OSAllocatedUnfairLock(initialState: [[Float]]())

        func append(_ buffer: AVAudioPCMBuffer) {
            let left = buffer.floatChannelData.map {
                Array(UnsafeBufferPointer(start: $0[0], count: Int(buffer.frameLength)))
            }
            store.withLock { $0.append(left ?? []) }
        }

        var buffers: [[Float]] { store.withLock { $0 } }
        var count: Int { store.withLock { $0.count } }
        /// The first sample of each buffer: enough to tell which one it was.
        var levels: [Float] { buffers.map { $0.first ?? .nan } }
    }

    /// The two kinds of sound a recording can be made of, in the form each
    /// arrives in: a microphone delivers its own format, here mono, so its
    /// buffers go through the converter.
    enum Sound: CaseIterable, Sendable {
        case audio, microphone

        var type: SCStreamOutputType { self == .audio ? .audio : .microphone }
        var channels: Int { self == .audio ? 2 : 1 }
    }

    /// A stream that never captures.
    private func makeStream() -> SCStream {
        SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
    }

    private func buffer(
        _ level: Float = 0.25, frames: Int = 480, channels: Int = 2, sampleRate: Double = 48_000
    ) -> CMSampleBuffer {
        SampleBufferFixtures.interleaved(frames: frames, channels: channels, sampleRate: sampleRate) { _, _ in level }
    }

    /// Hands `sample` to the receiver `count` times the way ScreenCaptureKit does,
    /// on the queue it does it on, without waiting.
    ///
    /// The transfers are safe because the receiver ignores the stream and only
    /// reads the sample, which nothing changes after it was made.
    private func deliver(
        _ sample: CMSampleBuffer, times count: Int = 1, of type: SCStreamOutputType = .audio,
        to receiver: CaptureReceiver, from stream: SCStream, on manager: ScreenCaptureAudioManager
    ) {
        let sample = UncheckedTransfer(sample)
        let stream = UncheckedTransfer(stream)
        for _ in 0..<count {
            manager.audioQueue.async {
                receiver.stream(stream.value, didOutputSampleBuffer: sample.value, of: type)
            }
        }
    }

    private func flush(_ manager: ScreenCaptureAudioManager) {
        manager.audioQueue.sync {}
    }

    /// Whether `receiver` is connected to `stream` for `type`. Disconnects it, as
    /// the only public way to ask is that removing one that isn't there throws.
    private func wasConnected(_ receiver: CaptureReceiver, to stream: SCStream, for type: SCStreamOutputType) -> Bool {
        do {
            try stream.removeStreamOutput(receiver, type: type)
            return true
        } catch {
            return false
        }
    }

    // MARK: - One recording cannot reach another

    @Test("Late sound from the last recording reaches neither it nor the next one", arguments: [true, false])
    func newSessionReplacesCallback(cleanedUpBetween: Bool) async {
        let manager = ScreenCaptureAudioManager()
        let stream = makeStream()
        let first = Heard()
        let second = Heard()
        let old = manager.prepareSession { first.append($0) }

        // The previous take's buffers are still arriving as the next is set up.
        // All of them came before the switch, so all of them are its own.
        deliver(buffer(), times: 200, to: old, from: stream, on: manager)
        if cleanedUpBetween { await manager.cleanup() }
        let new = manager.prepareSession { second.append($0) }
        #expect(first.count == 200)

        deliver(buffer(), times: 10, to: old, from: stream, on: manager)
        flush(manager)
        #expect(first.count == 200, "the finished recording was given more sound")
        #expect(second.count == 0, "the last recording's sound went into the next one")

        deliver(buffer(), times: 10, to: new, from: stream, on: manager)
        flush(manager)
        #expect(first.count == 200, "the finished recording was given the next one's sound")
        #expect(second.count == 10)
        await manager.cleanup()
    }

    // MARK: - The first buffer is kept

    /// What happened on the manager before the recording under test.
    enum Before: CaseIterable, Sendable {
        case nothing, aRecording, aFailedStart, aFailedStartNotCleanedUp, aRecordingStillDelivering
    }

    @Test("A recording gets its own sound from the first buffer on", arguments: Sound.allCases, Before.allCases)
    func firstBufferKept(sound: Sound, before: Before) async {
        let manager = ScreenCaptureAudioManager()
        let stream = makeStream()
        let earlier = Heard()
        let heard = Heard()
        func send(_ level: Float, to receiver: CaptureReceiver) {
            deliver(buffer(level, channels: sound.channels), of: sound.type, to: receiver, from: stream, on: manager)
        }

        var old: CaptureReceiver?
        switch before {
        case .nothing:
            break
        case .aRecording, .aRecordingStillDelivering:
            let receiver = manager.prepareSession { earlier.append($0) }
            send(0.5, to: receiver)
            await manager.cleanup()
            old = receiver
        case .aFailedStart:
            _ = manager.prepareSession { earlier.append($0) }
            await manager.cleanup()
        case .aFailedStartNotCleanedUp:
            _ = manager.prepareSession { earlier.append($0) }
        }

        let receiver = manager.prepareSession { heard.append($0) }
        let late = before == .aRecordingStillDelivering ? old : nil
        if let late { send(0.5, to: late) }
        send(0.125, to: receiver)
        if let late { send(0.5, to: late) }
        send(0.25, to: receiver)
        flush(manager)

        #expect(heard.levels == [0.125, 0.25])
        #expect(heard.buffers.map(\.count) == [480, 480])
        #expect(earlier.levels == (old == nil ? [] : [0.5]))
        await manager.cleanup()
    }

    // MARK: - Nothing after cleanup

    @Test("Tearing a session down waits for what is queued and leaves nothing delivered after it")
    func teardownWhileBuffersFlow() async {
        let manager = ScreenCaptureAudioManager()
        let stream = makeStream()
        let heard = Heard()
        let receiver = manager.prepareSession { heard.append($0) }

        // In flight on the capture queue while the main actor tears down.
        deliver(buffer(), times: 200, to: receiver, from: stream, on: manager)
        await manager.cleanup()
        // Read at once, without the queue: a cleanup that did not wait shows here.
        #expect(heard.count == 200)

        deliver(buffer(), times: 10, to: receiver, from: stream, on: manager)
        flush(manager)
        #expect(heard.count == 200, "a buffer after cleanup reached the session's callback")
    }

    /// A start that was given up on may be waiting for macOS for good, so this
    /// can't wait for the capture to stop (BL-199).
    @Test("Ending delivery keeps what came before it and lets nothing in after, also from a stream set up later",
          arguments: Sound.allCases)
    func endDelivery(sound: Sound) async throws {
        let manager = ScreenCaptureAudioManager()
        let stream = makeStream()
        let heard = Heard()
        let receiver = manager.prepareSession { heard.append($0) }
        let sample = buffer(channels: sound.channels)

        deliver(sample, times: 200, of: sound.type, to: receiver, from: stream, on: manager)
        let ending = Task { await manager.endDelivery() }
        await ending.value
        #expect(heard.count == 200)

        // The setup it interrupted goes on and connects the receiver.
        try manager.connect(receiver, to: stream, source: sound == .audio ? .systemAll : .mic(deviceUID: "usb-mic"))
        deliver(sample, times: 10, of: sound.type, to: receiver, from: stream, on: manager)
        flush(manager)
        #expect(heard.count == 200, "sound was let in after delivery ended")

        await manager.cleanup()
        await manager.endDelivery()

        let next = Heard()
        let nextReceiver = manager.prepareSession { next.append($0) }
        deliver(sample, times: 3, of: sound.type, to: nextReceiver, from: stream, on: manager)
        flush(manager)
        #expect(next.count == 3, "the next recording gets its sound")
        await manager.cleanup()
    }

    @Test("Sound that keeps coming during cleanup stops at the moment it returns")
    func cleanupWhileSoundKeepsComing() async {
        struct Progress { var isCleanedUp = false, fedAfter = 0, stop = false, finished = false }
        let progress = OSAllocatedUnfairLock(initialState: Progress())
        let tooLate = OSAllocatedUnfairLock(initialState: 0)

        let manager = ScreenCaptureAudioManager()
        let heard = Heard()
        let receiver = manager.prepareSession {
            heard.append($0)
            if progress.withLock({ $0.isCleanedUp }) { tooLate.withLock { $0 += 1 } }
        }

        // A source of its own that never pauses for the main actor.
        let queue = manager.audioQueue
        let stream = UncheckedTransfer(makeStream())
        let sample = UncheckedTransfer(buffer())
        DispatchQueue(label: "test.capture.source").async {
            while !progress.withLock({ $0.stop }) {
                queue.sync { receiver.stream(stream.value, didOutputSampleBuffer: sample.value, of: .audio) }
                progress.withLock { if $0.isCleanedUp { $0.fedAfter += 1 } }
            }
            progress.withLock { $0.finished = true }
        }

        await waitUntil("sound to flow") { heard.count > 0 }
        await manager.cleanup()
        progress.withLock { $0.isCleanedUp = true }
        await waitUntil("more sound after cleanup") { progress.withLock { $0.fedAfter } >= 50 }
        progress.withLock { $0.stop = true }
        await waitUntil("the source to end") { progress.withLock { $0.finished } }

        #expect(tooLate.withLock { $0 } == 0, "a buffer after cleanup reached the session's callback")
    }

    // MARK: - Fresh state per recording

    @Test("The next recording starts with a fresh converter", arguments: [true, false])
    func freshConverterPerRecording(cleanedUpBetween: Bool) async throws {
        // 44.1 kHz, so the converter resamples and carries state from buffer to
        // buffer: a used one gives a different first buffer than a new one.
        func sample() -> CMSampleBuffer {
            SampleBufferFixtures.interleaved(frames: 441, channels: 1, sampleRate: 44_100) { _, frame in
                sin(Float(frame) * 0.05) * 0.5
            }
        }
        let expected = Heard()
        let pcm = try #require(AudioSampleConverter.makePCMBuffer(from: sample()))
        expected.append(try #require(AudioFormatNormalizer().normalize(pcm)))

        let manager = ScreenCaptureAudioManager()
        let stream = makeStream()
        let first = Heard()
        let second = Heard()
        let old = manager.prepareSession { first.append($0) }
        deliver(sample(), times: 3, of: .microphone, to: old, from: stream, on: manager)
        if cleanedUpBetween { await manager.cleanup() }
        let new = manager.prepareSession { second.append($0) }
        deliver(sample(), of: .microphone, to: new, from: stream, on: manager)
        flush(manager)

        #expect(first.buffers.first == expected.buffers.first)
        #expect(first.buffers.last != expected.buffers.first, "this input cannot tell a used converter from a new one")
        #expect(second.buffers == expected.buffers)
        await manager.cleanup()
    }

    @Test("Each recording warns once of its own", arguments: [true, false])
    func freshWarningsPerRecording(cleanedUpBetween: Bool) async {
        let manager = ScreenCaptureAudioManager()
        let stream = makeStream()
        // One the converter refuses, and one too short for the resampler to give
        // anything back, which the normalizer refuses.
        let empty = buffer(frames: 0)
        let tooShort = buffer(frames: 1, sampleRate: 44_100)
        func warned(_ receiver: CaptureReceiver) -> [Bool] {
            manager.audioQueue.sync { [receiver.hasLoggedConversionFailure, receiver.hasLoggedNormalizeFailure] }
        }

        let old = manager.prepareSession { _ in }
        #expect(warned(old) == [false, false])
        deliver(empty, to: old, from: stream, on: manager)
        #expect(warned(old) == [true, false])
        deliver(tooShort, to: old, from: stream, on: manager)
        #expect(warned(old) == [true, true])

        if cleanedUpBetween { await manager.cleanup() }
        let new = manager.prepareSession { _ in }
        #expect(warned(new) == [false, false], "the last recording's warning would silence this one's")
        await manager.cleanup()
    }

    // MARK: - How long a receiver lives

    @Test("The manager holds the receiver for the recording, and no longer")
    func managerHoldsReceiver() async {
        let manager = ScreenCaptureAudioManager()
        weak let receiver = manager.prepareSession { _ in }
        #expect(receiver != nil, "nothing would be recorded: a stream holds its receivers only weakly")
        await manager.cleanup()
        #expect(receiver == nil)
    }

    @Test("The receiver lives exactly as long as its stream once the manager has let go", arguments: [true, false])
    func receiverLivesWithItsStream(replaced: Bool) async throws {
        let manager = ScreenCaptureAudioManager()
        weak var receiver: CaptureReceiver?
        weak var weakStream: SCStream?
        var stream: SCStream?
        try autoreleasepool {
            let made = makeStream()
            let prepared = manager.prepareSession { _ in }
            try manager.connect(prepared, to: made, source: .mic(deviceUID: "test-mic"))
            receiver = prepared
            weakStream = made
            stream = made
        }

        if replaced { _ = manager.prepareSession { _ in } } else { await manager.cleanup() }
        #expect(receiver != nil, "a late call would find its receiver gone")
        if let receiver, let stream {
            deliver(buffer(), to: receiver, from: stream, on: manager)
        }
        flush(manager)

        stream = nil
        await waitUntil("the stream to go") { weakStream == nil }
        #expect(receiver == nil, "something else keeps a finished recording's receiver")
        await manager.cleanup()
    }

    // MARK: - What is connected

    @Test("This recording's receiver is connected, for the microphone only when that is the source",
          arguments: [AudioSource.systemAll, .app(bundleID: "com.example.app"), .mic(deviceUID: "test-mic")])
    func connectsThisRecordingsReceiver(source: AudioSource) async throws {
        let manager = ScreenCaptureAudioManager()
        let earlier = manager.prepareSession { _ in }
        let receiver = manager.prepareSession { _ in }
        let stream = makeStream()
        try manager.connect(receiver, to: stream, source: source)

        var isMic = false
        if case .mic = source { isMic = true }
        for type in [SCStreamOutputType.screen, .audio, .microphone] {
            #expect(!wasConnected(earlier, to: stream, for: type), "the last recording's receiver got this stream")
        }
        #expect(wasConnected(receiver, to: stream, for: .screen))
        #expect(wasConnected(receiver, to: stream, for: .audio))
        #expect(wasConnected(receiver, to: stream, for: .microphone) == isMic)
        await manager.cleanup()
    }

    @Test("The manager itself cannot receive sound")
    func managerIsNotAReceiver() {
        let manager = ScreenCaptureAudioManager()
        #expect(!manager.responds(to: #selector(SCStreamOutput.stream(_:didOutputSampleBuffer:of:))))
        #expect(!manager.conforms(to: SCStreamOutput.self))
    }

    // MARK: - The handler

    @Test("Video samples are ignored")
    func screenSamplesIgnored() async {
        let manager = ScreenCaptureAudioManager()
        let stream = makeStream()
        let heard = Heard()
        let receiver = manager.prepareSession { heard.append($0) }

        deliver(buffer(), times: 5, of: .screen, to: receiver, from: stream, on: manager)
        flush(manager)

        #expect(heard.count == 0)
        await manager.cleanup()
    }

    @Test("A buffer the converter rejects is dropped, and the next one still arrives")
    func rejectedBufferDropped() async {
        let manager = ScreenCaptureAudioManager()
        let stream = makeStream()
        let heard = Heard()
        let receiver = manager.prepareSession { heard.append($0) }

        deliver(buffer(frames: 0), to: receiver, from: stream, on: manager)
        flush(manager)
        #expect(heard.count == 0)

        deliver(buffer(), to: receiver, from: stream, on: manager)
        flush(manager)
        #expect(heard.count == 1)
        await manager.cleanup()
    }
}

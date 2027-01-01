//
//  InputLevelTests.swift
//  HomeRecTests
//
//  BL-142a: VoiceOver can tell whether sound is arriving, without being told
//  at the audio buffer rate.
//

import Combine
import Testing
import SwiftUI
@testable import HomeRec

private let loud = [Float](repeating: 0.2, count: 200)
private let silent = [Float](repeating: 0, count: 200)

// MARK: - The rule

struct InputLevelRuleTests {

    private let start = ContinuousClock.now
    private func at(_ seconds: TimeInterval) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }

    @Test("Nothing heard yet is no sound, and the first sound is reported at once")
    func firstSound() {
        var level = InputLevel()
        #expect(level.reading == .noSound)
        level.hear(silent, at: at(0))
        #expect(level.reading == .noSound)
        level.hear(loud, at: at(0.02))
        #expect(level.reading == .receivingSound)
    }

    @Test("Quiet turns into No sound after one second, not before")
    func quietForASecond() {
        var level = InputLevel()
        // Sound for a while first, or the limit on changes would hold the
        // reading for that second whatever the quiet rule said.
        level.hear(loud, at: at(0))
        level.hear(loud, at: at(5))
        level.hear(silent, at: at(5.99))
        #expect(level.reading == .receivingSound)
        level.hear(silent, at: at(6))
        #expect(level.reading == .noSound)
    }

    @Test("When buffers stop coming, a check without samples still reaches No sound")
    func buffersStop() {
        var level = InputLevel()
        level.hear(loud, at: at(0))
        level.update(at: at(1))
        #expect(level.reading == .noSound)
    }

    @Test("Sound that returns right after No sound waits out the second")
    func returningSoundWaits() {
        var level = InputLevel()
        level.hear(loud, at: at(0))
        level.hear(silent, at: at(1))
        level.hear(loud, at: at(1.5))
        #expect(level.reading == .noSound)
        // Still recent when the second is up, so it is reported then.
        level.update(at: at(2))
        #expect(level.reading == .receivingSound)
    }

    @Test("However the sound comes and goes, changes are at least a second apart")
    func changesAreRateLimited() {
        // Every on/off pattern from a flicker to a slow pulse, twenty seconds
        // each, at the real buffer rate.
        for period in stride(from: 0.1, through: 4.0, by: 0.3) {
            var level = InputLevel()
            var changes: [TimeInterval] = []
            for buffer in 0..<(47 * 20) {
                let time = Double(buffer) / 47
                let before = level.reading
                let isOn = time.truncatingRemainder(dividingBy: period) < period * 0.3
                level.hear(isOn ? loud : silent, at: at(time))
                if level.reading != before { changes.append(time) }
            }
            #expect(!changes.isEmpty)
            #expect(zip(changes, changes.dropFirst()).allSatisfy { $1 - $0 >= 1 })
        }
    }

    @Test("Sound is what the waveform would draw, and nothing below that")
    func soundMatchesTheWaveform() {
        #expect(InputLevel.isSound([0, 0, -0.01]))
        #expect(!InputLevel.isSound([0.0005, -0.0005]))
        #expect(!InputLevel.isSound(silent))
        #expect(!InputLevel.isSound([]))
    }
}

// MARK: - The monitor

@MainActor
struct InputLevelMonitorTests {

    @Test("A minute of buffers announces one change, not one per buffer")
    func buffersDoNotPublish() {
        let clock = ManualClock()
        let start = ContinuousClock.now
        let monitor = InputLevelMonitor(clock: clock) {
            start.advanced(by: .seconds(clock.now.timeIntervalSinceReferenceDate))
        }
        let samples = PassthroughSubject<[Float], Never>()
        var announcements = 0
        let observer = monitor.objectWillChange.sink { announcements += 1 }
        defer { observer.cancel() }

        monitor.start(samples)
        for _ in 0..<(47 * 60) {
            samples.send(loud)
            clock.advance(by: 1.0 / 47)
        }
        #expect(monitor.reading == .receivingSound)
        #expect(announcements == 1)
    }

    @Test("With no buffers at all the clock alone brings No sound, and stopping ends it")
    func clockAloneReachesNoSound() {
        let clock = ManualClock()
        let start = ContinuousClock.now
        let monitor = InputLevelMonitor(clock: clock) {
            start.advanced(by: .seconds(clock.now.timeIntervalSinceReferenceDate))
        }
        let samples = PassthroughSubject<[Float], Never>()
        monitor.start(samples)
        samples.send(loud)
        #expect(monitor.reading == .receivingSound)
        clock.advance(by: 1)
        #expect(monitor.reading == .noSound)

        monitor.stop()
        #expect(!clock.isTicking)
        clock.advance(by: 5)
        samples.send(loud)
        #expect(monitor.reading == .noSound)
    }
}

// MARK: - The element in both surfaces

@MainActor
struct InputLevelElementTests {

    enum Surface: CaseIterable { case window, popover }

    private func makeViewModel() -> RecorderViewModel {
        let viewModel = RecorderViewModel(
            controller: MockRecordingControlling(), permissions: MockPermissionProviding(.granted),
            clock: ManualClock(),
            saveLocation: MockSaveLocationProviding(directory: URL(filePath: "/tmp")),
            audioSource: MockAudioSourceProviding(), installLocation: MockInstallLocationProviding(),
            defaults: UserDefaults(suiteName: "input-level-\(UUID().uuidString)")!,
            installNoticePresenter: {}, notificationCenter: NotificationCenter()
        )
        // Or the window would try to present its welcome sheet.
        viewModel.showOnboarding = false
        return viewModel
    }

    private func host(_ surface: Surface, _ viewModel: RecorderViewModel) -> HostedView {
        switch surface {
        case .window:
            HostedView(size: CGSize(width: 450, height: 450)) {
                RecorderView().environmentObject(viewModel)
            }
        case .popover:
            HostedView(size: CGSize(width: 280, height: 240)) {
                MenuBarPopoverView().environmentObject(viewModel)
            }
        }
    }

    @Test("One Input level element, only while recording, that follows the sound", arguments: Surface.allCases)
    func presentOnlyWhileRecording(_ surface: Surface) async {
        let viewModel = makeViewModel()
        let hosted = host(surface, viewModel)
        defer { hosted.tearDown() }
        func values() -> [String?] { hosted.elements(labelled: "Input level").map(\.value) }

        #expect(values().isEmpty)

        await viewModel.startRecording()
        // Keeps the sound coming while it waits, so a slow machine can't let
        // the second run out between the sound and the look.
        await waitUntil("Receiving sound") {
            viewModel.waveformSamples = loud
            return values() == ["Receiving sound"]
        }
        await waitUntil("No sound") {
            viewModel.waveformSamples = silent
            return values() == ["No sound"]
        }

        await viewModel.stopRecording()
        await waitUntil("the element to go away") { values().isEmpty }
    }

    /// SwiftUI offers no count of redraws, so this checks the cause: a view
    /// redraws for the objects it observes, and the view model announces every
    /// buffer. The monitor, which announces once a second at most, is the only
    /// one allowed.
    @Test("The element observes its monitor and never the view model")
    func elementDoesNotObserveTheViewModel() {
        let element = InputLevelElement(monitor: makeViewModel().inputLevel)
        let observed = Mirror(reflecting: element).children
            .map { String(describing: type(of: $0.value)) }
            .filter { $0.contains("Object<") }
        #expect(observed == ["ObservedObject<InputLevelMonitor>"])
    }

    @Test func newTakeDoesNotReplayPreviousSound() async {
        let model = makeViewModel()
        await model.startRecording()
        model.waveformSamples = loud
        #expect(model.inputLevel.reading == .receivingSound)
        await model.stopRecording()
        model.waveformSamples = loud
        await model.startRecording()
        #expect(model.inputLevel.reading == .noSound)
        await model.stopRecording()
    }

    @Test func openPopoverAfterBuffersStop() async {
        let viewModel = makeViewModel()
        let window = host(.window, viewModel)
        defer { window.tearDown() }
        await viewModel.startRecording()
        await waitUntil("the first sound") {
            viewModel.waveformSamples = loud
            return window.elements(labelled: "Input level").first?.value == "Receiving sound"
        }
        // Deliver no more buffers. The most recent published sample stays loud.
        await waitUntil("the input to go quiet") {
            window.elements(labelled: "Input level").first?.value == "No sound"
        }
        let popover = host(.popover, viewModel)
        defer { popover.tearDown() }
        await settle()
        #expect(popover.elements(labelled: "Input level").first?.value == "No sound")
        await viewModel.stopRecording()
    }
}

extension InputLevelMonitorTests {
    @Test func wallClockAdjustmentDoesNotExtendSound() {
        let clock = ManualClock()
        var instant = ContinuousClock.now
        let monitor = InputLevelMonitor(clock: clock) { instant }
        let stream = PassthroughSubject<[Float], Never>()
        monitor.start(stream)
        defer { monitor.stop() }
        stream.send(loud)
        #expect(monitor.reading == .receivingSound)
        instant = instant.advanced(by: .seconds(5))
        clock.advance(by: -3_600)
        #expect(monitor.reading == .noSound)
    }
}

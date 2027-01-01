//
//  DisplayStaysOnTests.swift
//  HomeRecTests
//
//  BL-196: macOS ends a ScreenCaptureKit stream when the display goes to sleep,
//  so the display stays on while a take is captured, and only then.
//

import Testing
import Foundation
import IOKit.pwr_mgt
@testable import HomeRec

@MainActor
struct DisplayStaysOnTests {

    /// Counts what is asked of macOS, and ends nothing twice.
    @MainActor
    private final class Display {
        private(set) var begun = 0
        private(set) var ended = 0
        var isKeptOn: Bool { begun > ended }

        func keepOn() -> @MainActor () -> Void {
            begun += 1
            var isOver = false
            return {
                #expect(!isOver, "one request was ended twice")
                isOver = true
                self.ended += 1
            }
        }
    }

    private struct Failure: Error {}

    private let display = Display()
    private let capture = MockAudioCapturing()
    private let recorder = MockAudioFileWriting()

    private func makeController() -> RecordingController {
        let display = display
        return RecordingController(
            captureManager: capture,
            audioRecorder: recorder,
            saveLocation: MockSaveLocationProviding(directory: FileManager.default.temporaryDirectory),
            audioSource: MockAudioSourceProviding(),
            keepDisplayOn: { display.keepOn() }
        )
    }

    @Test("The display is kept on from the running capture until Stop, once per take")
    func keptOnWhileRecording() async throws {
        let controller = makeController()
        #expect(!display.isKeptOn)

        for take in 1...2 {
            _ = try await controller.startRecording(format: .wav)
            #expect(display.isKeptOn)
            #expect(display.begun == take)

            try await controller.stopRecording()
            #expect(!display.isKeptOn)
            #expect(display.ended == take)
        }
    }

    @Test("A start that hangs doesn't keep the display on")
    func notWhileStarting() async throws {
        let controller = makeController()
        capture.onSetup = { [display] in #expect(display.begun == 0) }
        capture.onStartCapture = { [display] in #expect(display.begun == 0) }
        _ = try await controller.startRecording(format: .wav)
        #expect(display.begun == 1)
        try await controller.stopRecording()
    }

    @Test("A stop that hangs doesn't keep the display on")
    func notWhileStopping() async throws {
        let controller = makeController()
        _ = try await controller.startRecording(format: .wav)
        capture.onStopCapture = { [display] in #expect(!display.isKeptOn) }
        try await controller.stopRecording()
        #expect(capture.stopCount == 1)
    }

    @Test("A start that fails asks for nothing", arguments: [true, false])
    func failedStart(inSetup: Bool) async {
        let controller = makeController()
        if inSetup { capture.setupError = Failure() } else { capture.startCaptureError = Failure() }
        await #expect(throws: Failure.self) { _ = try await controller.startRecording(format: .wav) }
        #expect(display.begun == 0)
    }

    @Test("A start that succeeds after Home Rec gave up on it asks for nothing (BL-199)")
    func startThatCameTooLate() async {
        let controller = makeController()
        var isTooLate = false
        capture.onStartCapture = { isTooLate = true }
        await #expect(throws: (any Error).self) {
            _ = try await controller.startRecording(format: .wav, mayGoOn: { !isTooLate })
        }
        #expect(isTooLate, "the capture itself has to have started")
        #expect(display.begun == 0)
    }

    @Test("A take that failed lets the display sleep before it is closed")
    func failedTake() async throws {
        let controller = makeController()
        _ = try await controller.startRecording(format: .wav)
        capture.onStopCapture = { [display] in #expect(!display.isKeptOn) }
        try await controller.finalizeAfterFailure()
        #expect(capture.stopCount == 1)
        #expect(display.ended == 1)
    }

    @Test("A Stop that reports an error lets the display sleep too")
    func stopThatThrows() async throws {
        let controller = makeController()
        _ = try await controller.startRecording(format: .wav)
        capture.stopCaptureError = Failure()
        await #expect(throws: Failure.self) { try await controller.stopRecording() }
        #expect(display.ended == 1)
    }

    @Test("A controller that goes away lets the display sleep")
    func releasedWithController() async throws {
        var controller: RecordingController? = makeController()
        _ = try await controller?.startRecording(format: .wav)
        #expect(display.isKeptOn)
        controller = nil
        #expect(!display.isKeptOn)
    }

    // The next two ask macOS itself, and read back what it holds for this
    // process, as `pmset -g assertions` would show it.

    @Test("macOS holds the request while it is asked to, and drops it after")
    func realRequest() throws {
        // A name of its own: other suites start takes at the same time.
        let reason = "DisplayStaysOnTests \(UUID().uuidString)"
        let end = RecordingController.keepDisplayOn(reason: reason)
        #expect(try heldByMacOS(reason) == 1)
        #expect(try heldByMacOS(reason, type: kIOPMAssertionTypePreventUserIdleSystemSleep) == 1, "the Mac itself stays awake too")
        end()
        #expect(try heldByMacOS(reason) == 0)
        #expect(try heldByMacOS(reason, type: kIOPMAssertionTypePreventUserIdleSystemSleep) == 0)
    }

    /// Every other test hands in its own request, so only this one notices if
    /// the app's own controller stops asking. It can't expect none afterwards:
    /// other suites start takes at the same time.
    @Test("The app's own controller asks macOS during a take")
    func appAsksMacOS() async throws {
        // Held until the end, or the take is over before macOS is asked.
        let controller = RecordingController(
            captureManager: capture,
            audioRecorder: recorder,
            saveLocation: MockSaveLocationProviding(directory: FileManager.default.temporaryDirectory),
            audioSource: MockAudioSourceProviding()
        )
        _ = try await controller.startRecording(format: .wav)
        #expect(try heldByMacOS(RecordingController.recordingReason) >= 1)
        try await controller.stopRecording()
    }

    /// How many requests of this process with this reason keep the display, or
    /// what else `type` names, from sleeping.
    private func heldByMacOS(_ reason: String, type: String = kIOPMAssertionTypePreventUserIdleDisplaySleep) throws -> Int {
        var copied: Unmanaged<CFDictionary>?
        try #require(IOPMCopyAssertionsByProcess(&copied) == kIOReturnSuccess)
        let all = try #require(copied?.takeRetainedValue() as? [NSNumber: [[String: Any]]])
        let own = all[NSNumber(value: ProcessInfo.processInfo.processIdentifier)] ?? []
        return own.count {
            $0[kIOPMAssertionTypeKey] as? String == type
                && $0[kIOPMAssertionNameKey] as? String == reason
        }
    }
}

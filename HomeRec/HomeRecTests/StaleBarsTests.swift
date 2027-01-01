//
//  StaleBarsTests.swift
//  HomeRecTests
//
//  A take that gets no sound shows flat bars, whatever the attempt before it
//  left behind. Otherwise the window shows sound while VoiceOver says there is
//  none, and the person believes the bars.
//

import Testing
import Foundation
@testable import HomeRec

@Suite(.serialized)
@MainActor
struct StaleBarsTests {
    private typealias App = EmptyTakeTests.App
    private struct Refused: Error {}

    private func isFlat(_ app: App) -> Bool {
        app.viewModel.waveformSamples.allSatisfy { $0 == 0 }
    }

    private func expectFlatSilentTake(_ app: App) async throws {
        _ = try await app.start(.wav)
        await settle()
        #expect(isFlat(app), "a take with no sound shows the bars of the attempt before it")
        #expect(app.viewModel.inputLevel.reading == .noSound)
        await app.viewModel.stopRecording()
    }

    @Test("Bars of a start that failed after some sound don't stay for the next take")
    func afterFailedStart() async throws {
        let app = try App()
        defer { app.remove() }
        app.capture.startCaptureError = Refused()
        app.capture.onStartCapture = {
            for _ in 0..<20 { app.play() }
            await waitUntil("bars of the failing start") { !self.isFlat(app) }
        }
        await app.viewModel.startRecording()
        #expect(app.viewModel.state != .recording)

        app.capture.startCaptureError = nil
        app.capture.onStartCapture = nil
        try await expectFlatSilentTake(app)
    }

    @Test("Bars of sound that came in after a take failed don't stay for the next one")
    func afterFailedTake() async throws {
        let app = try App()
        defer { app.remove() }
        let gate = Gate()
        _ = try await app.start(.wav)
        app.capture.onEndDelivery = { await gate.wait() }
        app.capture.simulateStreamError("gone")
        app.play()
        await waitUntil("bars of the late sound") { !self.isFlat(app) }
        gate.release()
        await app.teardownEnds()

        app.capture.onEndDelivery = nil
        try await expectFlatSilentTake(app)
    }
}

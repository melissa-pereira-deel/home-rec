//
//  EncoderFinishing.swift
//  HomeRecTests
//
//  Closing a take's file the way the recorder does.
//
//  `M4AEncoder.finalize()` waits only `finalizeBudget` for AVFoundation to
//  close the file, then throws `M4AFinishPending`: not a failure, but "still
//  closing, wait without blocking". `AudioRecorder.stopRecording` does that
//  wait. A test that calls `finalize()` directly and lets the error out fails
//  whenever the machine is busy enough for the close to outlast the budget,
//  which says nothing about the file it wanted to test.
//

@testable import HomeRec

extension AudioFileEncoder {
    /// `finalize()`, then the suspending wait the recorder makes when the
    /// file is still closing. Tests of the budget itself call `finalize()`.
    nonisolated func finalizeAndWaitForClose() async throws {
        do {
            try finalize()
        } catch let pending as M4AFinishPending {
            try await pending.waitForClose()
        }
    }
}

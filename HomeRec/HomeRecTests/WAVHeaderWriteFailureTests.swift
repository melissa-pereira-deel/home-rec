//
//  WAVHeaderWriteFailureTests.swift
//  HomeRecTests
//
//  A WAV header that cannot be written must be reported, never fatal.
//
//  The header used to be written with the nonthrowing `FileHandle.write(_:)`,
//  which signals a failed write by raising an Objective-C exception that Swift
//  cannot catch: the process dies, mid-take or on Stop, with nothing reported.
//  A unit test cannot fill a disk, but it can hand the writer a handle whose
//  writes fail (EBADF), which raises the same exception through the same call.
//  Against the old code every test here kills the test process rather than
//  failing an expectation.
//

import Testing
import Foundation
import AVFoundation
import Darwin
@testable import HomeRec

struct WAVHeaderWriteFailureTests {

    // MARK: - Helpers

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("wav-header-failure-\(UUID().uuidString).wav")
    }

    /// One 1,024-frame stereo 48 kHz buffer: 4,096 bytes once written as Int16.
    private func makeBuffer() -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
        buffer.frameLength = 1024
        for channel in 0..<2 {
            for frame in 0..<1024 {
                buffer.floatChannelData![channel][frame] = Float(frame % 64) / 64.0 - 0.5
            }
        }
        return buffer
    }

    private func readUInt32LE(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
    }

    /// A handle on `url` that can only read, so any write through it fails with
    /// EBADF — the stand-in for a full or vanished volume.
    private static func readOnlyHandle(_ url: URL) throws -> FileHandle {
        try WAVWriter.createOutput(url).close()
        return try FileHandle(forReadingFrom: url)
    }

    /// Makes `descriptor` read-only for the duration of `body`, then restores
    /// it, keeping the original open file (and its write position) intact.
    ///
    /// This is how a failure is confined to the in-place header rewrite alone:
    /// the data writes on either side of it go through the untouched descriptor.
    private func withDescriptorReadOnly(
        _ descriptor: Int32, at url: URL, _ body: () throws -> Void
    ) throws {
        let saved = dup(descriptor)
        let readOnly = open(url.path, O_RDONLY)
        try #require(saved >= 0 && readOnly >= 0)
        defer {
            dup2(saved, descriptor)
            close(saved)
            close(readOnly)
        }
        try #require(dup2(readOnly, descriptor) == descriptor)
        try body()
    }

    // MARK: - The header written when the take starts

    @Test("A header that cannot be written when the take starts is reported, not fatal")
    func startHeaderFailureThrows() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = WAVWriter(openForWriting: Self.readOnlyHandle)

        #expect(throws: WAVWriterError.fileWriteFailed) {
            try writer.createFile(at: url, sampleRate: 48000, channels: 2)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // A writer whose header never landed is not open: a stray buffer is
        // refused rather than appended to a file with no header.
        #expect(throws: WAVWriterError.fileNotOpen) {
            try writer.writeBuffer(makeBuffer())
        }
    }

    // MARK: - The header written on Stop

    @Test("A final header that cannot be written is reported, not fatal")
    func finalHeaderFailureThrows() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var takeHandle: FileHandle?
        let writer = WAVWriter(openForWriting: { url in
            let handle = try WAVWriter.createOutput(url)
            takeHandle = handle
            return handle
        })

        try writer.createFile(at: url, sampleRate: 48000, channels: 2)
        try writer.writeBuffer(makeBuffer())

        // Stop owns and closes this descriptor, so do not restore it afterwards.
        let descriptor = try #require(takeHandle).fileDescriptor
        let readOnly = try FileHandle(forReadingFrom: url)
        defer { try? readOnly.close() }
        try #require(dup2(readOnly.fileDescriptor, descriptor) == descriptor)
        #expect(throws: WAVWriterError.fileWriteFailed) {
            try writer.finalize()
        }
        #expect(throws: WAVWriterError.fileNotOpen) { try writer.finalize() }
        // The audio itself is still on disk for Recover to repair.
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
        #expect(size == 44 + 4096)
    }

    // MARK: - The header rewritten in place during the take

    @Test("An in-place header rewrite that fails does not end the take")
    func inPlaceHeaderFailureIsNotFatal() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var takeHandle: FileHandle?
        let writer = WAVWriter(openForWriting: { url in
            let handle = try WAVWriter.createOutput(url)
            takeHandle = handle
            return handle
        })
        let buffer = makeBuffer()

        try writer.createFile(at: url, sampleRate: 48000, channels: 2)
        try writer.writeBuffer(buffer)
        let descriptor = try #require(takeHandle).fileDescriptor

        // Only the header rewrite sees the failure. It must neither throw nor
        // take the process down: `finalize()` writes the authoritative header.
        try withDescriptorReadOnly(descriptor, at: url) {
            writer.updateHeaderInPlace()
            writer.updateHeaderInPlace()
        }

        // The take carries on: the next data write succeeds, and so does Stop.
        try writer.writeBuffer(buffer)
        try writer.finalize()

        let bytes = [UInt8](try Data(contentsOf: url))
        #expect(bytes.count == 44 + 2 * 4096)
        #expect(readUInt32LE(bytes, 40) == 2 * 4096)
        #expect(readUInt32LE(bytes, 4) == 36 + 2 * 4096)
    }

    @Test("After an in-place header failure, the next data write decides whether the take ends")
    func nextDataWriteReportsAfterInPlaceFailure() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var takeHandle: FileHandle?
        let writer = WAVWriter(openForWriting: { url in
            let handle = try WAVWriter.createOutput(url)
            takeHandle = handle
            return handle
        })
        let buffer = makeBuffer()

        try writer.createFile(at: url, sampleRate: 48000, channels: 2)
        try writer.writeBuffer(buffer)
        let descriptor = try #require(takeHandle).fileDescriptor

        try withDescriptorReadOnly(descriptor, at: url) {
            writer.updateHeaderInPlace()
            // The failure persists, so the data write is the one that reports it,
            // through the same typed error the recorder already turns into one
            // visible message (BL-173).
            #expect(throws: WAVWriterError.fileWriteFailed) {
                try writer.writeBuffer(buffer)
            }
        }
    }
}

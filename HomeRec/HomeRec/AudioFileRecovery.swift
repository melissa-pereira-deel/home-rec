//
//  AudioFileRecovery.swift
//  HomeRec
//
//  BL-140: telling a crash-interrupted recording from a normally-finished one,
//  and making the interrupted one playable.
//
//  Every detector here is MEASURED against real finalized/crash-snapshot pairs
//  (see private/reports/2026-07-30-bl100-daw-spike-results.md's sibling, the
//  BL-140 detector spike). None of it is inferred from documentation:
//
//    WAV   header dataSize != fileSize - 44   → finalize() writes the exact size,
//                                               the periodic rewrite lags (BL-022)
//    M4A   a top-level `moof` box exists      → finishWriting() consolidates
//                                               fragments, so a finished file is
//                                               flat `ftyp mdat moov` (BL-016)
//    FLAC  bytes 4...41 are all zero          → STREAMINFO is written only at
//                                               close(); everything else, including
//                                               VORBIS_COMMENT, is already in place
//
//  The format→handler mapping lives on `AudioFormat` (one exhaustive switch the
//  compiler checks), NOT in the scanner. A `switch` on file extension in the
//  scanner is the shape that let BL-012 ship without durability — see BL-018.
//

import Foundation
import AVFoundation

nonisolated enum AudioFileRecoveryError: Error, LocalizedError, Equatable {
    case unreadable
    case notRepairable
    case repairFailed
    case recordingChanged
    /// The decoder gave nothing. That says little about the file: damage in its
    /// first block alone does this, with all the rest of the sound still there.
    case noReadableAudio

    var errorDescription: String? {
        switch self {
        case .unreadable:     return "The recording couldn't be read"
        case .notRepairable:  return "This recording is too short to recover"
        case .repairFailed:   return "The recording couldn't be repaired"
        case .recordingChanged:
            return "This recording changed since it was listed. The list has been refreshed."
        case .noReadableAudio: return "Home Rec couldn't read any audio in this recording"
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .unreadable:     return "Check that the file still exists and is readable"
        case .notRepairable:  return "Recordings shorter than about a tenth of a second contain no audio to recover"
        case .repairFailed:   return "Check that there is enough free disk space, then try again"
        case .recordingChanged: return nil
        case .noReadableAudio: return "The file has not been changed"
        }
    }
}

/// Type-level, because detection happens with no encoder instance — the file is
/// found on disk long after the process that wrote it died.
nonisolated protocol AudioFileRecovering {
    /// True when the file was never finalized (crash / force-quit).
    static func isUnfinalized(at url: URL) throws -> Bool

    /// Whether a repair would actually yield playable audio. A file can be
    /// unfinalized *and* beyond saving — a FLAC with no encoded packet, say.
    static func isRepairable(at url: URL) throws -> Bool

    /// Make a playable copy of the file, if it needs one. Runs off the main
    /// actor and only reads the file: `RepairJob.install` replaces it later.
    static func prepareRepair(_ job: RepairJob) throws -> RepairJob.Outcome
}

nonisolated extension AudioFileRecovering {
    /// The whole repair in one call, for a caller that may wait for all of it.
    /// The Recover Recordings window does its two halves apart.
    ///
    /// Atomic: a crash midway leaves either the original or a valid repaired
    /// file, never a hybrid. Returns the identity to remember if the repaired
    /// file is still present.
    static func repair(at url: URL, expectedIdentity: FileIdentity) throws -> FileIdentity? {
        guard let source = FileVersion(atPath: url.standardizedFileURL.path) else {
            throw AudioFileRecoveryError.unreadable
        }
        let job = RepairJob(url: url, source: source)
        return try job.install(job.prepare(with: Self.self), expectedIdentity: expectedIdentity)
    }

    static func repair(at url: URL) throws {
        guard let identity = FileIdentity(atPath: url.standardizedFileURL.path) else {
            throw AudioFileRecoveryError.unreadable
        }
        _ = try repair(at: url, expectedIdentity: identity)
    }
}

// MARK: - Shared helpers

nonisolated enum RecoveryIO {
    static func size(of url: URL) throws -> Int {
        guard let n = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int else {
            throw AudioFileRecoveryError.unreadable
        }
        return n
    }

    /// Read the first `count` bytes without paging in the whole recording — these
    /// files can be hours long and we only ever need the header.
    static func head(of url: URL, _ count: Int) throws -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw AudioFileRecoveryError.unreadable
        }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: count)) ?? Data()
    }

    /// `replaceItemAt` is one move within a volume, so an interrupted repair can
    /// never leave a half-patched take. (APFS swaps the two files and then
    /// deletes the old one; HFS+, exFAT and FAT32 rename the copy over it.)
    ///
    /// `source` is compared last, right before the move.
    static func replace(_ url: URL, with temp: URL, source: FileVersion, expectedIdentity: FileIdentity) throws -> FileIdentity? {
        let staged = FileIdentity(atPath: temp.path)
        let path = url.standardizedFileURL.path
        guard FileIdentity(atPath: path) == expectedIdentity, FileVersion(atPath: path) == source else {
            throw AudioFileRecoveryError.recordingChanged
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } catch {
            throw AudioFileRecoveryError.repairFailed
        }
        // Replacement can preserve the original's creation date. Check the
        // staged inode before remembering the identity now at the path.
        guard let staged, let installed = FileIdentity(atPath: path),
              installed == staged || (staged.fileNumber != nil && staged.fileNumber == installed.fileNumber)
        else { return nil }
        return installed
    }

    static func uint32LE(_ d: Data, _ offset: Int) -> UInt32 {
        guard d.count >= offset + 4 else { return 0 }
        return UInt32(d[offset]) | (UInt32(d[offset + 1]) << 8)
            | (UInt32(d[offset + 2]) << 16) | (UInt32(d[offset + 3]) << 24)
    }
}

// MARK: - WAV

nonisolated extension WAVWriter: AudioFileRecovering {

    /// The 44-byte canonical header this writer emits.
    static let headerByteCount = 44

    static func isUnfinalized(at url: URL) throws -> Bool {
        let total = try RecoveryIO.size(of: url)
        guard total > headerByteCount else { return true }   // header-only: never finalized

        let head = try RecoveryIO.head(of: url, headerByteCount)
        guard head.count == headerByteCount,
              head.prefix(4) == Data("RIFF".utf8) else { throw AudioFileRecoveryError.unreadable }

        // `finalize()` stamps the exact byte count; the periodic rewrite lags by up
        // to `headerUpdateInterval` buffers. A mismatch therefore means the file
        // was still being written. (A crash landing exactly on a rewrite boundary
        // is indistinguishable — and harmless, since that file is already correct.)
        return Int(RecoveryIO.uint32LE(head, 40)) != total - headerByteCount
    }

    static func isRepairable(at url: URL) throws -> Bool {
        try RecoveryIO.size(of: url) > headerByteCount
    }

    /// The `data` chunk size to stamp when repairing a file of `totalBytes`.
    ///
    /// Clamps rather than narrows (BL-170). `UInt32(total - headerByteCount)`
    /// **traps** on a file larger than 4 GiB — so the tool that exists to rescue
    /// an interrupted take would crash on exactly the oversized file the old
    /// writer could produce. Nothing creates such a file any more, but ones
    /// already on disk outlive the fix.
    ///
    /// Clamping repairs to a valid 4 GiB WAV rather than refusing: audio past the
    /// RIFF ceiling is unaddressable by the format regardless, and a playable
    /// file holding the first ~6 hours beats an unreadable one holding
    /// everything.
    ///
    /// Split out from `prepareRepair` so the boundary is testable without a
    /// 4 GiB fixture.
    static func repairableDataSize(totalBytes: Int) -> UInt32 {
        let payload = UInt64(max(0, totalBytes - headerByteCount))
        return UInt32(min(payload, UInt64(WAVWriter.maximumDataBytes)))
    }

    static func prepareRepair(_ job: RepairJob) throws -> RepairJob.Outcome {
        guard let total = try? RecoveryIO.size(of: job.url) else { throw AudioFileRecoveryError.unreadable }
        guard total > headerByteCount else { throw AudioFileRecoveryError.notRepairable }
        let dataSize = repairableDataSize(totalBytes: total)
        let copy = try job.copy(headerBytes: headerByteCount) { bytes in
            func put(_ value: UInt32, at offset: Int) {
                bytes[offset]     = UInt8(value & 0xFF)
                bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
                bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
                bytes[offset + 3] = UInt8((value >> 24) & 0xFF)
            }
            // Safe: `dataSize` is clamped to maximumDataBytes, which is derived
            // so that `36 + dataSize` fits UInt32.
            put(dataSize + 36, at: 4)    // RIFF chunk size
            put(dataSize, at: 40)        // data chunk size
        }
        defer { try? copy.close() }
        try job.finish(copy)
        return .replaceWithCopy
    }
}

// MARK: - M4A

nonisolated extension M4AEncoder: AudioFileRecovering {

    /// Walk the top-level box list. `moof` (movie fragment) appears only in a file
    /// whose `finishWriting()` never ran — see the header note.
    private static func topLevelBoxTypes(at url: URL) throws -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw AudioFileRecoveryError.unreadable
        }
        defer { try? handle.close() }

        let total = try RecoveryIO.size(of: url)
        var offset = 0
        var types: [String] = []

        while total - offset >= 8 {
            try handle.seek(toOffset: UInt64(offset))
            guard let header = try handle.read(upToCount: 8), header.count == 8 else { break }

            // Box sizes are big-endian.
            var size = (UInt64(header[0]) << 24) | (UInt64(header[1]) << 16)
                     | (UInt64(header[2]) << 8)  | UInt64(header[3])
            let type = String(decoding: header[4..<8], as: UTF8.self)
            types.append(type)

            if size == 0 { break }                     // extends to EOF
            if size == 1 {                             // 64-bit extended size
                guard let ext = try handle.read(upToCount: 8), ext.count == 8 else { break }
                size = ext.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                guard size >= 16 else { break }
            }
            guard size >= 8, size <= UInt64(total - offset) else { break }
            offset += Int(size)
        }
        return types
    }

    static func isUnfinalized(at url: URL) throws -> Bool {
        try topLevelBoxTypes(at: url).contains("moof")
    }

    /// A fragmented M4A already plays; recovery is purely "stop offering it".
    static func isRepairable(at url: URL) throws -> Bool {
        try isUnfinalized(at: url)
    }

    /// The existing fragments already play.
    static func prepareRepair(_ job: RepairJob) throws -> RepairJob.Outcome { .keepAsItIs }
}

// MARK: - FLAC

nonisolated extension FLACEncoder: AudioFileRecovering {

    /// `fLaC` magic (4) + metadata block header (4) + STREAMINFO body (34).
    private static let streamInfoRange = 4..<42
    private static let streamInfoBodyLength = 34

    static func isUnfinalized(at url: URL) throws -> Bool {
        let head = try RecoveryIO.head(of: url, 42)
        guard head.count == 42 else { throw AudioFileRecoveryError.unreadable }
        guard head.prefix(4) == Data("fLaC".utf8) else {
            throw AudioFileRecoveryError.unreadable
        }
        // AVAudioFile reserves the STREAMINFO region up front and fills it only in
        // close(). Everything after it — including VORBIS_COMMENT — is already
        // correct, which is why patching these 38 bytes is a complete repair.
        if head[streamInfoRange].allSatisfy({ $0 == 0 }) { return true }

        // On a full drive, close() can write everything but the length, and
        // players show 0:00. Other programs write such files on purpose, so the
        // block size, rate and depth must be the ones the repair would stamp.
        var ours = head
        patchStreamInfo(&ours, totalSamples: 0)
        guard ours[4..<12] == head[4..<12], ours[18..<26] == head[18..<26] else { return false }
        return try isRepairable(at: url)
    }

    /// Audio begins after the metadata blocks. Below that there is no encoded
    /// packet at all (FLAC emits nothing under one 4608-frame block), so there is
    /// literally nothing to recover — see `minimumEncodableFrames`.
    private static func audioStartOffset(at url: URL) throws -> Int {
        let head = try RecoveryIO.head(of: url, 64)
        guard head.count >= 46 else { throw AudioFileRecoveryError.unreadable }
        // Block after STREAMINFO starts at 42: 1 flag/type byte + 3 length bytes.
        let length = (Int(head[43]) << 16) | (Int(head[44]) << 8) | Int(head[45])
        return 46 + length
    }

    static func isRepairable(at url: URL) throws -> Bool {
        let total = try RecoveryIO.size(of: url)
        guard total > 42 else { return false }
        return total > (try audioStartOffset(at: url))
    }

    /// The encoder's fixed output settings. A recording made by this app is always
    /// 48 kHz / stereo / 24-bit (`AudioRecorder` pins the first two, the FLAC
    /// encoder the third), so these can be restored rather than recovered.
    private static let repairSampleRate: UInt64 = 48_000
    private static let repairChannels: UInt64 = 2
    private static let repairBitsPerSample: UInt64 = 24

    private static func patchStreamInfo(_ bytes: inout Data, totalSamples: UInt64) {
        // Metadata block header: STREAMINFO (type 0), not last — VORBIS_COMMENT
        // follows it and carries the last-block flag.
        bytes[4] = 0x00
        bytes[5] = 0x00
        bytes[6] = 0x00
        bytes[7] = UInt8(streamInfoBodyLength)

        // min/max block size — fixed by this encoder.
        let blockSize = UInt16(FLACEncoder.minimumEncodableFrames)
        bytes[8]  = UInt8(blockSize >> 8);  bytes[9]  = UInt8(blockSize & 0xFF)
        bytes[10] = UInt8(blockSize >> 8);  bytes[11] = UInt8(blockSize & 0xFF)

        // min/max frame size: 0 means "unknown", which the format permits.
        for i in 12..<18 { bytes[i] = 0 }

        // 20b sample rate | 3b (channels-1) | 5b (bitsPerSample-1) | 36b total.
        let packed = (repairSampleRate << 44)
            | ((repairChannels - 1) << 41)
            | ((repairBitsPerSample - 1) << 36)
            | (totalSamples & 0xF_FFFF_FFFF)
        for i in 0..<8 { bytes[18 + i] = UInt8((packed >> (56 - 8 * UInt64(i))) & 0xFF) }

        // MD5 all-zero = "not computed". Legal, and recomputing it would mean
        // hashing the decoded audio for no user-visible benefit.
        for i in 26..<42 { bytes[i] = 0 }
    }

    /// Decode the repaired file to learn its true length. Measured at ~0.7 ms per
    /// second of audio — about 2.4 s for a one-hour recording — which is why this
    /// is worth doing: leaving `totalSamples` at the "unknown" sentinel produces a
    /// file that decodes perfectly but reports **0:00** everywhere, and a recovery
    /// feature that hands back a take showing zero duration undermines the exact
    /// trust it exists to create.
    ///
    /// Throws only when the repair was given up.
    private static func countFrames(for job: RepairJob) throws -> UInt64? {
        guard let file = try? AVAudioFile(forReading: job.temporaryURL),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: FLACEncoder.minimumEncodableFrames)
        else { return nil }
        var total: UInt64 = 0
        while true {
            // The last packet of a take cut short is usually incomplete.
            guard (try? autoreleasepool { try file.read(into: buffer) }) != nil else { break }
            if buffer.frameLength == 0 { break }
            total += UInt64(buffer.frameLength)
            try job.reach(.counted(total))
        }
        return total > 0 ? total : nil
    }

    static func prepareRepair(_ job: RepairJob) throws -> RepairJob.Outcome {
        guard let repairable = try? isRepairable(at: job.url) else { throw AudioFileRecoveryError.unreadable }
        guard repairable else { throw AudioFileRecoveryError.notRepairable }

        // Pass 1: a valid header with an unknown length, enough to decode.
        var header = Data()
        let copy = try job.copy(headerBytes: streamInfoRange.upperBound) {
            patchStreamInfo(&$0, totalSamples: 0)
            header = $0
        }
        defer { try? copy.close() }

        // Pass 2: stamp the real length. Without one nothing could be read:
        // a full disk can leave less than one frame, or the first one can be
        // damaged. A header without a length would only make the row go away.
        guard let frames = try countFrames(for: job) else {
            // The drive may have gone instead, and then nothing is known.
            guard FileVersion(atPath: job.temporaryURL.path) != nil else { throw AudioFileRecoveryError.repairFailed }
            throw AudioFileRecoveryError.noReadableAudio
        }
        patchStreamInfo(&header, totalSamples: frames)
        // In place: a second copy may not fit on a drive that filled up.
        guard (try? copy.seek(toOffset: 0)) != nil else { throw AudioFileRecoveryError.repairFailed }
        try RepairJob.append(header, to: copy)
        try job.finish(copy)
        return .replaceWithCopy
    }
}

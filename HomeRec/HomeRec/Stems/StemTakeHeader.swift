//
//  StemTakeHeader.swift
//  HomeRec
//
//  Whether a take's container was ever finalized, read off the main actor.
//
//  The rules are those of the recorder's recovery detectors
//  (`AudioFormat.recovery`, where each is explained and was measured). They
//  are repeated here because the detectors' conformances belong to the main
//  actor, and this read must not run there: the take may be a file iCloud has
//  evicted, which is downloaded as it is opened, or sit on a share that has
//  stopped answering. `StemTakeHeaderTests` holds the two to the same answers.
//

import Foundation

nonisolated enum StemTakeHeader {
    /// Blocking: call it through `StemQueueFileSystem`, on a GCD thread.
    ///
    /// A file that can't be read counts as unfinalized, so a doubt never
    /// hands it to the engine.
    static func isUnfinalized(atPath path: String, format: AudioFormat) -> Bool {
        let check: (FileHandle) throws -> Bool?
        // Exhaustive with no `default`, so a new format must be decided.
        switch format {
        case .wav: check = wav
        case .m4a: check = m4a
        case .flac: check = flac
        // Never split, and never recovered.
        case .mp3: return false
        }
        guard let handle = FileHandle(forReadingAtPath: path) else { return true }
        defer { try? handle.close() }
        return ((try? check(handle)) ?? nil) ?? true
    }

    /// The header's data size is exact only after a clean close.
    private static func wav(_ handle: FileHandle) throws -> Bool? {
        let headerBytes = 44
        let total = Int(try handle.seekToEnd())
        guard total > headerBytes else { return true }
        try handle.seek(toOffset: 0)
        guard let head = try handle.read(upToCount: headerBytes), head.count == headerBytes,
              head.prefix(4) == Data("RIFF".utf8) else { return nil }
        let dataSize = head[40..<44].reversed().reduce(0) { $0 << 8 | Int($1) }
        return dataSize != total - headerBytes
    }

    /// A clean close folds the movie fragments (`moof`) away.
    private static func m4a(_ handle: FileHandle) throws -> Bool? {
        let total = try handle.seekToEnd()
        var offset: UInt64 = 0
        while total - offset >= 8 {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 8), header.count == 8 else { break }
            if header.suffix(4) == Data("moof".utf8) { return true }
            var size = header.prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if size == 1 {
                // A 64-bit size follows.
                guard let long = try handle.read(upToCount: 8), long.count == 8 else { break }
                size = long.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard size >= 16 else { break }
            }
            // Zero runs to the end of the file; the rest can't be a box.
            guard size >= 8, size <= total - offset else { break }
            offset += size
        }
        return false
    }

    /// The stream information is blank until a clean close fills it in.
    private static func flac(_ handle: FileHandle) throws -> Bool? {
        guard let head = try handle.read(upToCount: 42), head.count == 42,
              head.prefix(4) == Data("fLaC".utf8) else { return nil }
        return head[4..<42].allSatisfy { $0 == 0 }
    }
}

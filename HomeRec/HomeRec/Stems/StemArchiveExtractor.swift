//
//  StemArchiveExtractor.swift
//  HomeRec
//
//  Unpacks a model archive (`.aar`) into a directory of its own, treating the
//  archive as hostile.
//
//  Why hostile, when its SHA-256 was already checked: the hash proves the
//  bytes are the ones that were pinned, not that the pinned archive is well
//  made, and a locally chosen archive is pinned by whoever chose it. An
//  extractor that follows a `..` or a link writes anywhere the app can, so the
//  checks are here whatever came before.
//
//  AppleArchive only decompresses. The entries are parsed here, not by its
//  decoder, so every rule below is this file's own and can be tested with
//  entries the system decoder would refuse first:
//  - every path is checked before anything is written for it, and is relative
//    with no `.`, `..`, empty or unprintable component;
//  - only plain files and directories are created, never a link or a device;
//  - no path appears twice, ignoring case and Unicode form, and a file is
//    opened so that it must not exist and must not be a link;
//  - the number of entries, the size of each and the total are capped while
//    streaming, and sizes are compared as `UInt64` before any conversion, so a
//    hostile 64-bit size can neither trap nor allocate.
//
//  It is blocking work: call it from a thread that may block (the installer's
//  own queue), never from the main actor or the concurrency pool.
//

import AppleArchive
import Foundation
import System

nonisolated enum StemArchiveExtractor {

    /// The most an archive may hold.
    struct Limits: Equatable, Sendable {
        /// A compiled-from package has about eight entries. The cap is there
        /// because an empty file costs the archive almost nothing and the
        /// disk something.
        var maxEntries = 256
        /// Each data blob, extended attributes included.
        var maxEntryBytes: UInt64
        /// All blobs together.
        var maxTotalBytes: UInt64

        init(maxEntries: Int = 256, maxEntryBytes: UInt64, maxTotalBytes: UInt64) {
            self.maxEntries = maxEntries
            self.maxEntryBytes = maxEntryBytes
            self.maxTotalBytes = maxTotalBytes
        }
    }

    /// Why an archive was refused. Anything else thrown is the file system's.
    enum Failure: Error, Equatable, Sendable {
        case unreadable
        /// The directory already exists; extraction only ever writes into a
        /// directory it created itself.
        case stagingExists
        /// Not an `AA01` entry stream, or a field this reader doesn't know.
        case malformed
        /// The stream ended inside an entry.
        case truncated
        /// An absolute path, a `.` or `..` component, an empty component, an
        /// empty path, or one that is not printable UTF-8.
        case unsafePath(String)
        /// Two entries name the same path, ignoring case and Unicode form.
        case duplicateEntry(String)
        /// Anything but a regular file or a directory (symlinks, hard links,
        /// devices, …).
        case unsupportedEntry(String)
        case tooManyEntries
        /// One blob is larger than `maxEntryBytes`.
        case entryTooLarge(String)
        /// The blobs together exceed `maxTotalBytes`.
        case totalTooLarge
        /// Not exactly one top-level `.mlpackage`.
        case noPackage
        /// `shouldContinue` answered false.
        case interrupted
    }

    /// What was unpacked.
    struct Extraction: Equatable, Sendable {
        /// The archive's single top-level `.mlpackage`, inside the directory
        /// given. Anything else the archive carried is beside it.
        let package: URL
        /// Bytes of every file written.
        let bytes: Int64
    }

    /// Unpacks `archive` into `directory`, which must not exist yet. On any
    /// error the directory is deleted again.
    ///
    /// - Parameter shouldContinue: asked before every entry and every
    ///   megabyte. False stops the extraction with `.interrupted`, which is
    ///   how a take that starts now gets the disk to itself.
    static func extract(_ archive: URL, into directory: URL, limits: Limits,
                        shouldContinue: () -> Bool = { true }) throws -> Extraction {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: directory.path) else { throw Failure.stagingExists }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try checkContainer(archive)
            return try withoutActuallyEscaping(shouldContinue) {
                try unpack(archive, into: directory, limits: limits, shouldContinue: $0)
            }
        } catch {
            try? fileManager.removeItem(at: directory)
            throw error
        }
    }

    /// The largest compression block accepted. AppleArchive holds whole blocks
    /// in memory, and the block size is the archive's own word; `aa` writes
    /// 4 MiB blocks.
    private static let maxBlockBytes: UInt64 = 64 << 20

    /// The first twelve bytes of a compressed archive: `pbz`, the algorithm,
    /// and the block size. Read before AppleArchive is given the file.
    private static func checkContainer(_ archive: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: archive) else { throw Failure.unreadable }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count == 12,
              head.prefix(3).elementsEqual("pbz".utf8) else { throw Failure.unreadable }
        let block = head.dropFirst(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard block > 0, block <= maxBlockBytes else { throw Failure.malformed }
    }

    private static func unpack(_ archive: URL, into directory: URL, limits: Limits,
                               shouldContinue: @escaping () -> Bool) throws -> Extraction {
        // One thread: the default is one per core, and a take may start while
        // this runs.
        guard let file = ArchiveByteStream.fileStream(
                  path: FilePath(archive.path), mode: .readOnly, options: [],
                  permissions: FilePermissions(rawValue: 0o644)),
              let decompressed = ArchiveByteStream.decompressionStream(readingFrom: file, threadCount: 1)
        else { throw Failure.unreadable }
        defer {
            try? decompressed.close()
            try? file.close()
        }
        let reader = EntryReader(stream: decompressed, shouldContinue: shouldContinue)
        let fileManager = FileManager.default
        var entries = 0
        var total: UInt64 = 0
        var written: Int64 = 0
        var seen: Set<String> = []
        var packages: Set<String> = []

        while let header = try reader.readHeader() {
            guard shouldContinue() else { throw Failure.interrupted }
            entries += 1
            guard entries <= limits.maxEntries else { throw Failure.tooManyEntries }
            // Sizes first: nothing is read, allocated or written for an entry
            // whose blobs break a cap.
            for blob in header.blobs {
                guard blob.size <= limits.maxEntryBytes else { throw Failure.entryTooLarge(header.path) }
                let (sum, overflow) = total.addingReportingOverflow(blob.size)
                guard !overflow, sum <= limits.maxTotalBytes else { throw Failure.totalTooLarge }
                total = sum
            }
            let components = header.path.split(separator: "/", omittingEmptySubsequences: false)
            guard isSafe(header.path, components: components) else { throw Failure.unsafePath(header.path) }
            let identity = header.path.precomposedStringWithCanonicalMapping.lowercased()
            let target = directory.appendingPathComponent(header.path, isDirectory: header.type == UInt8(ascii: "D"))

            switch header.type {
            case UInt8(ascii: "D"):
                guard seen.insert(identity).inserted else { throw Failure.duplicateEntry(header.path) }
                try reader.skip(header.blobs)
                try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
            case UInt8(ascii: "F"):
                guard seen.insert(identity).inserted else { throw Failure.duplicateEntry(header.path) }
                try fileManager.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
                let handle = try createFile(at: target, path: header.path)
                defer { try? handle.close() }
                for blob in header.blobs {
                    if blob.key == "DAT" {
                        try reader.copy(blob.size) { try handle.write(contentsOf: $0) }
                        written += Int64(blob.size)   // ≤ maxTotalBytes, and on disk: fits
                    } else {
                        try reader.skip([blob])
                    }
                }
            default:
                throw Failure.unsupportedEntry(header.path)
            }
            if let top = components.first, top.hasSuffix(".mlpackage") { packages.insert(String(top)) }
        }
        guard packages.count == 1, let package = packages.first else { throw Failure.noPackage }
        return Extraction(package: directory.appendingPathComponent(package, isDirectory: true), bytes: written)
    }

    /// A NUL would end the path early once it became a C string, after the
    /// component check had passed on the whole of it; the replacement
    /// character stands for bytes that were not UTF-8. Refused with the rest
    /// of the control characters, which no model package uses.
    private static func isSafe(_ path: String, components: [Substring]) -> Bool {
        !path.isEmpty
            && components.allSatisfy { !$0.isEmpty && $0 != ".." && $0 != "." }
            && path.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F && $0 != "\u{FFFD}" }
    }

    /// A new file, opened so that an existing one, or a link, is an error
    /// rather than something to write through.
    private static func createFile(at url: URL, path: String) throws -> FileHandle {
        let descriptor = url.withUnsafeFileSystemRepresentation { name -> Int32 in
            guard let name else { return -1 }
            return open(name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        }
        guard descriptor >= 0 else {
            let code = errno
            if code == EEXIST || code == ELOOP { throw Failure.duplicateEntry(path) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}

/// A minimal `AA01` reader over AppleArchive's decompression stream.
private nonisolated struct EntryReader {
    typealias Failure = StemArchiveExtractor.Failure

    let stream: ArchiveByteStream
    let shouldContinue: () -> Bool

    struct Header {
        var type: UInt8 = 0
        var path = ""
        /// Data blobs, in the order their bytes follow the header.
        var blobs: [(key: String, size: UInt64)] = []
    }

    /// Nil at a clean end of the stream.
    func readHeader() throws -> Header? {
        guard let prefix = try read(6, allowEnd: true) else { return nil }
        guard prefix[0..<4].elementsEqual("AA01".utf8) else { throw Failure.malformed }
        let size = Int(prefix[4]) | Int(prefix[5]) << 8
        guard size >= 6, let body = try read(size - 6, allowEnd: false) else { throw Failure.malformed }

        var header = Header()
        var at = body.startIndex
        func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, body.endIndex - at >= n else { throw Failure.malformed }
            defer { at += n }
            return body[at..<(at + n)]
        }
        func little(_ bytes: ArraySlice<UInt8>) -> UInt64 {
            bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }
        while at < body.endIndex {
            let tag = try take(4)
            let key = String(decoding: tag.prefix(3), as: UTF8.self)
            switch tag.last ?? 0 {
            case UInt8(ascii: "*"): break
            case UInt8(ascii: "1"):
                let value = try take(1)
                if key == "TYP" { header.type = value.first ?? 0 }
            case UInt8(ascii: "2"): _ = try take(2)
            case UInt8(ascii: "4"): _ = try take(4)
            case UInt8(ascii: "8"): _ = try take(8)
            case UInt8(ascii: "P"):
                let length = Int(little(try take(2)))
                let text = try take(length)
                if key == "PAT" { header.path = String(decoding: text, as: UTF8.self) }
            case UInt8(ascii: "A"): header.blobs.append((key, little(try take(2))))
            case UInt8(ascii: "B"): header.blobs.append((key, little(try take(4))))
            case UInt8(ascii: "C"): header.blobs.append((key, little(try take(8))))
            case UInt8(ascii: "F"): _ = try take(4)    // CRC32
            case UInt8(ascii: "G"): _ = try take(20)   // SHA-1
            case UInt8(ascii: "H"): _ = try take(32)   // SHA-256
            case UInt8(ascii: "I"): _ = try take(48)   // SHA-384
            case UInt8(ascii: "J"): _ = try take(64)   // SHA-512
            case UInt8(ascii: "S"): _ = try take(8)    // timespec, seconds
            case UInt8(ascii: "T"): _ = try take(12)   // timespec, seconds + nanoseconds
            default: throw Failure.malformed
            }
        }
        return header
    }

    /// Exactly `count` bytes; nil only for a clean end before the first byte
    /// when `allowEnd`.
    private func read(_ count: Int, allowEnd: Bool) throws -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var filled = 0
        while filled < count {
            let n = try bytes.withUnsafeMutableBytes {
                try stream.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[filled...]))
            }
            if n <= 0 {
                if filled == 0 && allowEnd { return nil }
                throw Failure.truncated
            }
            filled += n
        }
        return bytes
    }

    /// Streams `size` bytes (already capped) to `sink` in 1 MiB chunks.
    func copy(_ size: UInt64, to sink: (Data) throws -> Void) throws {
        var remaining = size
        while remaining > 0 {
            guard shouldContinue() else { throw Failure.interrupted }
            let chunk = Int(min(remaining, 1 << 20))   // ≤ 1 MiB: exact
            guard let bytes = try read(chunk, allowEnd: false) else { throw Failure.truncated }
            try sink(Data(bytes))
            remaining -= UInt64(chunk)
        }
    }

    func skip(_ blobs: [(key: String, size: UInt64)]) throws {
        for blob in blobs { try copy(blob.size) { _ in } }
    }
}

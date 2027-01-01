//
//  DiskImage.swift
//  HomeRecTests
//
//  A real, empty volume of a chosen file system. Some behaviour only exists
//  on a real one: exFAT and FAT32 change a file's number when its first bytes
//  arrive, which no test on the Mac's own disk can show.
//

import Foundation
import Testing
@testable import HomeRec

/// A mounted disk image, hidden from Finder and backed by a growing file that
/// takes a few megabytes. Use `withVolume`, which always unmounts and deletes.
struct DiskImage {
    enum FileSystem: String, Sendable, CustomTestStringConvertible {
        case exFAT = "ExFAT"
        case fat32 = "MS-DOS FAT32"
        case hfsPlus = "HFS+"
        case apfs = "APFS"

        var testDescription: String { rawValue }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Whether this machine lets a process talk to the disk-image service.
    static func isAvailable() async -> Bool {
        (try? await hdiutil("info")) != nil
    }

    let volume: URL
    private let image: URL

    /// Mounts a new volume for `body`, and removes every trace of it whether
    /// `body` returns or throws.
    @MainActor
    /// - Parameter megabytes: over the 100 a recording needs before it may start.
    static func withVolume(
        _ fileSystem: FileSystem, megabytes: Int = 600, _ body: @MainActor (DiskImage) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskImage-\(UUID().uuidString)", isDirectory: true)
        let volume = folder.appendingPathComponent("volume", isDirectory: true)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        let disk = DiskImage(volume: volume, image: folder.appendingPathComponent("disk.sparseimage"))

        let result: Result<Void, any Error>
        do {
            try await hdiutil("create", "-size", "\(megabytes)m", "-type", "SPARSE", "-fs", fileSystem.rawValue,
                              "-volname", "HomeRecTest", disk.image.path)
            try await disk.attach()
            result = .success(try await body(disk))
        } catch {
            result = .failure(error)
        }
        // Fails harmlessly when nothing is mounted. The folder is deleted only
        // once the volume is gone, so this never deletes through a mount.
        _ = try? await hdiutil("detach", "-force", volume.path)
        if !disk.isMounted { try? FileManager.default.removeItem(at: folder) }
        try result.get()
    }

    func attach() async throws {
        try await Self.hdiutil("attach", "-nobrowse", "-noautoopen", "-noverify",
                               "-mountpoint", volume.path, image.path)
        guard isMounted else { throw Failure(description: "the image did not mount at its folder") }
    }

    /// Not forced: this fails while anything on the volume is still open, as
    /// ejecting it in Finder would. Tried a few times, because the system looks
    /// into a new volume by itself for a moment; a file the app keeps open is
    /// still there at the last try.
    func eject() async throws {
        for _ in 0..<3 {
            if (try? await Self.hdiutil("detach", volume.path)) != nil { return }
            try await Task.sleep(for: .seconds(1))
        }
        try await Self.hdiutil("detach", volume.path)
    }

    /// Takes every free byte, and returns the file that holds them.
    func fill() throws -> URL {
        let filler = volume.appendingPathComponent("filler")
        let descriptor = open(filler.path, O_CREAT | O_WRONLY | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw Failure(description: "could not create the filler") }
        defer { close(descriptor) }
        // Smaller and smaller, because a write that doesn't fit takes nothing.
        for size in [1 << 20, 1 << 16, 1 << 12, 512] {
            let chunk = [UInt8](repeating: 0xA5, count: size)
            while write(descriptor, chunk, size) > 0 {}
            guard errno == ENOSPC else { throw Failure(description: "filling stopped with errno \(errno)") }
        }
        fsync(descriptor)
        return filler
    }

    /// Takes free bytes until about `bytes` are left, as a recording would see
    /// it. Reserves them without writing, so this is quick and stays small.
    @discardableResult
    func leaveFree(_ bytes: Int) throws -> URL {
        sync()
        let filler = volume.appendingPathComponent("filler-\(UUID().uuidString)")
        guard let free = DiskSpace.availableBytes(at: filler), free > bytes else {
            throw Failure(description: "there is less than that already")
        }
        let descriptor = open(filler.path, O_CREAT | O_WRONLY | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw Failure(description: "could not create the filler") }
        defer { close(descriptor) }
        let size = free - Int64(bytes)
        var space = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                             fst_offset: 0, fst_length: size, fst_bytesalloc: 0)
        guard fcntl(descriptor, F_PREALLOCATE, &space) == 0, ftruncate(descriptor, size) == 0 else {
            throw Failure(description: "reserving stopped with errno \(errno)")
        }
        fsync(descriptor)
        guard let left = DiskSpace.availableBytes(at: filler), abs(left - Int64(bytes)) < 1 << 20 else {
            throw Failure(description: "the free space did not follow")
        }
        return filler
    }

    /// The nearest a test gets to pulling the drive out: the volume goes at
    /// once, whatever is open on it. The folder it was mounted at stays.
    func pullOut() async throws {
        try await Self.hdiutil("detach", "-force", volume.path)
        guard !isMounted else { throw Failure(description: "the volume is still mounted") }
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
    }

    private var isMounted: Bool {
        var volumeInfo = stat(), parentInfo = stat()
        guard lstat(volume.path, &volumeInfo) == 0,
              lstat(volume.deletingLastPathComponent().path, &parentInfo) == 0 else { return false }
        return volumeInfo.st_dev != parentInfo.st_dev
    }

    /// Suspends rather than blocking a thread the tests share.
    private static func hdiutil(_ arguments: String...) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else {
            let message = String(decoding: errors.fileHandleForReading.availableData, as: UTF8.self)
            throw Failure(description: "hdiutil \(arguments.first ?? "") exited \(status): \(message)")
        }
    }
}

extension DiskImage {
    @MainActor func swapForNewFAT32() async throws {
        try await eject()
        let other = DiskImage(volume: volume, image: image.deletingLastPathComponent().appendingPathComponent("other.sparseimage"))
        try await Self.hdiutil("create", "-size", "600m", "-type", "SPARSE", "-fs", "MS-DOS FAT32", "-volname", "HomeRecTest", other.image.path)
        try await other.attach()
    }
}

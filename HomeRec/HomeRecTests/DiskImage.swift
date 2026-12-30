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
    static func withVolume(_ fileSystem: FileSystem, _ body: @MainActor (DiskImage) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskImage-\(UUID().uuidString)", isDirectory: true)
        let volume = folder.appendingPathComponent("volume", isDirectory: true)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        let disk = DiskImage(volume: volume, image: folder.appendingPathComponent("disk.sparseimage"))

        let result: Result<Void, any Error>
        do {
            // Over the 100 MB a recording needs before it may start.
            try await hdiutil("create", "-size", "600m", "-type", "SPARSE", "-fs", fileSystem.rawValue,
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

    /// One try, for a test of what the app does when macOS asks.
    func ejectAtFirstTry() async throws { try await Self.hdiutil("detach", volume.path) }

    /// Pulled out without asking: whatever is open on it can't be written to
    /// from here on.
    func pullOut() async throws { try await Self.hdiutil("detach", "-force", volume.path) }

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

extension SavedFileCheck {
    /// The app's own rule and the system's own list of drives, for a volume
    /// that is mounted in a test's folder rather than in `/Volumes`.
    static func checkingMounts(of disk: DiskImage) -> SavedFileCheck {
        let volumes = disk.volume.deletingLastPathComponent().path
        return SavedFileCheck { path in
            SavedFileCheck.isOnUnpluggedDrive(path, volumes: volumes) {
                // The temporary folder is behind a link, which the list doesn't show.
                Set(SavedFileCheck.mountPoints().map {
                    $0.hasPrefix("/private/var/") ? String($0.dropFirst("/private".count)) : $0
                })
            }
        }
    }
}

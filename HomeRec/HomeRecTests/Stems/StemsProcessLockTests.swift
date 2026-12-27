//
//  StemsProcessLockTests.swift
//  HomeRecTests
//
//  The lock that keeps two running copies of the app off one stems folder,
//  against a second process that really holds it.
//

import Foundation
import os
import Testing
@testable import HomeRec

@MainActor
struct StemsProcessLockTests {

    private func makeFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("stems-lock-\(UUID().uuidString)/Stems", isDirectory: true)
    }

    private func remove(_ folder: URL) { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

    /// Whether anyone at all has the lock now, asked as another process would.
    private func isLocked(_ folder: URL) throws -> Bool {
        let descriptor = open(folder.appendingPathComponent(StemsProcessLock.fileName).path, O_RDWR | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0
    }

    @Test("Making the lock touches nothing; asking for it creates the folder and holds it for good")
    func acquiresAFreeLock() async throws {
        let folder = makeFolder()
        defer { remove(folder) }
        let lock = StemsProcessLock(directory: folder) { Issue.record("nobody else has it") }
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        #expect(await lock.acquire() == .held)
        #expect(try isLocked(folder))
        withExtendedLifetime(lock) {}
    }

    @Test("A lock another process has is waited for, and is ours as soon as that process has crashed")
    func waitsForAnotherProcess() async throws {
        let folder = makeFolder()
        defer { remove(folder) }
        let other = try await OtherCopy(holdingLockIn: folder)
        let isBusy = OSAllocatedUnfairLock(initialState: 0)
        let lock = StemsProcessLock(directory: folder) { isBusy.withLock { $0 += 1 } }
        var outcome: StemsProcessLock.Outcome?
        let waiting = Task { outcome = await lock.acquire() }

        await waitUntil("the lock to be found taken") { isBusy.withLock { $0 } == 1 }
        await settle()
        #expect(outcome == nil)

        other.crash()
        await waitUntil("the lock") { outcome != nil }
        await waiting.value
        #expect(outcome == .held)
        #expect(try isLocked(folder))
        #expect(isBusy.withLock { $0 } == 1)
    }

    /// A helper the app started may outlive it, and must not keep the lock.
    @Test("A child process does not inherit the lock")
    func childrenDoNotInheritIt() async throws {
        let folder = makeFolder()
        defer { remove(folder) }
        var lock: StemsProcessLock? = StemsProcessLock(directory: folder)
        #expect(await lock?.acquire() == .held)

        // Not `Process`, which closes every file it isn't told to pass on.
        var child = pid_t()
        let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("600"), nil]
        defer { arguments.forEach { free($0) } }
        #expect(posix_spawn(&child, "/bin/sleep", nil, nil, arguments, nil) == 0)
        defer {
            kill(child, SIGKILL)
            waitpid(child, nil, 0)
        }
        #expect(try isLocked(folder))
        lock = nil
        #expect(try !isLocked(folder), "the child still has it")
    }

    @Test("A folder that can't be locked is reported, not waited for")
    func unusableFolder() async throws {
        let folder = makeFolder()
        defer { remove(folder) }
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("a file".utf8).write(to: folder)
        #expect(await StemsProcessLock(directory: folder).acquire() == .unsupported)
    }
}

//
//  RecordingDragTests.swift
//  HomeRecTests
//
//  Which file is the take, decided from values a real drive would report
//  (BL-192). `DiskImageTakeTests` checks the same rules on real volumes.
//

import Foundation
import os
import Testing
@testable import HomeRec

@MainActor
struct RecordingDragTests {

    private struct Folder {
        let url: URL
        var take: URL { url.appendingPathComponent("take.wav") }

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("RecordingDragTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    private func info(device: dev_t = 1, number: ino_t = 8, seconds: Int = 1_000, nanoseconds: Int = 500) -> stat {
        var info = stat()
        info.st_mode = S_IFREG
        info.st_dev = device
        info.st_ino = number
        info.st_birthtimespec = timespec(tv_sec: seconds, tv_nsec: nanoseconds)
        return info
    }

    @Test("A file is the take by its number and creation time, not by the drive's current device")
    func comparison() throws {
        let url = URL(fileURLWithPath: "/Volumes/Drive/take.wav")
        func drag(_ info: stat) throws -> RecordingDrag { try #require(RecordingDrag(url: url, info: info)) }
        let take = try drag(info())
        #expect(try drag(info()) == take)
        #expect(try drag(info(device: 2)) == take, "a reconnected drive can get another device number")
        #expect(try drag(info(number: 9)) != take)
        #expect(try drag(info(seconds: 1_002)) != take)
        #expect(try drag(info(nanoseconds: 501)) != take)

        // Some servers report no creation time. The number still decides.
        let undated = try drag(info(seconds: 0, nanoseconds: 0))
        #expect(try drag(info(seconds: 0, nanoseconds: 0)) == undated)
        #expect(try drag(info(number: 9, seconds: 0, nanoseconds: 0)) != undated)
    }

    @Test("A queued take survives its birth time rounding into the next second only for the same file")
    func roundedBirthTime() throws {
        let url = URL(fileURLWithPath: "/Volumes/Drive/take.wav")
        let seconds = 1_798_593_671
        func drag(_ nanos: Int) throws -> RecordingDrag {
            try #require(RecordingDrag(url: url, info: info(seconds: seconds, nanoseconds: nanos)))
        }
        let next = Date(timeIntervalSince1970: Double(seconds + 1))
        let observed = FileIdentity(fileNumber: 8, creationDate: next)
        let take = try drag(999_999_900)
        #expect(take.isSameFile(as: observed))
        #expect(!take.isSameFile(as: FileIdentity(fileNumber: 9, creationDate: next)))
        #expect(!take.isSameFile(as: FileIdentity(fileNumber: nil, creationDate: next)))
        #expect(!take.isSameFile(as: FileIdentity(fileNumber: 8, creationDate: next.addingTimeInterval(0.5))))
        #expect(try !drag(500).isSameFile(as: observed))
        #expect(try !drag(1_000_000_000).isSameFile(as: observed))
        #expect(!take.isSameFile(as: FileIdentity(fileNumber: 8, creationDate: Date(timeIntervalSince1970: 1e30))))
    }

    /// The date that `FileManager` gives is rounded twice on its way to a second.
    @Test("A real file is itself at every creation time that rounds into the next second")
    func roundedBirthTimeOnDisk() throws {
        let folder = try Folder()
        defer { folder.remove() }
        try Data([1]).write(to: folder.take)
        let seconds = 1_798_593_671
        var rounded = 0, refused: [Int] = []
        for nanos in 999_999_800...999_999_999 {
            var list = attrlist()
            list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            list.commonattr = attrgroup_t(bitPattern: ATTR_CMN_CRTIME)
            var created = timespec(tv_sec: seconds, tv_nsec: nanos)
            try #require(setattrlist(folder.take.path, &list, &created, MemoryLayout<timespec>.size, 0) == 0)
            let take = try #require(RecordingDrag(url: folder.take))
            let identity = try #require(FileIdentity(atPath: folder.take.path))
            if try #require(identity.creationDate).timeIntervalSince1970 >= Double(seconds + 1) { rounded += 1 }
            if !take.isSameFile(as: identity) { refused.append(nanos) }
        }
        #expect(rounded > 0, "this drive keeps creation times less exactly, so nothing was tried")
        #expect(refused.isEmpty, "refused \(refused.count) of \(rounded): \(refused)")
    }

    @Test("The last recording is remembered when its drive comes back with another device number")
    func reconnectedDrive() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let name = "RecordingDragTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try Data("take".utf8).write(to: folder.take)
        let drag = try #require(RecordingDrag(url: folder.take))
        LastRecordingStore(defaults: defaults).save(folder.take, drag: drag)
        try editSavedDrag(in: defaults) { $0["device"] = 4_242 }

        let restored = try #require(LastRecordingStore(defaults: defaults).load())
        #expect(restored.url == folder.take)
        let restoredDrag = try #require(restored.drag)
        #expect(restoredDrag.canStartDrag())

        // Showing a file is one thing. Deleting needs the same volume too.
        restoredDrag.discardUnfinishedFile()
        #expect(FileManager.default.fileExists(atPath: folder.take.path))
        drag.discardUnfinishedFile()
        #expect(!FileManager.default.fileExists(atPath: folder.take.path))

        try Data("take".utf8).write(to: folder.take)
        LastRecordingStore(defaults: defaults).save(folder.take, drag: RecordingDrag(url: folder.take))
        try editSavedDrag(in: defaults) { $0["inode"] = 4_242 }
        #expect(LastRecordingStore(defaults: defaults).load() == nil)
    }

    /// The five keys are what 1.3.0 wrote, so an update still knows the last take.
    private func editSavedDrag(in defaults: UserDefaults, _ edit: (inout [String: Any]) -> Void) throws {
        let data = try #require(defaults.data(forKey: "lastRecordingDrag"))
        var saved = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(saved.keys) == ["url", "device", "inode", "birthSeconds", "birthNanoseconds"])
        edit(&saved)
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: "lastRecordingDrag")
    }

    @Test("Where file numbers change, the open file is the take until it closes and its last number after",
          arguments: [true, false])
    func openTake(encoderSharesItsFile: Bool) throws {
        let folder = try Folder()
        defer { folder.remove() }
        let handle = try WAVWriter.createOutput(folder.take)
        let drag = try #require(RecordingDrag(
            createdAt: folder.take,
            descriptor: encoderSharesItsFile ? handle.fileDescriptor : nil,
            keepsFileNumbers: false
        ))
        #expect(drag.isAtOriginalPath)
        try handle.write(contentsOf: Data("take".utf8))
        try handle.close()
        drag.fileDidClose()
        #expect(drag.canStartDrag())
        let saved = try JSONDecoder().decode(RecordingDrag.self, from: JSONEncoder().encode(drag))
        #expect(saved == drag)
        #expect(saved.canStartDrag())

        try FileManager.default.moveItem(at: folder.take, to: folder.url.appendingPathComponent("moved.wav"))
        #expect(!drag.isAtOriginalPath)
        try Data("fake".utf8).write(to: folder.take)
        #expect(!drag.isAtOriginalPath)
        drag.discardUnfinishedFile()
        #expect(try Data(contentsOf: folder.take) == Data("fake".utf8))
    }

    @Test("Only the open file itself is discarded, before and after an empty close", arguments: [false, true])
    func discardOpenTake(closed: Bool) throws {
        let folder = try Folder()
        defer { folder.remove() }
        let files = FileManager.default
        try WAVWriter.createOutput(folder.take).close()
        let drag = try #require(RecordingDrag(createdAt: folder.take, keepsFileNumbers: false))
        if closed { drag.fileDidClose() }
        let moved = folder.url.appendingPathComponent("moved.wav")
        try files.moveItem(at: folder.take, to: moved)

        try Data().write(to: folder.take)
        drag.discardUnfinishedFile()
        #expect(files.fileExists(atPath: folder.take.path), "deleted another empty file")
        try files.removeItem(at: folder.take)
        try files.createSymbolicLink(at: folder.take, withDestinationURL: moved)
        drag.discardUnfinishedFile()
        #expect(files.fileExists(atPath: folder.take.path), "deleted a link")
        try files.removeItem(at: folder.take)

        try files.moveItem(at: moved, to: folder.take)
        drag.discardUnfinishedFile()
        #expect(!files.fileExists(atPath: folder.take.path))
    }

    /// `flock` refuses a file somebody else has locked, whichever file it is.
    /// A second descriptor in this process stands in for the other owner: the
    /// lock belongs to the open file, not to the process.
    @Test("Another file that its owner has locked is not taken for ours and deleted")
    func lockedByItsOwner() throws {
        let folder = try Folder()
        defer { folder.remove() }
        try WAVWriter.createOutput(folder.take).close()
        let drag = try #require(RecordingDrag(createdAt: folder.take, keepsFileNumbers: false))
        try FileManager.default.moveItem(at: folder.take, to: folder.url.appendingPathComponent("moved.wav"))
        try Data().write(to: folder.take)
        let owner = open(folder.take.path, O_RDONLY)
        defer { close(owner) }
        try #require(flock(owner, LOCK_EX | LOCK_NB) == 0)

        drag.discardUnfinishedFile()
        #expect(FileManager.default.fileExists(atPath: folder.take.path))
    }

    /// How a volume, or somebody else's lock, can answer `flock`.
    enum Locks: CaseIterable {
        case unsupported, alwaysGranted, heldByAnother

        var lock: FileLock {
            switch self {
            case .unsupported:
                { _, _ in errno = ENOTSUP; return -1 }
            case .alwaysGranted:
                { _, _ in 0 }
            case .heldByAnother:
                { _, operation in
                    if operation == LOCK_UN { return 0 }
                    errno = EWOULDBLOCK
                    return -1
                }
            }
        }
    }

    @Test("Where a lock proves nothing, the take is still ours to show, and not to delete", arguments: Locks.allCases)
    func withoutLocks(_ locks: Locks) throws {
        let folder = try Folder()
        defer { folder.remove() }
        let handle = try WAVWriter.createOutput(folder.take)
        let drag = try #require(RecordingDrag(
            createdAt: folder.take, descriptor: handle.fileDescriptor, keepsFileNumbers: false, lock: locks.lock
        ))
        #expect(drag.isAtOriginalPath)
        drag.discardUnfinishedFile()
        #expect(FileManager.default.fileExists(atPath: folder.take.path))

        try handle.write(contentsOf: Data("take".utf8))
        try handle.close()
        drag.fileDidClose()
        #expect(drag.canStartDrag(), "a good take went missing")
    }

    /// On FAT32 another empty file can carry the same numbers. Ours stands in
    /// for it here: the lock on it is refused throughout, not only while we
    /// hold ours, so it proves nothing and the file must stay.
    @Test("A refused lock that does not end with ours is somebody else's")
    func refusalThatStays() throws {
        let folder = try Folder()
        defer { folder.remove() }
        try WAVWriter.createOutput(folder.take).close()
        let ours = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let drag = try #require(RecordingDrag(createdAt: folder.take, keepsFileNumbers: false) { descriptor, operation in
            let first = ours.withLock { ours in
                ours = ours ?? descriptor
                return ours
            }
            if descriptor == first || operation == LOCK_UN { return 0 }
            errno = EWOULDBLOCK
            return -1
        })
        drag.discardUnfinishedFile()
        #expect(ours.withLock { $0 } != nil, "no lock was asked for")
        #expect(FileManager.default.fileExists(atPath: folder.take.path))
    }

    /// An M4A stopped before any audio arrived closes as an empty file.
    @Test("An empty take is not offered as a drag, whatever the volume", arguments: [true, false])
    func emptyTake(keepsFileNumbers: Bool) throws {
        let folder = try Folder()
        defer { folder.remove() }
        try WAVWriter.createOutput(folder.take).close()
        let drag = try #require(RecordingDrag(createdAt: folder.take, keepsFileNumbers: keepsFileNumbers))
        drag.fileDidClose()
        #expect(drag.isAtOriginalPath)
        #expect(!drag.canStartDrag())
        try Data("take".utf8).write(to: folder.take, options: [])
        #expect(drag.canStartDrag())
    }

    @Test("A path that already holds another file than the encoder's is never claimed or deleted")
    func pathTakenOverAtOnce() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let handle = try WAVWriter.createOutput(folder.take)
        defer { try? handle.close() }
        try FileManager.default.removeItem(at: folder.take)
        try Data("fake".utf8).write(to: folder.take)

        let drag = try #require(RecordingDrag(
            createdAt: folder.take, descriptor: handle.fileDescriptor, keepsFileNumbers: false
        ))
        #expect(!drag.isAtOriginalPath)
        drag.discardUnfinishedFile()
        #expect(FileManager.default.fileExists(atPath: folder.take.path))
        #expect(throws: (any Error).self) { try JSONEncoder().encode(drag) }
    }

    /// The stems queue keeps a take for as long as it waits, which can be days
    /// on battery, and saves it together with every other one.
    @Test("What a take hands on neither keeps its file open nor can fail to be saved")
    func handedOn() throws {
        let folder = try Folder()
        defer { folder.remove() }
        // Held open and never told that it closed, as after an M4A that finishes late.
        var drag = RecordingDrag(createdAt: try writtenTake(in: folder), keepsFileNumbers: false)
        let handedOn = try #require(FinalizedTake(
            url: folder.take, file: drag, format: .m4a, sourceKind: .systemAll, duration: 60
        ).file)
        #expect(openDescriptors(for: folder.take) == 1)
        drag = nil
        #expect(openDescriptors(for: folder.take) == 0)

        let identity = try #require(FileIdentity(atPath: folder.take.path))
        #expect(handedOn.isSameFile(as: identity))
        try FileManager.default.removeItem(at: folder.take)
        let saved = try JSONDecoder().decode(RecordingDrag.self, from: JSONEncoder().encode(handedOn))
        #expect(saved.isSameFile(as: identity))
    }

    private func writtenTake(in folder: Folder) throws -> URL {
        try Data("take".utf8).write(to: folder.take)
        return folder.take
    }

    private func openDescriptors(for url: URL) -> Int {
        var info = stat(), wanted = stat()
        guard lstat(url.path, &wanted) == 0 else { return -1 }
        return (0..<getdtablesize()).count {
            fstat($0, &info) == 0 && info.st_ino == wanted.st_ino && info.st_dev == wanted.st_dev
        }
    }
}

//
//  SavedFileCheck.swift
//  HomeRec
//
//  Tells a file that is gone from one whose drive is away, so unplugging a
//  drive never makes Home Rec forget what is on it (BL-186a).
//

import Foundation
import Darwin

/// Looks for a file remembered from an earlier recording or launch.
nonisolated struct SavedFileCheck: Sendable {
    enum Answer: Sendable {
        case here
        /// Its drive is unplugged, or could not say. Don't show the file, but
        /// keep the record: the file may well be there next time.
        case away
        /// Its drive is here, and the file is missing or is another file.
        case gone
    }

    /// Whether a path is on an external drive that is not connected. Never
    /// waits for a drive, so it may be asked on the main actor.
    let isUnplugged: @Sendable (_ path: String) -> Bool

    init(isUnplugged: @escaping @Sendable (_ path: String) -> Bool = { SavedFileCheck.isOnUnpluggedDrive($0) }) {
        self.isUnplugged = isUnplugged
    }

    /// - Parameter isSame: whether the file at `path` is the remembered one, or
    ///   `nil` if no such file could be read there.
    func find(_ path: String, isSame: () -> Bool?) -> Answer {
        // Asked on both sides of looking at the file: a drive that comes or
        // goes in between must not make its files look deleted.
        let wasUnplugged = isUnplugged(path)
        let same = isSame()
        if same == true { return .here }
        if same == nil {
            var info = stat()
            if lstat(path, &info) != 0, errno != ENOENT, errno != ENOTDIR { return .away }
        }
        return wasUnplugged || isUnplugged(path) ? .away : .gone
    }

    func find(_ recording: RecordingDrag) -> Answer {
        find(recording.url.path) { RecordingDrag(url: recording.url).map { $0.isSavedFile(recording) } }
    }

    /// For a recording saved without its identity: any file there will do.
    func find(_ path: String) -> Answer {
        find(path) { FileManager.default.fileExists(atPath: path) ? true : nil }
    }

    /// Whether a creation time that moved by `seconds` can be one file whose
    /// drive was connected in another time zone, or on the other side of a
    /// clock change.
    ///
    /// FAT32 stores local time without saying which, and macOS reads it with
    /// the zone in force when it mounts the drive. All of a file's times then
    /// move together, while its number and size stay. Zones are whole quarters
    /// of an hour, from UTC-12 to UTC+14, so no two are more than 26 hours apart.
    static func isZoneChange(_ seconds: Int) -> Bool {
        seconds != 0 && seconds.magnitude <= 26 * 3_600 && seconds.magnitude.isMultiple(of: 15 * 60)
    }

    /// Whether the volume at `path` is FAT, the only one here that stores local
    /// time: APFS and HFS+ keep UTC, and exFAT notes the zone.
    static func storesLocalTime(_ path: String) -> Bool {
        var volume = statfs()
        guard statfs(path, &volume) == 0 else { return false }
        return withUnsafeBytes(of: volume.f_fstypename) { $0.prefix { $0 != 0 }.elementsEqual("msdos".utf8) }
    }

    /// macOS mounts every external and network drive in `/Volumes`, and takes
    /// its folder away again when the drive goes.
    static func isOnUnpluggedDrive(
        _ path: String, volumes: String = "/Volumes", mountPoints: () -> Set<String> = Self.mountPoints
    ) -> Bool {
        guard path.hasPrefix(volumes + "/") else { return false }
        let drive = path.dropFirst(volumes.count + 1).prefix { $0 != "/" }
        return !drive.isEmpty && !mountPoints().contains("\(volumes)/\(drive)")
    }

    /// The kernel's own list. `MNT_NOWAIT` keeps it from asking the drives, one
    /// of which may be asleep or a server that no longer answers.
    static func mountPoints() -> Set<String> {
        // Room for a few more, in case one arrives between the two calls.
        let capacity = Int(getfsstat(nil, 0, MNT_NOWAIT)) + 8
        var volumes = Array(repeating: statfs(), count: max(capacity, 8))
        let count = getfsstat(&volumes, Int32(volumes.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        return Set(volumes.prefix(max(0, Int(count))).map { volume in
            withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        })
    }
}

/// FAT file numbers repeat across drives. A time-zone shift is credible only
/// on the same volume, with the same byte count and the same shift in both
/// timestamps. The interval between the timestamps survives a remount.
/// Optional in both saved records so older readers ignore it and older
/// records still work with exact timestamps.
nonisolated struct FATFileStamp: Codable, Equatable, Sendable {
    let volumeID: String
    let bytes: Int64
    let modifiedAfterCreation: Int

    static func volumeID(at path: String) -> String? {
        guard SavedFileCheck.storesLocalTime(path) else { return nil }
        // A fresh URL avoids cached resource values from the previous mount.
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard let id = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
              let uuid = UUID(uuidString: id), uuid.uuidString != "00000000-0000-0000-0000-000000000000"
        else { return nil }
        return uuid.uuidString
    }
}

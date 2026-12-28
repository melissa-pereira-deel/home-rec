//
//  StemPath.swift
//  HomeRec
//
//  One spelling per path, computed from its characters alone.
//
//  Foundation's own ways of building and tidying a file URL read the disk,
//  which the main actor must never do for a take: the file may be on a share
//  that has stopped answering. Measured by intercepting the system calls of
//  each (macOS 26.6):
//
//      URL(fileURLWithPath:)        one `lstat`, to learn whether it is a folder
//      appendingPathComponent(_:)   the same
//      standardizedFileURL          a `stat` for a path under `/private` or
//                                   `/var/automount`, and an `lstat` per level
//                                   for one with a `.` or `..` in it
//      resolvingSymlinksInPath()    an `lstat` per level, always
//
//  Passing `isDirectory:` makes the first two free. For the third there is
//  this file. `scripts/check-docs.sh` keeps all of them out of `Stems/`.
//

import Foundation

nonisolated enum StemPath {
    /// The folders that are links into `/private` on every Mac, so that both
    /// spellings name one place.
    private static let linkedIntoPrivate: Set<String> = ["tmp", "var", "etc"]

    /// `path` without empty and `.` components, and with `/private/var/…`
    /// written `/var/…`.
    ///
    /// A `..` stays: what it leads to depends on the links before it, and only
    /// the disk knows those. Such a path still names the right file; it is
    /// merely not recognised as another spelling of it.
    static func canonical(_ path: String) -> String {
        // By scalar: a combining mark after a slash would hide it in a
        // `Character`.
        var components = path.unicodeScalars.split(separator: "/").map(String.init).filter { $0 != "." }
        if components.count > 1, components[0] == "private", linkedIntoPrivate.contains(components[1]) {
            components.removeFirst()
        }
        return (path.unicodeScalars.first == "/" ? "/" : "") + components.joined(separator: "/")
    }

    static func canonical(_ url: URL) -> String { canonical(url.path) }

    /// Whether `path` is somewhere on the volume mounted at `volume`. Both
    /// canonical.
    static func isPath(_ path: String, onVolume volume: String) -> Bool {
        !volume.isEmpty && path.hasPrefix(volume + "/")
    }

    static func fileURL(_ url: URL) -> URL { URL(fileURLWithPath: canonical(url), isDirectory: false) }

    static func folderURL(_ url: URL) -> URL { URL(fileURLWithPath: canonical(url), isDirectory: true) }
}

//
//  StemTakeHeader.swift
//  HomeRec
//
//  Whether a take was ever finalized, as the stems queue needs to know it.
//
//  What a finalized file looks like is for the recorder's recovery detectors to
//  say (`AudioFormat.recovery`). This is only about what the queue does when
//  they can't say. Recovery offers the user nothing it can't read; the queue
//  must never hand such a file to the engine.
//

import Foundation

nonisolated enum StemTakeHeader {
    /// Blocking: call it through `StemQueueFileSystem`, on a GCD thread. The
    /// take may be a file iCloud has evicted, which is downloaded as it is
    /// opened, or sit on a share that has stopped answering.
    ///
    /// A file that can't be read counts as unfinalized. A format without a
    /// detector doesn't, and is not opened: it is never recovered, and never
    /// split either.
    static func isUnfinalized(atPath path: String, format: AudioFormat) -> Bool {
        guard let detector = format.recovery else { return false }
        return (try? detector.isUnfinalized(at: URL(fileURLWithPath: path, isDirectory: false))) ?? true
    }
}

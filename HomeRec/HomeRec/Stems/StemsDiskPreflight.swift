//
//  StemsDiskPreflight.swift
//  HomeRec
//
//  Whether a take's stems fit on its volume, asked before every attempt.
//
//  The promise is that splitting one take is never the reason the next one is
//  refused: free space on the take's volume stays at or above
//  `DiskSpace.stemsReserveBytes`. This check makes a doomed attempt cost
//  nothing: no model load, no temporary folder. The render job then
//  repeats the question while it writes, every 32 MB, because other apps fill
//  disks too; that one belongs to the writer and is not repeated here.
//
//  Every attempt asks again, the restart after a pause included: nothing is
//  remembered, so a disk that filled up during a two-hour take is noticed.
//
//  Both checks measure free space the way the recorder's own start check does
//  (`DiskSpace.availableBytes`), so all three mean the same thing by "free".
//

import Foundation

nonisolated enum StemsDiskPreflight {

    enum Verdict: Equatable, Sendable {
        case fits
        /// Not enough room, or a volume that can't say how much it has. The
        /// reserve protects the next take, so doubt counts as no (unlike the
        /// recorder's own check, where doubt must not cost the user a take).
        case insufficientSpace
        /// The volume did not answer in time. Says nothing about its space.
        case timedOut
    }

    /// Whether writing `required` more bytes leaves the reserve free.
    static func verdict(requiredBytes required: Int64, availableBytes available: Int64?) -> Verdict {
        guard let available, available - max(required, 0) >= DiskSpace.stemsReserveBytes else {
            return .insufficientSpace
        }
        return .fits
    }

    /// Reads the free space on a GCD thread, giving up after `timeout`, and
    /// logs what it found. A free-space read can hang with its volume.
    static func check(
        mix: URL,
        requiredBytes required: Int64,
        jobID: UUID,
        timeout: TimeInterval,
        availableBytes: @escaping @Sendable (URL) -> Int64?
    ) async -> Verdict {
        let read = await StemsBackgroundIO.run(timeout: timeout, orElse: Read.timedOut) {
            .answered(availableBytes(mix))
        }
        guard case .answered(let available) = read else { return .timedOut }
        // Rounded against us, so the figures on the line never look like room
        // the job was then refused.
        StemsLogEvent.preflight.log([
            "job": StemsLogEvent.id(jobID),
            "required_mb": String(megabytes(required, roundedUp: true)),
            "free_mb": available.map { String(megabytes($0, roundedUp: false)) } ?? "unknown",
            "reserve_mb": String(megabytes(DiskSpace.stemsReserveBytes, roundedUp: true))
        ])
        return verdict(requiredBytes: required, availableBytes: available)
    }

    private enum Read: Sendable {
        case answered(Int64?)
        case timedOut
    }

    /// Binary megabytes, the app's unit for disk space.
    private static func megabytes(_ bytes: Int64, roundedUp: Bool) -> Int64 {
        let (whole, rest) = max(bytes, 0).quotientAndRemainder(dividingBy: 1 << 20)
        return roundedUp && rest > 0 ? whole + 1 : whole
    }
}

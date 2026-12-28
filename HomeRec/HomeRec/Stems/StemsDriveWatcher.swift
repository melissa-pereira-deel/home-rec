//
//  StemsDriveWatcher.swift
//  HomeRec
//
//  Keeps Stems out of the way of a drive that is being ejected, and brings the
//  waiting jobs back when one returns (BL-197).
//
//  Before macOS unmounts a volume, the attempt on it is stopped, its files are
//  closed and its temporary folder is deleted. The job stays in the queue.
//

import AppKit
import Foundation

@MainActor
final class StemsDriveWatcher {
    /// Calls back before each unmount until what it returned is released.
    /// `DriveEjectApproval` in the app.
    typealias WatchEjects = @MainActor (@escaping DriveEjectApproval.Prepare) -> AnyObject?

    /// How long to keep off a volume that was about to go. macOS doesn't say
    /// when an eject was refused by something else, so the drive may stay.
    static let ejectGracePeriod: TimeInterval = 30

    private let queue: StemJobQueue
    private let runner: StemJobRunner
    private let clock: any PollClock
    private let center: NotificationCenter
    private var observers: [any NSObjectProtocol] = []
    private var ejects: AnyObject?
    private var graceTimers: [String: Task<Void, Never>] = [:]

    init(queue: StemJobQueue, runner: StemJobRunner, clock: any PollClock,
         workspaceCenter: NotificationCenter, watchEjects: WatchEjects) {
        self.queue = queue
        self.runner = runner
        self.clock = clock
        center = workspaceCenter
        observers = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let volume = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
                // AppKit posts it on the main thread.
                MainActor.assumeIsolated {
                    self?.volumeDidChange(volume.map(StemPath.canonical), isGone: name == NSWorkspace.didUnmountNotification)
                }
            }
        }
        ejects = watchEjects { [weak self] volume in await self?.prepareForEject(of: volume) }
    }

    isolated deinit {
        observers.forEach(center.removeObserver)
        graceTimers.values.forEach { $0.cancel() }
    }

    /// Returns once nothing of Stems' is open on the volume.
    func prepareForEject(of path: String) async {
        let volume = StemPath.canonical(path)
        queue.setBeingEjected(true, volume: volume)
        graceTimers[volume]?.cancel()
        graceTimers[volume] = Task(priority: .utility) { [weak self, clock] in
            guard (try? await clock.sleep(for: Self.ejectGracePeriod)) != nil, !Task.isCancelled else { return }
            self?.volumeDidChange(volume, isGone: false)
        }
        runner.stopUsing(volume: volume)
        await runner.waitUntilUnused(volume: volume)
    }

    private func volumeDidChange(_ volume: String?, isGone: Bool) {
        if let volume {
            graceTimers.removeValue(forKey: volume)?.cancel()
            queue.setBeingEjected(false, volume: volume)
            // Pulled out without an eject: the attempt can only fail now.
            if isGone { runner.stopUsing(volume: volume) }
        }
        Task { [queue] in await queue.drivesDidChange() }
    }
}

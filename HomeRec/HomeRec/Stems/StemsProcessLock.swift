//
//  StemsProcessLock.swift
//  HomeRec
//
//  Keeps two running copies of one app from working the same stems folder.
//
//  "Quit and reopen", in the Screen Recording guide, starts the new copy
//  before the old one ends. Without this the new one could read `queue.json`
//  before the old one's last write, both could run the same job, and the new
//  one's launch sweep would delete an install the old one still had open.
//
//  It is an advisory `flock` on a file beside the queue's. The kernel ties it
//  to the open file and drops it when the process ends, however it ends, so
//  there is no stale lock to find, time out or clean up. For the same reason
//  the app never releases it itself: the last write of the queue is made while
//  quitting, after everything else, and must still be covered.
//
//  Nothing here polls, and nothing in the app waits for it but the stems
//  objects' own start. A lock that is taken costs one thread, asleep in the
//  kernel until the other copy has gone. That thread is not one of GCD's or of
//  the concurrency pool, because a second copy opened on purpose may keep it
//  for hours; it never holds up quitting.
//

import Foundation
import os

nonisolated final class StemsProcessLock: Sendable {

    static let fileName = "queue.lock"

    enum Outcome: Equatable, Sendable {
        /// This process is the only one, until it ends.
        case held
        /// The folder or its volume can't do it (a full disk, a home folder on
        /// a server without locks). The caller goes on as if there were no
        /// other copy, which is nearly always so: the alternative is that such
        /// a Mac never splits anything.
        case unsupported
    }

    let fileURL: URL
    private let directory: URL
    /// Told, on some other thread, that another copy has the lock.
    private let onBusy: @Sendable () -> Void
    /// The open file that carries the lock.
    private let descriptor = OSAllocatedUnfairLock<Int32?>(initialState: nil)

    /// Touches nothing; `acquire()` does.
    init(directory: URL, onBusy: @escaping @Sendable () -> Void = {}) {
        self.directory = directory
        self.onBusy = onBusy
        fileURL = directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    /// Only a test's lock ends before its process.
    deinit {
        if let descriptor = descriptor.withLock({ $0 }) { close(descriptor) }
    }

    /// Creates the folder and the file if they are missing, and returns once no
    /// other process has the lock, however long that takes. Call it once.
    func acquire() async -> Outcome {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                switch open() {
                case .success(let descriptor):
                    if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                        continuation.resume(returning: keep(descriptor))
                    } else if errno == EWOULDBLOCK {
                        onBusy()
                        waitForOtherProcess(descriptor) { continuation.resume(returning: $0) }
                    } else {
                        continuation.resume(returning: giveUp(errno, closing: descriptor))
                    }
                case .failure(let error):
                    continuation.resume(returning: giveUp(error.code.rawValue, closing: nil))
                }
            }
        }
    }

    /// Closed on `exec`: a child process that inherited the file would keep the
    /// lock after this one had ended.
    private func open() -> Result<Int32, POSIXError> {
        // Its failure shows as the file's own, below.
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = Darwin.open(fileURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        return descriptor >= 0 ? .success(descriptor) : .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
    }

    private func waitForOtherProcess(_ descriptor: Int32, then done: @escaping @Sendable (Outcome) -> Void) {
        let thread = Thread { [self] in
            while flock(descriptor, LOCK_EX) != 0 {
                let error = errno
                guard error == EINTR else { return done(giveUp(error, closing: descriptor)) }
            }
            done(keep(descriptor))
        }
        thread.name = "com.mdebritto.homerec.stems.process-lock"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func keep(_ descriptor: Int32) -> Outcome {
        self.descriptor.withLock { $0 = descriptor }
        return .held
    }

    private func giveUp(_ error: Int32, closing descriptor: Int32?) -> Outcome {
        if let descriptor { close(descriptor) }
        Log.stems.error("Could not lock the stems folder (error \(error, privacy: .public)); going on without")
        return .unsupported
    }
}

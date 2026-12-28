//
//  DriveEjectApproval.swift
//  HomeRec
//
//  Lets the app close its files on a drive before macOS ejects it.
//
//  Without this, a file open for reading is enough for Finder to refuse the
//  eject and say that the drive is in use. NSWorkspace's "will unmount" gives
//  no way to ask macOS to wait; Disk Arbitration does. It asks every
//  registered app before it unmounts a volume, and waits for each answer.
//
//  The answer has to be the callback's return value, so the callback blocks.
//  It runs on a queue of its own, which nothing else uses, and never for more
//  than `answerWithin`: macOS takes ten seconds of silence for a refusal
//  (measured on macOS 26). The app never refuses. If a file is still open by
//  then, macOS finds that out for itself.
//

import DiskArbitration
import Foundation

nonisolated final class DriveEjectApproval: Sendable {
    /// Told the path a volume is mounted at. Returns once it may go.
    typealias Prepare = @Sendable (_ volume: String) async -> Void

    static let answerWithin: TimeInterval = 5

    private final class Context: Sendable {
        let prepare: Prepare
        init(_ prepare: @escaping Prepare) { self.prepare = prepare }
    }

    // `DASession` is a CF type the SDK doesn't mark. It is set up once, before
    // anything else can see it, and then only unscheduled.
    private nonisolated(unsafe) let session: DASession
    private let context: Unmanaged<Context>
    private let queue = DispatchQueue(label: "com.mdebritto.HomeRec.drive-eject", qos: .userInitiated)

    /// Nil if macOS gives no session; ejecting then works as without it.
    init?(prepare: @escaping Prepare) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        self.session = session
        context = Unmanaged.passRetained(Context(prepare))
        DARegisterDiskUnmountApprovalCallback(session, nil, { disk, context in
            guard let context,
                  let description = DADiskCopyDescription(disk) as? [String: Any],
                  let volume = description[kDADiskDescriptionVolumePathKey as String] as? URL else { return nil }
            let prepare = Unmanaged<Context>.fromOpaque(context).takeUnretainedValue().prepare
            let isReady = DispatchSemaphore(value: 0)
            Task(priority: .userInitiated) {
                await prepare(volume.path)
                isReady.signal()
            }
            _ = isReady.wait(timeout: .now() + DriveEjectApproval.answerWithin)
            return nil
        }, context.toOpaque())
        DASessionSetDispatchQueue(session, queue)
    }

    deinit {
        DASessionSetDispatchQueue(session, nil)
        // After a callback that is still running, on the same queue.
        queue.async { [context] in context.release() }
    }
}

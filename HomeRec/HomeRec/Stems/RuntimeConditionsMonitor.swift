//
//  RuntimeConditionsMonitor.swift
//  HomeRec
//
//  The live stream of machine state the stems job queue pauses on (BL-189d1).
//
//  Shape: every source is only a *trigger*. When any of them fires, the
//  monitor re-reads one whole `RuntimeConditions` snapshot and yields it if it
//  differs from the last one it yielded. So:
//
//    · notification payloads never cross a thread (the reader re-asks);
//    · two sources firing for one change (thermal and power notifications
//      often arrive together) yield one element, not two;
//    · the memory-pressure dispatch source, which reports changes only, can't
//      leave the monitor believing a stale level.
//
//  All reads and yields happen on one private serial utility queue, so the
//  main actor never pays for an IOKit or `sysctl` call and nothing here
//  shares a queue or a lock with the capture path.
//
//  Nothing starts until `conditions()` is called, and each call starts its own
//  sources. Cancelling the consuming task (or dropping the stream) runs
//  `onTermination`, which cancels every source.
//
//  No timing lives here: the queue owns holds, resume delays and debouncing.
//

import Darwin
import Dispatch
import Foundation
import IOKit.ps
import notify
import os

// MARK: - Contract

/// A stream of machine state for the stems job queue.
nonisolated protocol RuntimeConditionsMonitoring: Sendable {
    /// Yields the current conditions first, then one element per distinct
    /// change, in order. Starts its sources on call; stops them all when the
    /// consuming task is cancelled or the stream is dropped. Never finishes
    /// on its own.
    func conditions() -> AsyncStream<RuntimeConditions>
}

/// Something that can say "the machine state may have changed".
///
/// A seam so tests drive the monitor with fakes, and the live sources'
/// teardown is checked one by one.
nonisolated protocol ConditionChangeSignal: Sendable {
    /// Begins calling `onChange` (on any thread) until the returned
    /// subscription is cancelled. `queue` is the monitor's serial queue, for
    /// sources that need one to deliver on.
    func start(on queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) -> any ConditionChangeSubscription
}

nonisolated protocol ConditionChangeSubscription: Sendable {
    /// Stops the source. Idempotent.
    func cancel()
}

// MARK: - Monitor

nonisolated struct RuntimeConditionsMonitor: RuntimeConditionsMonitoring {

    private let reader: any RuntimeConditionsReading
    private let signals: [any ConditionChangeSignal]

    /// Constructing a monitor starts nothing.
    init(reader: any RuntimeConditionsReading, signals: [any ConditionChangeSignal]) {
        self.reader = reader
        self.signals = signals
    }

    /// The real machine: thermal and Low Power Mode notifications, the
    /// providing power source, and kernel memory pressure.
    static func live(notificationCenter: NotificationCenter = .default) -> RuntimeConditionsMonitor {
        RuntimeConditionsMonitor(
            reader: LiveRuntimeConditionsReader(),
            signals: [
                NotificationSignal(
                    center: notificationCenter,
                    names: [
                        ProcessInfo.thermalStateDidChangeNotification,
                        .NSProcessInfoPowerStateDidChange,
                    ]
                ),
                PowerSourceSignal(),
                MemoryPressureSignal(),
            ]
        )
    }

    func conditions() -> AsyncStream<RuntimeConditions> {
        // Unbounded, not newest-only: a consumer that falls behind still sees
        // every transition in order, and transitions are rare enough (a
        // thermal step, a plug) that the backlog stays a handful of values.
        let (stream, continuation) = AsyncStream.makeStream(
            of: RuntimeConditions.self,
            bufferingPolicy: .unbounded
        )
        let queue = DispatchQueue(label: "com.mdebritto.HomeRec.stems.conditions", qos: .utility)
        let publisher = ConditionsPublisher(reader: reader, continuation: continuation)
        let trigger: @Sendable () -> Void = { queue.async { publisher.refresh() } }

        // Sources first, then the initial read: a change landing between the
        // two is then either in the initial snapshot or re-read by its own
        // trigger, never lost.
        let subscriptions = signals.map { $0.start(on: queue, onChange: trigger) }
        continuation.onTermination = { _ in
            for subscription in subscriptions { subscription.cancel() }
        }
        trigger()
        return stream
    }
}

/// Holds the last yielded value so a refresh yields only on a change.
///
/// Refreshes already run on one serial queue; the lock is what lets the
/// compiler see that, and costs nothing uncontended. It is private to this
/// stream: the capture path never touches it.
private nonisolated final class ConditionsPublisher: Sendable {
    private let reader: any RuntimeConditionsReading
    private let continuation: AsyncStream<RuntimeConditions>.Continuation
    private let lastYielded = OSAllocatedUnfairLock<RuntimeConditions?>(initialState: nil)

    init(reader: any RuntimeConditionsReading, continuation: AsyncStream<RuntimeConditions>.Continuation) {
        self.reader = reader
        self.continuation = continuation
    }

    func refresh() {
        lastYielded.withLock { last in
            // Read inside the lock so two refreshes can't interleave and
            // yield an older snapshot after a newer one.
            let current = reader.read()
            guard current != last else { return }
            last = current
            continuation.yield(current)
        }
    }
}

// MARK: - Live sources

/// Thermal state and Low Power Mode: `ProcessInfo` posts both on a
/// notification centre, from whatever thread noticed the change.
///
/// Selector-based observation rather than the block API, because the block
/// API's token is a non-`Sendable` `NSObjectProtocol` that the subscription
/// would have to carry across threads. Here the observer is our own
/// immutable object, removed by identity.
nonisolated struct NotificationSignal: ConditionChangeSignal {
    let center: NotificationCenter
    let names: [Notification.Name]

    func start(on queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) -> any ConditionChangeSubscription {
        let observer = NotificationTrampoline(onChange: onChange)
        for name in names {
            center.addObserver(observer, selector: #selector(NotificationTrampoline.fire(_:)), name: name, object: nil)
        }
        return NotificationSubscription(center: center, observer: observer)
    }
}

nonisolated final class NotificationTrampoline: NSObject, Sendable {
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    @objc func fire(_ notification: Notification) {
        onChange()
    }
}

private nonisolated struct NotificationSubscription: ConditionChangeSubscription {
    let center: NotificationCenter
    // Held strongly: the centre does not retain selector-based observers, so
    // without this the observer would vanish and changes would stop arriving.
    let observer: NotificationTrampoline

    func cancel() {
        center.removeObserver(observer)
    }
}

/// The providing power source (AC, battery, UPS), through notify(3).
///
/// `kIOPSNotifyPowerSource` fires only when the *providing* source changes,
/// which is all the decision reads; `kIOPSNotifyAnyPowerSource` would also
/// fire on every percent of charge. notify(3) delivers on our queue, so this
/// needs neither the main run loop nor an unmanaged C callback context, which
/// `IOPSNotificationCreateRunLoopSource` would.
nonisolated struct PowerSourceSignal: ConditionChangeSignal {

    func start(on queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) -> any ConditionChangeSubscription {
        var token: Int32 = NOTIFY_TOKEN_INVALID
        let status = notify_register_dispatch(kIOPSNotifyPowerSource, &token, queue) { _ in onChange() }
        // A failed registration leaves an invalid token; the stream then
        // simply doesn't see power changes, and every other source still
        // works. Nothing on the record path depends on this.
        return NotifyTokenSubscription(token: status == NOTIFY_STATUS_OK ? token : NOTIFY_TOKEN_INVALID)
    }
}

nonisolated final class NotifyTokenSubscription: ConditionChangeSubscription {
    private let token: Int32
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    init(token: Int32) {
        self.token = token
    }

    /// Whether libnotify still holds the registration. Asks libnotify rather
    /// than our own flag, so a test sees a `cancel()` that forgot to cancel.
    var isActive: Bool {
        token != NOTIFY_TOKEN_INVALID && notify_is_valid_token(token)
    }

    func cancel() {
        cancelled.withLock { cancelled in
            guard !cancelled, token != NOTIFY_TOKEN_INVALID else { return }
            notify_cancel(token)
            cancelled = true
        }
    }
}

/// Kernel memory pressure. The source reports transitions only; the reader
/// re-reads the current level from `sysctl`, so the event's own data is not
/// needed.
nonisolated struct MemoryPressureSignal: ConditionChangeSignal {

    func start(on queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) -> any ConditionChangeSubscription {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        source.setEventHandler { onChange() }
        source.activate()
        return DispatchSourceSubscription(source: source)
    }
}

nonisolated struct DispatchSourceSubscription: ConditionChangeSubscription {
    let source: any DispatchSourceMemoryPressure

    /// Whether the dispatch source still delivers. For teardown tests.
    var isActive: Bool { !source.isCancelled }

    func cancel() {
        source.cancel()
    }
}

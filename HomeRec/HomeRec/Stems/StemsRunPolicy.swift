//
//  StemsRunPolicy.swift
//  HomeRec
//
//  When stem separation may run, in time.
//
//  `CapabilityProbe.decision` says what the machine's state means at this
//  moment: pause, or run. Acting on that answer alone would let a flapping
//  sensor (thermal state stepping between `.fair` and `.serious`, a loose
//  charger) start and kill attempts for as long as it flaps, each one a model
//  load and a restart from zero. So this file adds time, and only time:
//
//  · Pausing is immediate. A reason that appears is reported in the same turn.
//  · Resuming waits. A reason that clears is kept for its hold, and the hold
//    starts again from its full length if the reason comes back meanwhile.
//  · Sleep is a reason like the others: it starts at `willSleep` and is held
//    for a while after the wake, when a Mac is busiest with everything else.
//    The display waking counts as a wake too: should `didWake` ever be missed,
//    stems would otherwise stay paused until the next launch.
//
//  Every stems delay that comes from the machine or the recorder is a number
//  in `StemsRunPolicy`. The runner keeps none of its own: it asks for the
//  delay owed at launch and after a take, and is told when a machine reason
//  has outlived its hold. Both are kept as deadlines on one clock rather than
//  as waits in a row, so when several are pending the latest one decides and
//  they never add up.
//
//  Nothing here knows about the recorder. A machine pause reaches the stems
//  runner and nothing else, and a take never waits for any of this.
//
//  Clocks: holds are measured on the system's uptime, which stands still while
//  the Mac sleeps, as does the wait itself. A hold interrupted by sleep
//  therefore still owes its remainder at wake: a Mac that went to sleep hot
//  was not observed cooling down.
//

import AppKit

// MARK: - The rules

/// How long each thing that holds separation back keeps doing so after it has
/// ended, and which machine states count. Pure values and functions.
nonisolated struct StemsRunPolicy: Sendable, Equatable {
    /// After launch, while the app and the Mac settle. Also covers the moment
    /// before the machine's state has first been read.
    var delayAtLaunch: TimeInterval = 10
    /// After a take, so a quick retake never lands on a model load that can't
    /// be interrupted.
    var delayAfterTake: TimeInterval = 5
    /// Long, because the engine is itself a cause of heat: resuming the moment
    /// the Mac cools would heat it straight back up.
    var thermalHold: TimeInterval = 60
    /// Long, for the same reason: the engine's own memory is freed by the
    /// pause, which can be all it took to clear the pressure.
    var memoryPressureHold: TimeInterval = 60
    var lowPowerModeHold: TimeInterval = 5
    var batteryHold: TimeInterval = 5
    var delayAfterWake: TimeInterval = 10

    /// The delay the runner owes at one of its own moments.
    func resumeDelay(at moment: StemJobRunner.ResumeMoment) -> TimeInterval {
        switch moment {
        case .launch: delayAtLaunch
        case .takeEnded: resumeDelay(afterClearing: .recording)
        }
    }

    /// How long `reason` still holds separation back once it has ended.
    func resumeDelay(afterClearing reason: StemsPauseReason) -> TimeInterval {
        switch reason {
        case .recording: delayAfterTake
        case .sleep: delayAfterWake
        case .thermal: thermalHold
        case .memoryPressure: memoryPressureHold
        case .lowPowerMode: lowPowerModeHold
        case .battery: batteryHold
        }
    }

    /// Whether an attempt keeps the Mac from falling asleep by itself. On mains
    /// power alone: a UPS is a battery for a power cut, and a Mac that can't
    /// say may be on one.
    static func keepsMacAwake(on source: RuntimeConditions.PowerSource) -> Bool {
        switch source {
        case .ac: true
        case .battery, .ups, .unknown: false
        }
    }

    /// The machine reasons in force under `conditions`.
    ///
    /// What pauses is `CapabilityProbe.decision`'s answer, unchanged. This
    /// adds one level of hysteresis, to memory pressure only: once it has
    /// paused, it is over at `.normal`, not one step under the level that
    /// paused. On a 16 GB Mac, which pauses at `.critical`, resuming at
    /// `.warning` would bring the engine's memory back to a Mac already short
    /// of it, and restart the job over and over. (Thermal state has its own
    /// step built in: it pauses at `.serious` and is over at `.fair`.)
    ///
    /// - Parameter paused: the reasons separation is paused for as these
    ///   conditions arrive, those over but still held included, so a step
    ///   back up to `.warning` during the hold starts the hold again.
    static func machineReasons(
        tier: StemsTier,
        conditions: RuntimeConditions,
        paused: Set<StemsPauseReason>
    ) -> Set<StemsPauseReason> {
        let decision = CapabilityProbe.decision(tier: tier, conditions: conditions)
        var reasons = Set(decision.pauseReasons.map(\.stemsPauseReason))
        if paused.contains(.memoryPressure), conditions.memoryPressure > .normal {
            reasons.insert(.memoryPressure)
        }
        return reasons
    }
}

extension MachinePauseReason {
    /// The job queue's name for this reason, one to one.
    nonisolated var stemsPauseReason: StemsPauseReason {
        switch self {
        case .thermal: .thermal
        case .memoryPressure: .memoryPressure
        case .lowPowerMode: .lowPowerMode
        case .battery: .battery
        }
    }
}

// MARK: - The clockwork

/// Follows the machine's state and the Mac's sleep, applies `StemsRunPolicy`'s
/// holds, and reports the reasons separation must stay paused for.
///
/// An app-lifetime object: `start()` once, after the runner exists. It owns
/// its timing and nothing else; the runner owns what a pause does.
@MainActor
final class StemsMachineStatePolicy {
    private let policy: StemsRunPolicy
    private let tier: StemsTier
    private let monitor: any RuntimeConditionsMonitoring
    private let clock: any PollClock
    private let uptime: @MainActor () -> TimeInterval
    private let workspaceCenter: NotificationCenter
    private let apply: @MainActor (Set<StemsPauseReason>) -> Void
    private let applyPowerSource: @MainActor (RuntimeConditions.PowerSource) -> Void

    /// Reasons whose condition holds right now.
    private var active: Set<StemsPauseReason> = []
    /// Reasons whose condition has ended, with the uptime their hold ends at.
    private var holds: [StemsPauseReason: TimeInterval] = [:]
    /// The reasons last reported.
    private(set) var pauseReasons: Set<StemsPauseReason> = []

    private var conditionsTask: Task<Void, Never>?
    private var holdTask: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []

    /// Shorter waits than this are not worth making. Also absorbs rounding
    /// between the clock that waits and the uptime that judges the wait.
    nonisolated static let tolerance: TimeInterval = 0.001

    /// Constructing one starts nothing.
    ///
    /// - Parameters:
    ///   - clock: waits out holds. Must run on the same time as `uptime`.
    ///   - uptime: the runner's own `uptime`, so its resume delays and these
    ///     holds are deadlines on one scale.
    ///   - workspaceCenter: where `NSWorkspace` posts sleep and wake. Not
    ///     `NotificationCenter.default`, which never carries them.
    ///   - apply: normally the runner's `setMachinePauseReasons(_:)`. Called
    ///     only when the set changes, synchronously with the change.
    ///   - applyPowerSource: normally the runner's `setPowerSource(_:)`. Called
    ///     with every snapshot, before `apply`.
    init(
        policy: StemsRunPolicy = StemsRunPolicy(),
        tier: StemsTier,
        monitor: any RuntimeConditionsMonitoring,
        clock: any PollClock = SystemPollClock(),
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        apply: @escaping @MainActor (Set<StemsPauseReason>) -> Void,
        applyPowerSource: @escaping @MainActor (RuntimeConditions.PowerSource) -> Void = { _ in }
    ) {
        self.policy = policy
        self.tier = tier
        self.monitor = monitor
        self.clock = clock
        self.uptime = uptime
        self.workspaceCenter = workspaceCenter
        self.apply = apply
        self.applyPowerSource = applyPowerSource
    }

    isolated deinit {
        conditionsTask?.cancel()
        holdTask?.cancel()
        observers.forEach(workspaceCenter.removeObserver)
    }

    /// Starts following the machine. Later calls do nothing.
    ///
    /// The first snapshot arrives a moment later, from the monitor's own
    /// queue; until then no machine reason is reported. The runner's launch
    /// delay covers that moment.
    func start() {
        guard conditionsTask == nil else { return }
        // AppKit posts them on the main thread. No queue, so the pause lands
        // inside the notification, before the Mac is allowed to sleep.
        //
        // The display doesn't wake in a dark wake, so its notification never
        // ends the pause while the Mac only naps. It can arrive after
        // `willSleep` when someone touches a Mac already on its way to sleep;
        // the hold then stands still with the uptime and is served after the
        // real wake. Whichever of the two wakes comes second changes nothing.
        observers = [
            workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.macWillSleep() }
            },
            workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.macDidWake() }
            },
            workspaceCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.macDidWake() }
            },
        ]
        let conditions = monitor.conditions()
        conditionsTask = Task(priority: .utility) { [weak self] in
            for await snapshot in conditions {
                self?.conditionsChanged(snapshot)
            }
        }
    }

    // MARK: Events

    private func conditionsChanged(_ conditions: RuntimeConditions) {
        applyPowerSource(conditions.powerSource)
        var now = StemsRunPolicy.machineReasons(tier: tier, conditions: conditions, paused: pauseReasons)
        // Not the monitor's to know: kept across its snapshots.
        if active.contains(.sleep) { now.insert(.sleep) }
        update(active: now)
    }

    private func macWillSleep() {
        update(active: active.union([.sleep]))
    }

    private func macDidWake() {
        update(active: active.subtracting([.sleep]))
    }

    // MARK: Holds

    private func update(active now: Set<StemsPauseReason>) {
        let time = uptime()
        // Only a reason that has just ended starts a hold: later snapshots
        // that still don't have it must not push its end back.
        for reason in active.subtracting(now) {
            holds[reason] = time + policy.resumeDelay(afterClearing: reason)
        }
        for reason in now { holds[reason] = nil }
        active = now
        settle()
    }

    /// Drops the holds that have run out, reports the result if it changed,
    /// and waits for the next one. Judged by deadlines alone, so it does not
    /// matter how often or how late it runs.
    private func settle() {
        let time = uptime()
        holds = holds.filter { $0.value - time > Self.tolerance }

        let reasons = active.union(holds.keys)
        if reasons != pauseReasons {
            pauseReasons = reasons
            apply(reasons)
        }

        holdTask?.cancel()
        holdTask = nil
        guard let next = holds.values.min() else { return }
        let clock = clock
        holdTask = Task(priority: .utility) { [weak self] in
            guard (try? await clock.sleep(for: next - time)) != nil, !Task.isCancelled else { return }
            self?.settle()
        }
    }
}

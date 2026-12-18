//
//  StemsRunPolicyTests.swift
//  HomeRecTests
//
//  The time policy for stem separation: which machine states count, how long
//  each keeps separation paused after it has ended, and sleep. Then the same
//  policy driving the real runner, against takes.
//
//  Time is a manual clock, the machine is a scripted monitor, and sleep and
//  wake are posted on a private notification centre; nothing waits for real
//  and nothing reads this Mac's state.
//
//  A hold that has started is visible as a sleeper on the clock, which is how
//  a test knows a snapshot that changes nothing on the outside has arrived.
//

import Testing
import Foundation
import AppKit
@testable import HomeRec

private nonisolated func machine(
    thermal: ProcessInfo.ThermalState = .nominal,
    lowPower: Bool = false,
    power: RuntimeConditions.PowerSource = .ac,
    memory: RuntimeConditions.MemoryPressure = .normal
) -> RuntimeConditions {
    RuntimeConditions(thermalState: thermal, isLowPowerModeEnabled: lowPower, powerSource: power, memoryPressure: memory)
}

// MARK: - The rules

struct StemsRunPolicyRuleTests {

    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        let tier: StemsTier
        let conditions: RuntimeConditions
        var paused: Set<StemsPauseReason> = []
        let expected: Set<StemsPauseReason>
        var testDescription: String { name }
    }

    static let rows: [Row] = [
        Row(name: "calm", tier: .constrained, conditions: machine(), expected: []),
        Row(name: "thermal fair", tier: .constrained, conditions: machine(thermal: .fair), expected: []),
        Row(name: "thermal serious", tier: .standard, conditions: machine(thermal: .serious), expected: [.thermal]),
        Row(name: "thermal over at fair", tier: .standard, conditions: machine(thermal: .fair), paused: [.thermal], expected: []),
        Row(name: "low power mode", tier: .standard, conditions: machine(lowPower: true), expected: [.lowPowerMode]),
        Row(name: "battery", tier: .standard, conditions: machine(power: .battery), expected: [.battery]),
        Row(name: "a UPS never pauses", tier: .standard, conditions: machine(power: .ups), expected: []),
        Row(name: "on a UPS after battery", tier: .standard, conditions: machine(power: .ups), paused: [.battery], expected: []),
        Row(name: "8 GB pauses at warning", tier: .constrained, conditions: machine(memory: .warning), expected: [.memoryPressure]),
        Row(name: "16 GB does not pause at warning", tier: .standard, conditions: machine(memory: .warning), expected: []),
        Row(name: "16 GB pauses at critical", tier: .standard, conditions: machine(memory: .critical), expected: [.memoryPressure]),
        Row(name: "16 GB paused stays paused at warning", tier: .standard, conditions: machine(memory: .warning),
            paused: [.memoryPressure], expected: [.memoryPressure]),
        Row(name: "16 GB paused is over at normal", tier: .standard, conditions: machine(memory: .normal),
            paused: [.memoryPressure], expected: []),
        Row(name: "another reason does not make warning count", tier: .standard, conditions: machine(thermal: .serious, memory: .warning),
            paused: [.thermal], expected: [.thermal]),
        Row(name: "all at once", tier: .constrained,
            conditions: machine(thermal: .critical, lowPower: true, power: .battery, memory: .critical),
            expected: [.thermal, .lowPowerMode, .battery, .memoryPressure]),
    ]

    @Test("Machine reasons are the probe's decision, plus memory pressure kept until normal", arguments: rows)
    func machineReasons(_ row: Row) {
        #expect(StemsRunPolicy.machineReasons(tier: row.tier, conditions: row.conditions, paused: row.paused) == row.expected)
    }

    @Test("Every delay and hold, in seconds")
    func durations() {
        let policy = StemsRunPolicy()
        #expect(policy.resumeDelay(at: .launch) == 10)
        #expect(policy.resumeDelay(at: .takeEnded) == 5)
        let holds: [StemsPauseReason: TimeInterval] = [
            .recording: 5, .sleep: 10, .thermal: 60, .memoryPressure: 60, .lowPowerMode: 5, .battery: 5,
        ]
        for reason in StemsPauseReason.allCases {
            #expect(policy.resumeDelay(afterClearing: reason) == holds[reason], "\(reason)")
        }
    }
}

// MARK: - The clockwork

@MainActor
private final class PolicyRig {
    let clock = ManualPollClock()
    let center = NotificationCenter()
    let monitor = ScriptedConditionsMonitor([])
    private(set) var reported: [Set<StemsPauseReason>] = []
    private(set) var policy: StemsMachineStatePolicy?

    init(tier: StemsTier = .constrained, starts: Bool = true) {
        policy = StemsMachineStatePolicy(
            tier: tier,
            monitor: monitor,
            clock: clock,
            uptime: { [clock] in clock.now },
            workspaceCenter: center,
            apply: { [weak self] in self?.reported.append($0) }
        )
        if starts { policy?.start() }
    }

    var reasons: Set<StemsPauseReason> { policy?.pauseReasons ?? [] }
    var isHolding: Bool { clock.sleeperCount == 1 }

    func drop() { policy = nil }

    func sleep() { center.post(name: NSWorkspace.willSleepNotification, object: nil) }
    func wake() { center.post(name: NSWorkspace.didWakeNotification, object: nil) }
    func wakeDisplay() { center.post(name: NSWorkspace.screensDidWakeNotification, object: nil) }

    func send(_ conditions: RuntimeConditions, until description: String, _ condition: () -> Bool) async {
        monitor.send(conditions)
        await waitUntil(description, condition)
    }
}

@MainActor
struct StemsMachineStatePolicyTests {

    struct HoldRow: Sendable, CustomTestStringConvertible {
        let reason: StemsPauseReason
        let pausing: RuntimeConditions
        let hold: TimeInterval
        var testDescription: String { "\(reason)" }
    }

    nonisolated static let holdRows = [
        HoldRow(reason: .thermal, pausing: machine(thermal: .serious), hold: 60),
        HoldRow(reason: .memoryPressure, pausing: machine(memory: .warning), hold: 60),
        HoldRow(reason: .lowPowerMode, pausing: machine(lowPower: true), hold: 5),
        HoldRow(reason: .battery, pausing: machine(power: .battery), hold: 5),
    ]

    @Test("A condition pauses at once, and is over only when its hold has passed", arguments: holdRows)
    func pausesAtOnceAndResumesAfterTheHold(_ row: HoldRow) async {
        let rig = PolicyRig()
        await rig.send(row.pausing, until: "the pause") { rig.reasons == [row.reason] }
        #expect(rig.clock.now == 0)

        await rig.send(machine(), until: "the hold to start") { rig.isHolding }
        rig.clock.advance(by: row.hold - 0.1)
        await settle()
        #expect(rig.reasons == [row.reason])
        rig.clock.advance(by: 0.1)
        await waitUntil("the reason to be over") { rig.reasons.isEmpty }
        #expect(rig.reported == [[row.reason], []], "each change is reported once, and nothing else")
    }

    @Test("A condition that keeps coming back starts its hold again from the full length each time")
    func flappingRestartsTheHold() async {
        let rig = PolicyRig()
        for _ in 0..<5 {
            await rig.send(machine(thermal: .serious), until: "the heat to be back") {
                rig.reasons == [.thermal] && !rig.isHolding
            }
            await rig.send(machine(thermal: .fair), until: "the hold to start") { rig.isHolding }
            rig.clock.advance(by: 59)
            await settle()
        }
        #expect(rig.reported == [[.thermal]], "five flaps over five minutes are one pause")
        rig.clock.advance(by: 1)
        await waitUntil("the reason to be over a full hold after the last flap") { rig.reasons.isEmpty }
    }

    @Test("On 16 GB, memory pressure is over only after sixty seconds at normal: a step back to warning starts the hold again")
    func memoryPressureHoldNeedsNormal() async {
        let rig = PolicyRig(tier: .standard)
        await rig.send(machine(memory: .critical), until: "the pause") { rig.reasons == [.memoryPressure] }
        await rig.send(machine(memory: .normal), until: "the hold to start") { rig.isHolding }
        rig.clock.advance(by: 30)
        await rig.send(machine(memory: .warning), until: "the hold to be dropped") { !rig.isHolding }
        rig.clock.advance(by: 3600)
        await settle()
        #expect(rig.reasons == [.memoryPressure])
        await rig.send(machine(memory: .normal), until: "a new hold to start") { rig.isHolding }
        rig.clock.advance(by: 59.9)
        await settle()
        #expect(rig.reasons == [.memoryPressure])
        rig.clock.advance(by: 0.1)
        await waitUntil("the reason to be over") { rig.reasons.isEmpty }
    }

    @Test("Each reason has its own hold, and other changes never push it back")
    func holdsAreIndependent() async {
        let rig = PolicyRig()
        await rig.send(machine(thermal: .serious), until: "the pause") { rig.reasons == [.thermal] }
        await rig.send(machine(thermal: .fair), until: "the thermal hold to start") { rig.isHolding }

        rig.clock.advance(by: 30)
        await rig.send(machine(thermal: .fair, power: .battery), until: "battery to join") { rig.reasons == [.thermal, .battery] }
        rig.clock.advance(by: 10)       // t = 40
        await rig.send(machine(), until: "both holds to be waited for") {
            rig.clock.nextDeadline == 45
        }
        rig.clock.advance(by: 5)        // t = 45: battery's hold
        await waitUntil("battery to be over") { rig.reasons == [.thermal] }
        await waitUntil("the rest of the thermal hold") { rig.clock.nextDeadline == 60 }
        rig.clock.advance(by: 15)       // t = 60
        await waitUntil("the thermal hold to end where it always would have") { rig.reasons.isEmpty }
    }

    @Test("Sleep pauses inside the notification; a snapshot never ends it; it is over ten seconds after the wake")
    func sleepAndWake() async {
        let rig = PolicyRig()
        rig.sleep()
        #expect(rig.reasons == [.sleep], "before the notification returns")

        // Proven seen by the second one, which changes something.
        rig.monitor.send(machine())
        await rig.send(machine(lowPower: true), until: "the snapshots to be applied") { rig.reasons.contains(.lowPowerMode) }
        #expect(rig.reasons == [.sleep, .lowPowerMode])
        await rig.send(machine(), until: "low power's hold to start") { rig.isHolding }
        rig.clock.advance(by: 3600)
        await waitUntil("low power to be over") { rig.reasons == [.sleep] }

        rig.wake()
        await waitUntil("the wake's hold to start") { rig.isHolding }
        rig.clock.advance(by: 9.9)
        await settle()
        #expect(rig.reasons == [.sleep])

        // Back to sleep inside the hold: it starts over.
        rig.sleep()
        rig.wake()
        let again = rig.clock.now + 10
        await waitUntil("the second hold alone to be waited for") { rig.isHolding && rig.clock.nextDeadline == again }
        rig.clock.advance(by: 9.9)
        await settle()
        #expect(rig.reasons == [.sleep])
        rig.clock.advance(by: 0.1)
        await waitUntil("sleep to be over") { rig.reasons.isEmpty }
    }

    @Test("The display waking ends a sleep whose own wake never came, and the two together hold once")
    func aDisplayWakeIsAWake() async {
        let rig = PolicyRig()
        rig.sleep()
        rig.wakeDisplay()
        await waitUntil("the hold to start") { rig.isHolding }
        rig.clock.advance(by: 4)
        // The usual order is either; the second must not start the hold again.
        rig.wake()
        await waitUntil("the rest of the hold to be waited for anew") { rig.clock.sleepsBegun == 2 && rig.isHolding }
        #expect(rig.clock.nextDeadline == 10)
        rig.clock.advance(by: 5.9)
        await settle()
        #expect(rig.reasons == [.sleep])
        rig.clock.advance(by: 0.1)
        await waitUntil("sleep to be over ten seconds after the first of them") { rig.reasons.isEmpty }

        // The display alone going dark and back is no sleep.
        rig.wakeDisplay()
        await settle()
        #expect(rig.reported == [[.sleep], []])
    }

    @Test("A wake with no sleep before it changes nothing")
    func strayWake() async {
        let rig = PolicyRig()
        rig.wake()
        await settle()
        #expect(rig.reported.isEmpty)
        #expect(rig.clock.sleeperCount == 0)
    }

    @Test("Nothing starts before start(), a second start() does nothing, and releasing the policy stops everything")
    func lifecycle() async {
        let rig = PolicyRig(starts: false)
        rig.sleep()
        #expect(rig.monitor.subscriptionCount == 0)
        #expect(rig.reported.isEmpty)
        rig.wake()

        rig.policy?.start()
        rig.policy?.start()
        #expect(rig.monitor.subscriptionCount == 1)

        await rig.send(machine(power: .battery), until: "the pause") { rig.reasons == [.battery] }
        await rig.send(machine(), until: "the hold to start") { rig.isHolding }
        rig.drop()
        await waitUntil("the stream and the hold to be dropped") {
            rig.monitor.openStreamCount == 0 && rig.clock.sleeperCount == 0
        }
        rig.sleep()
        #expect(rig.reported == [[.battery]])
    }
}

// MARK: - Driving the runner

@MainActor
struct StemsRunPolicyRunnerTests {

    /// The runner with the policy wired as the app wires it: one clock, the
    /// policy's delays, its reasons into `setMachinePauseReasons`.
    private struct Wired {
        let rig: StemRunnerRig
        let monitor: ScriptedConditionsMonitor
        let machine: StemsMachineStatePolicy

        @MainActor
        init(_ policy: StemsRunPolicy, conditions: [RuntimeConditions] = []) async throws {
            let rig = try await StemRunnerRig(resumeDelay: { policy.resumeDelay(at: $0) })
            let monitor = ScriptedConditionsMonitor(conditions)
            machine = StemsMachineStatePolicy(
                policy: policy,
                tier: .constrained,
                monitor: monitor,
                clock: rig.clock,
                uptime: { [clock = rig.clock] in clock.now },
                workspaceCenter: rig.center,
                apply: { [weak runner = rig.runner] in runner?.setMachinePauseReasons($0) }
            )
            machine.start()
            self.rig = rig
            self.monitor = monitor
        }
    }

    private static var noLaunchDelay: StemsRunPolicy { StemsRunPolicy(delayAtLaunch: 0) }

    @Test("A flapping sensor kills one attempt and starts none until it has been calm for the whole hold")
    func flappingStartsNoAttempts() async throws {
        let wired = try await Wired(Self.noLaunchDelay)
        let rig = wired.rig
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        rig.engine.park(beforeBlock: 2)
        await waitUntil("the attempt to be under way") { rig.engine.isParked }

        for _ in 0..<10 {
            wired.monitor.send(machine(thermal: .serious))
            await waitUntil("the pause") { wired.machine.pauseReasons == [.thermal] && rig.clock.sleeperCount == 0 }
            wired.monitor.send(machine(thermal: .fair))
            await waitUntil("the hold to start") { rig.clock.sleeperCount == 1 }
            rig.clock.advance(by: 45)
            await settle()
            #expect(rig.runner.attemptsStarted == 1)
        }
        #expect(rig.engine.ended == [.cancelled])
        #expect(rig.queue.status(for: take) == .paused(.thermal))
        #expect(rig.queue.jobs.first?.attempts == 0, "stepping aside never counts against the job")

        rig.clock.advance(by: 15)
        await waitUntil("the job to finish once the Mac has been calm for 60 s") {
            if case .done = rig.queue.status(for: take) { return true }
            return false
        }
        #expect(rig.runner.attemptsStarted == 2)
    }

    struct Overlap: Sendable, CustomTestStringConvertible {
        let name: String
        let pausing: RuntimeConditions
        let reason: StemsPauseReason
        /// From the condition clearing to the take ending.
        let takeEndsAfter: TimeInterval
        /// From the take ending to the first moment both are over.
        let wait: TimeInterval
        var testDescription: String { name }
    }

    nonisolated static let overlaps = [
        // Thermal: over 60 s after clearing, so 50 s after the take. The sum would be 55.
        Overlap(name: "the machine's hold is longer", pausing: machine(thermal: .serious), reason: .thermal, takeEndsAfter: 10, wait: 50),
        // Battery: over 5 s after clearing, so 2 s after the take. The sum would be 7.
        Overlap(name: "the take's delay is longer", pausing: machine(power: .battery), reason: .battery, takeEndsAfter: 3, wait: 5),
    ]

    @Test("A take that ends while a machine hold is pending waits for the longer of the two, not for both in turn", arguments: overlaps)
    func takeEndAndMachineHoldDoNotAddUp(_ overlap: Overlap) async throws {
        let wired = try await Wired(Self.noLaunchDelay)
        let rig = wired.rig
        defer { Task { await rig.tearDown() } }
        try await rig.startTake()
        wired.monitor.send(overlap.pausing)
        await waitUntil("the machine's pause") { rig.runner.machinePauseReasons == [overlap.reason] }
        wired.monitor.send(machine())
        await waitUntil("the machine's hold to start") { rig.clock.sleeperCount == 1 }

        rig.clock.advance(by: overlap.takeEndsAfter)
        await rig.stopTake()
        await rig.queue.waitUntilSettled()
        await settle()

        rig.clock.advance(by: overlap.wait - 0.1)
        await settle()
        #expect(rig.runner.attemptsStarted == 0)
        // The battery row steps past its hold on the way, so the runner may
        // only now be waiting out the rest of the take's delay.
        rig.clock.advance(by: 0.1)
        await waitUntil("an attempt to start at the later of the two ends") { rig.runner.attemptsStarted == 1 }
        #expect(abs(rig.clock.now - (overlap.takeEndsAfter + overlap.wait)) < 1e-9)
    }

    @Test("A job waiting at launch waits ten seconds, and longer only if the Mac was launched on battery")
    func launchDelay() async throws {
        let wired = try await Wired(StemsRunPolicy(), conditions: [machine(power: .battery)])
        let rig = wired.rig
        defer { Task { await rig.tearDown() } }
        await waitUntil("the first snapshot") { rig.runner.machinePauseReasons == [.battery] }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        rig.clock.advance(by: 20)
        await settle()
        #expect(rig.runner.attemptsStarted == 0)
        #expect(rig.queue.status(for: take) == .paused(.battery))

        wired.monitor.send(machine())
        await waitUntil("battery's hold to start") { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 5)
        await waitUntil("an attempt, with no launch delay on top") { rig.runner.attemptsStarted == 1 }

        // Plugged in from the start: the launch delay alone.
        let calm = try await Wired(StemsRunPolicy(), conditions: [machine()])
        defer { Task { await calm.rig.tearDown() } }
        try await calm.rig.files.finalizeNewTake(into: calm.rig.queue)
        await waitUntil("the launch delay to start") { calm.rig.clock.sleeperCount == 1 }
        calm.rig.clock.advance(by: 9.9)
        await settle()
        #expect(calm.rig.runner.attemptsStarted == 0)
        calm.rig.clock.advance(by: 0.1)
        await waitUntil("the first attempt") { calm.rig.runner.attemptsStarted == 1 }
    }

    @Test("Sleep mid-attempt cancels it inside the notification; ten seconds after the wake, and once the old attempt has returned, the job restarts from zero")
    func sleepMidAttempt() async throws {
        let wired = try await Wired(Self.noLaunchDelay)
        let rig = wired.rig
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        // A prediction in flight: frozen with the Mac, finished after the wake.
        rig.engine.park(beforeBlock: 2, ignoresCancellation: true)
        await waitUntil("a unit to be in flight") { rig.engine.isParked }

        rig.center.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(rig.runner.isCurrentAttemptCancelled == true, "before the notification returns, and so before the Mac sleeps")
        #expect(rig.queue.status(for: take) == .paused(.sleep))

        rig.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await waitUntil("the wake's hold to start") { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 10)
        await waitUntil("sleep to be over") { rig.runner.machinePauseReasons.isEmpty }
        await settle()
        #expect(rig.runner.attemptsStarted == 1, "the old attempt still holds the engine")

        rig.engine.release()
        await waitUntil("the job to be done") {
            if case .done = rig.queue.status(for: take) { return true }
            return false
        }
        #expect(rig.runner.attemptsStarted == 2)
        #expect(rig.runner.maxConcurrentAttempts == 1)
        #expect(rig.engine.ended == [.cancelled, .finished])
        #expect(rig.performer.firstBlockStarts == [0, 0])
        #expect(rig.queue.jobs.first?.attempts == 1, "the attempt the sleep cut short was given back")
    }

    @Test("With every machine reason in force, a take starts, stops and is kept exactly as usual")
    func machinePausesNeverTouchATake() async throws {
        let wired = try await Wired(Self.noLaunchDelay, conditions: [
            machine(thermal: .critical, lowPower: true, power: .battery, memory: .critical),
        ])
        let rig = wired.rig
        defer { Task { await rig.tearDown() } }
        rig.center.post(name: NSWorkspace.willSleepNotification, object: nil)
        await waitUntil("every reason to be in force") { rig.runner.machinePauseReasons.count == 5 }

        #expect(rig.viewModel.allowsProcessTermination, "a machine pause never closes the quit and update gate")
        let take = try await rig.recordTake()
        #expect(rig.viewModel.allowsProcessTermination)
        #expect(rig.queue.jobs.map(\.takePath) == [take.path])
        #expect(rig.queue.status(for: take) == .paused(.sleep))
        #expect(rig.clock.now == 0, "nothing about the take waited")
        #expect(rig.runner.attemptsStarted == 0)
    }
}

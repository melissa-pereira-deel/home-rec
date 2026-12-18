//
//  ModelInstallGateKeeperTests.swift
//  HomeRecTests
//
//  When the installer's gate opens: the delay after a take, the machine
//  conditions that hold it, and that the two run together rather than one
//  after the other. Time is a manual clock.
//

import Foundation
import Testing
@testable import HomeRec

@MainActor
struct ModelInstallGateKeeperTests {

    @MainActor
    private final class Rig {
        let gate = ModelInstallGate()
        let clock = ManualPollClock()
        private(set) var keeper: ModelInstallGateKeeper?

        init(policy: StemsRunPolicy = StemsRunPolicy()) {
            keeper = ModelInstallGateKeeper(gate: gate, policy: policy, clock: clock, uptime: { [clock] in clock.now })
        }

        func recorder(idle: Bool) { keeper?.recordingGateChanged(isOpen: idle) }
        func machine(_ reasons: Set<StemsPauseReason>) { keeper?.setMachinePauseReasons(reasons) }
        func drop() { keeper = nil }

        /// The gate opens at `time`, and not a tenth of a second sooner.
        func expectOpening(at time: TimeInterval, sourceLocation: SourceLocation = #_sourceLocation) async {
            await waitUntil("a wait for \(time) s", sourceLocation: sourceLocation) { clock.nextDeadline == time }
            clock.advance(by: time - clock.now - 0.1)
            await settle()
            #expect(!gate.isOpen, sourceLocation: sourceLocation)
            clock.advance(by: 0.1)
            await waitUntil("the gate to open", sourceLocation: sourceLocation) { gate.isOpen }
        }
    }

    @Test("It opens at once at launch, closes inside the take's transition, and opens five seconds after the take")
    func aTakeAndItsDelay() async {
        let rig = Rig()
        #expect(!rig.gate.isOpen, "before the recorder has said anything")
        rig.recorder(idle: true)
        #expect(rig.gate.isOpen)
        rig.recorder(idle: false)
        #expect(!rig.gate.isOpen)
        rig.clock.advance(by: 100)
        rig.recorder(idle: true)
        #expect(!rig.gate.isOpen)
        await rig.expectOpening(at: 105)
    }

    @Test("A retake inside the delay starts it again from its own end")
    func aQuickRetake() async {
        let rig = Rig()
        rig.recorder(idle: false)
        rig.recorder(idle: true)
        rig.clock.advance(by: 3)
        rig.recorder(idle: false)
        rig.clock.advance(by: 1)
        rig.recorder(idle: true)
        await rig.expectOpening(at: 9)
    }

    @Test("A repeated value from the recorder changes nothing")
    func repeatedValues() async {
        let rig = Rig()
        rig.recorder(idle: false)
        rig.recorder(idle: true)
        await waitUntil("the delay to start") { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 3)
        rig.recorder(idle: true)
        await rig.expectOpening(at: 5)
    }

    @Test("Memory pressure, heat and sleep hold the gate; battery, Low Power Mode and the runner's own reason do not",
          arguments: StemsPauseReason.allCases)
    func machineReasons(_ reason: StemsPauseReason) {
        let rig = Rig()
        rig.recorder(idle: true)
        rig.machine([reason])
        #expect(rig.gate.isOpen == [.recording, .lowPowerMode, .battery].contains(reason))
        rig.machine([])
        #expect(rig.gate.isOpen, "the policy has already held the reason; nothing is added here")
    }

    @Test("A machine condition over during the delay after a take adds nothing to it, and one that outlasts it decides")
    func delaysDoNotAddUp() async {
        let rig = Rig()
        rig.recorder(idle: false)
        rig.machine([.thermal])
        rig.recorder(idle: true)
        rig.clock.advance(by: 2)
        rig.machine([])
        await rig.expectOpening(at: 5)

        rig.recorder(idle: false)
        rig.machine([.memoryPressure])
        rig.recorder(idle: true)
        rig.clock.advance(by: 60)
        await settle()
        #expect(!rig.gate.isOpen)
        rig.machine([])
        #expect(rig.gate.isOpen, "the take's delay had long passed")
    }

    @Test("A machine condition over while a take is open doesn't open the gate")
    func theTakeStillDecides() {
        let rig = Rig()
        rig.recorder(idle: false)
        rig.machine([.thermal])
        rig.machine([])
        #expect(!rig.gate.isOpen)
    }

    @Test("The launch delay is served once, from the launch, and holds the gate itself back by nothing")
    func theLaunchDelay() async throws {
        let rig = Rig()
        rig.keeper?.launched()
        rig.recorder(idle: true)
        #expect(rig.gate.isOpen)
        rig.clock.advance(by: 4)
        final class Done { var value = false }
        let done = Done()
        let wait = Task { [keeper = rig.keeper] in
            try await keeper?.waitOutLaunch()
            done.value = true
        }
        await waitUntil("the wait") { rig.clock.nextDeadline == 10 }
        rig.clock.advance(by: 5.9)
        await settle()
        #expect(!done.value)
        rig.clock.advance(by: 0.1)
        try await wait.value
        try await rig.keeper?.waitOutLaunch()
        #expect(rig.clock.sleeperCount == 0)
    }

    @Test("Releasing the keeper stops its wait, and a quit during the delay leaves the gate closed")
    func endings() async {
        let rig = Rig()
        rig.recorder(idle: false)
        rig.recorder(idle: true)
        await waitUntil("the delay") { rig.clock.sleeperCount == 1 }
        rig.gate.shutDown()
        rig.clock.advance(by: 5)
        await settle()
        #expect(!rig.gate.isOpen)

        let dropped = Rig()
        dropped.recorder(idle: false)
        dropped.recorder(idle: true)
        await waitUntil("the delay") { dropped.clock.sleeperCount == 1 }
        dropped.drop()
        await waitUntil("the wait to be dropped") { dropped.clock.sleeperCount == 0 }
    }
}

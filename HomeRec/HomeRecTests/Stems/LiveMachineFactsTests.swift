//
//  LiveMachineFactsTests.swift
//  HomeRecTests
//
//  BL-189d1: the live layer — how raw system answers are mapped, that each
//  real source tears down when cancelled, and one smoke test of the real
//  machine.
//
//  The smoke test asserts only what holds on both machines that run this
//  suite: the development Mac (Apple Silicon, ≥ 16 GB) and the CI runner (an
//  Apple Silicon *virtual machine* with about 7 GB). Both run the arm64 slice
//  natively, so neither may be reported as Intel or Rosetta. It does not
//  assert a supported tier, because the CI VM is below the 8 GiB minimum, nor
//  a GPU, because a VM's paravirtual GPU may or may not be listed by Core ML.
//

import Foundation
import Testing
import IOKit.ps
import os
@testable import HomeRec

/// Counts selector-based observers per observer object, so a test can see
/// that a subscription removed what it added.
///
/// `@unchecked` only because a `NotificationCenter` subclass must restate its
/// superclass's unchecked conformance; the one stored property is a lock.
nonisolated final class CountingNotificationCenter: NotificationCenter, @unchecked Sendable {
    private let registrations = OSAllocatedUnfairLock<[ObjectIdentifier: Int]>(initialState: [:])

    var observerCount: Int { registrations.withLock { $0.values.reduce(0, +) } }

    override func addObserver(
        _ observer: Any, selector aSelector: Selector, name aName: NSNotification.Name?, object anObject: Any?
    ) {
        let id = ObjectIdentifier(observer as AnyObject)
        registrations.withLock { $0[id, default: 0] += 1 }
        super.addObserver(observer, selector: aSelector, name: aName, object: anObject)
    }

    override func removeObserver(_ observer: Any) {
        let id = ObjectIdentifier(observer as AnyObject)
        registrations.withLock { _ = $0.removeValue(forKey: id) }
        super.removeObserver(observer)
    }
}

@MainActor
struct LiveMachineFactsTests {

    // MARK: - Raw value mapping

    @Test("sysctl.proc_translated: only a successful 1 is Rosetta",
          arguments: [
            (status: Int32(0), value: Int32(1), expected: true),
            (status: Int32(0), value: Int32(0), expected: false),
            // ENOENT on a native Intel Mac: the name doesn't exist.
            (status: Int32(-1), value: Int32(0), expected: false),
            (status: Int32(-1), value: Int32(1), expected: false),
          ])
    func translatedFlag(row: (status: Int32, value: Int32, expected: Bool)) {
        #expect(LiveHardwareFacts.isTranslated(sysctlStatus: row.status, value: row.value) == row.expected)
    }

    @Test("Providing power source type maps to the power source")
    func powerSourceMapping() {
        #expect(LiveRuntimeConditionsReader.powerSource(providingType: kIOPMACPowerKey) == .ac)
        #expect(LiveRuntimeConditionsReader.powerSource(providingType: kIOPMBatteryPowerKey) == .battery)
        #expect(LiveRuntimeConditionsReader.powerSource(providingType: kIOPMUPSPowerKey) == .ups)
        #expect(LiveRuntimeConditionsReader.powerSource(providingType: "Solar") == .unknown)
        #expect(LiveRuntimeConditionsReader.powerSource(providingType: nil) == .unknown)
    }

    @Test("Kernel memory-pressure level maps to the pressure, failing open",
          arguments: [
            (status: Int32(0), level: Int32(1), expected: RuntimeConditions.MemoryPressure.normal),
            (status: Int32(0), level: Int32(2), expected: .warning),
            (status: Int32(0), level: Int32(4), expected: .critical),
            (status: Int32(0), level: Int32(0), expected: .normal),
            (status: Int32(0), level: Int32(3), expected: .normal),
            (status: Int32(-1), level: Int32(4), expected: .normal),
          ])
    func memoryPressureMapping(row: (status: Int32, level: Int32, expected: RuntimeConditions.MemoryPressure)) {
        #expect(LiveRuntimeConditionsReader.memoryPressure(sysctlStatus: row.status, level: row.level) == row.expected)
    }

    // MARK: - Live source teardown

    @Test("The notification source observes every name and removes its observer on cancel")
    func notificationSignalTearsDown() {
        let center = CountingNotificationCenter()
        let names: [Notification.Name] = [
            ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange,
        ]
        let fired = OSAllocatedUnfairLock(initialState: 0)
        let queue = DispatchQueue(label: "test")

        let subscription = NotificationSignal(center: center, names: names)
            .start(on: queue) { fired.withLock { $0 += 1 } }
        #expect(center.observerCount == 2)

        for name in names { center.post(name: name, object: nil) }
        #expect(fired.withLock { $0 } == 2)

        subscription.cancel()
        #expect(center.observerCount == 0)
        for name in names { center.post(name: name, object: nil) }
        #expect(fired.withLock { $0 } == 2, "a cancelled subscription still delivered")
    }

    @Test("The power source registration is released on cancel")
    func powerSignalTearsDown() throws {
        let subscription = PowerSourceSignal().start(on: DispatchQueue(label: "test")) {}
        let token = try #require(subscription as? NotifyTokenSubscription)
        #expect(token.isActive)
        subscription.cancel()
        #expect(!token.isActive)
        subscription.cancel()  // idempotent
        #expect(!token.isActive)
    }

    @Test("The memory-pressure dispatch source is cancelled on cancel")
    func memorySignalTearsDown() throws {
        let subscription = MemoryPressureSignal().start(on: DispatchQueue(label: "test")) {}
        let source = try #require(subscription as? DispatchSourceSubscription)
        #expect(source.isActive)
        subscription.cancel()
        #expect(!source.isActive)
    }

    // MARK: - The real machine

    @Test("The real Mac is native Apple Silicon, read without blocking")
    func realHardwareSmoke() {
        let clock = ContinuousClock()
        let start = clock.now
        let facts = LiveHardwareFacts.read()
        let elapsed = clock.now - start

        #expect(facts.isArm64Process)
        #expect(!facts.isTranslated)
        #expect(facts.physicalMemoryBytes > 0)
        let capability = CapabilityProbe.capability(for: facts)
        #expect(capability != .unsupported(.intel))
        #expect(capability != .unsupported(.rosetta))
        // ~9 ms measured; the bound only catches a read that waits on
        // something (a model load, a callback), not a slow runner.
        #expect(elapsed < .seconds(2), "reading hardware facts took \(elapsed)")
    }

    @Test("The live monitor yields the real conditions and stops when cancelled")
    func liveMonitorSmoke() async {
        let center = CountingNotificationCenter()
        let monitor = RuntimeConditionsMonitor.live(notificationCenter: center)
        let first = OSAllocatedUnfairLock<RuntimeConditions?>(initialState: nil)

        let consumer = Task {
            for await conditions in monitor.conditions() {
                first.withLock { $0 = $0 ?? conditions }
            }
        }
        await waitUntil("the first real snapshot") { first.withLock { $0 } != nil }
        #expect(center.observerCount == 2)

        consumer.cancel()
        await waitUntil("the notification observers to be removed") { center.observerCount == 0 }
        await consumer.value
    }
}

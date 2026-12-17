//
//  RuntimeConditionsMonitorTests.swift
//  HomeRecTests
//
//  BL-189d1: the conditions stream, driven entirely by fakes, so these tests
//  never read or wait on the machine's real thermal, power or memory state.
//
//  "Nothing was yielded" can't be waited into truth, so the duplicate tests
//  prove it positively: they wait until the duplicate trigger has been read
//  (the fake reader counts reads), then make a real change, and the *next*
//  element must be that change. The monitor serialises every refresh on one
//  queue, so a wrongly yielded duplicate would arrive first.
//

import Foundation
import Testing
import os
@testable import HomeRec

/// A reader whose answer the test sets.
nonisolated final class FakeConditionsReader: RuntimeConditionsReading {
    private struct State: Sendable {
        var current: RuntimeConditions
        var reads = 0
    }
    private let state: OSAllocatedUnfairLock<State>

    init(_ initial: RuntimeConditions) {
        state = OSAllocatedUnfairLock(initialState: State(current: initial))
    }

    var reads: Int { state.withLock { $0.reads } }

    func set(_ conditions: RuntimeConditions) {
        state.withLock { $0.current = conditions }
    }

    func read() -> RuntimeConditions {
        state.withLock { state in
            state.reads += 1
            return state.current
        }
    }
}

/// A source the test fires by hand, counting live subscriptions.
nonisolated final class FakeChangeSignal: ConditionChangeSignal {
    private struct State: Sendable {
        var nextID = 0
        var handlers: [Int: @Sendable () -> Void] = [:]
        var starts = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var activeCount: Int { state.withLock { $0.handlers.count } }
    var startCount: Int { state.withLock { $0.starts } }

    func start(on queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) -> any ConditionChangeSubscription {
        let id = state.withLock { state in
            state.starts += 1
            state.nextID += 1
            state.handlers[state.nextID] = onChange
            return state.nextID
        }
        return Subscription { [weak self] in
            self?.state.withLock { _ = $0.handlers.removeValue(forKey: id) }
        }
    }

    func fire() {
        let handlers = state.withLock { Array($0.handlers.values) }
        for handler in handlers { handler() }
    }

    private struct Subscription: ConditionChangeSubscription {
        let onCancel: @Sendable () -> Void
        func cancel() { onCancel() }
    }
}

@MainActor
struct RuntimeConditionsMonitorTests {

    private static let calm = RuntimeConditions(
        thermalState: .nominal, isLowPowerModeEnabled: false, powerSource: .ac, memoryPressure: .normal
    )
    private static let hot = RuntimeConditions(
        thermalState: .serious, isLowPowerModeEnabled: false, powerSource: .ac, memoryPressure: .normal
    )
    private static let hotAndSaving = RuntimeConditions(
        thermalState: .serious, isLowPowerModeEnabled: true, powerSource: .ac, memoryPressure: .normal
    )
    private static let unplugged = RuntimeConditions(
        thermalState: .nominal, isLowPowerModeEnabled: false, powerSource: .battery, memoryPressure: .normal
    )

    @Test("Constructing the monitor starts no source and reads nothing")
    func constructionStartsNothing() {
        let reader = FakeConditionsReader(Self.calm)
        let signal = FakeChangeSignal()
        _ = RuntimeConditionsMonitor(reader: reader, signals: [signal])
        #expect(signal.startCount == 0)
        #expect(reader.reads == 0)
    }

    @Test("The first element is the current snapshot")
    func firstElementIsCurrent() async {
        let reader = FakeConditionsReader(Self.hot)
        let monitor = RuntimeConditionsMonitor(reader: reader, signals: [FakeChangeSignal()])
        var iterator = monitor.conditions().makeAsyncIterator()
        #expect(await iterator.next() == Self.hot)
    }

    @Test("A change yields exactly that change")
    func changeYieldsOnce() async {
        let reader = FakeConditionsReader(Self.calm)
        let signal = FakeChangeSignal()
        let monitor = RuntimeConditionsMonitor(reader: reader, signals: [signal])
        var iterator = monitor.conditions().makeAsyncIterator()
        #expect(await iterator.next() == Self.calm)

        reader.set(Self.hot)
        signal.fire()
        #expect(await iterator.next() == Self.hot)

        reader.set(Self.unplugged)
        signal.fire()
        #expect(await iterator.next() == Self.unplugged)
    }

    @Test("A trigger with no change yields nothing")
    func duplicateYieldsNothing() async {
        let reader = FakeConditionsReader(Self.calm)
        let signal = FakeChangeSignal()
        let monitor = RuntimeConditionsMonitor(reader: reader, signals: [signal])
        var iterator = monitor.conditions().makeAsyncIterator()
        #expect(await iterator.next() == Self.calm)

        signal.fire()
        signal.fire()
        // Triggers refresh asynchronously; wait until both have read, so
        // they saw the unchanged value rather than the change below.
        await waitUntil("both duplicate triggers to be handled") { reader.reads == 3 }
        reader.set(Self.hot)
        signal.fire()
        #expect(await iterator.next() == Self.hot, "an unchanged trigger was yielded")
    }

    /// Thermal and power notifications often land together for one event.
    @Test("Two sources firing for one change yield one element")
    func twoSourcesOneChange() async {
        let reader = FakeConditionsReader(Self.calm)
        let thermal = FakeChangeSignal()
        let power = FakeChangeSignal()
        let monitor = RuntimeConditionsMonitor(reader: reader, signals: [thermal, power])
        var iterator = monitor.conditions().makeAsyncIterator()
        #expect(await iterator.next() == Self.calm)

        reader.set(Self.hotAndSaving)
        thermal.fire()
        power.fire()
        await waitUntil("both triggers to be handled") { reader.reads == 3 }
        reader.set(Self.unplugged)
        power.fire()
        #expect(await iterator.next() == Self.hotAndSaving)
        #expect(await iterator.next() == Self.unplugged, "one change was yielded twice")
    }

    @Test("Cancelling the consuming task stops every source")
    func cancellationTearsDown() async {
        let reader = FakeConditionsReader(Self.calm)
        let first = FakeChangeSignal()
        let second = FakeChangeSignal()
        let monitor = RuntimeConditionsMonitor(reader: reader, signals: [first, second])
        let received = OSAllocatedUnfairLock(initialState: 0)

        let consumer = Task {
            for await _ in monitor.conditions() {
                received.withLock { $0 += 1 }
            }
        }
        await waitUntil("the consumer's first element") { received.withLock { $0 } == 1 }
        #expect(first.activeCount == 1)
        #expect(second.activeCount == 1)

        consumer.cancel()
        await waitUntil("both sources to stop") { first.activeCount == 0 && second.activeCount == 0 }
        await consumer.value
    }

    /// A consumer that simply lets go of the stream, without cancelling a
    /// task, must not leave sources running for the life of the app.
    @Test("Dropping the stream stops every source")
    func droppingTearsDown() async {
        let reader = FakeConditionsReader(Self.calm)
        let signal = FakeChangeSignal()
        let monitor = RuntimeConditionsMonitor(reader: reader, signals: [signal])

        var stream: AsyncStream<RuntimeConditions>? = monitor.conditions()
        #expect(signal.activeCount == 1)
        #expect(stream != nil)
        stream = nil
        await waitUntil("the source to stop") { signal.activeCount == 0 }
    }

    @Test("Each subscription has its own sources")
    func subscriptionsAreIndependent() async {
        let reader = FakeConditionsReader(Self.calm)
        let signal = FakeChangeSignal()
        let monitor = RuntimeConditionsMonitor(reader: reader, signals: [signal])

        var kept = monitor.conditions().makeAsyncIterator()
        let dropped = Task { for await _ in monitor.conditions() {} }
        await waitUntil("two subscriptions") { signal.activeCount == 2 }

        dropped.cancel()
        await waitUntil("only the cancelled one to stop") { signal.activeCount == 1 }

        #expect(await kept.next() == Self.calm)
        reader.set(Self.hot)
        signal.fire()
        #expect(await kept.next() == Self.hot)
    }

    // MARK: - The queue's test double

    @Test("The scripted monitor yields its script, then what it is sent, then finishes")
    func scriptedMonitor() async {
        let scripted = ScriptedConditionsMonitor([Self.calm, Self.hot])
        var iterator = scripted.conditions().makeAsyncIterator()
        #expect(await iterator.next() == Self.calm)
        #expect(await iterator.next() == Self.hot)
        #expect(scripted.openStreamCount == 1)

        scripted.send(Self.hot)
        #expect(await iterator.next() == Self.hot, "a scripted monitor must not deduplicate")
        scripted.finishAll()
        #expect(await iterator.next() == nil)
        await waitUntil("the finished stream to close") { scripted.openStreamCount == 0 }

        let finite = ScriptedConditionsMonitor([Self.unplugged], finishesAfterScript: true)
        var once = finite.conditions().makeAsyncIterator()
        #expect(await once.next() == Self.unplugged)
        #expect(await once.next() == nil)
        #expect(finite.subscriptionCount == 1)
    }
}

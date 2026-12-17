//
//  ScriptedConditionsMonitor.swift
//  HomeRecTests
//
//  BL-189d1: a `RuntimeConditionsMonitoring` for the stems job queue's tests.
//
//  Each `conditions()` call yields the script, then either finishes or stays
//  open so the test can `send` more. It does not deduplicate: a scripted
//  monitor yields exactly what it is told, which lets a queue test check its
//  own reaction to a repeated value.
//

import Foundation
import os
@testable import HomeRec

nonisolated final class ScriptedConditionsMonitor: RuntimeConditionsMonitoring {
    private struct State: Sendable {
        var nextID = 0
        var open: [Int: AsyncStream<RuntimeConditions>.Continuation] = [:]
        var subscriptions = 0
    }

    private let script: [RuntimeConditions]
    private let finishesAfterScript: Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Parameters:
    ///   - script: yielded, in order, to every new subscriber.
    ///   - finishesAfterScript: `true` finishes each stream after the script;
    ///     `false` keeps it open for `send(_:)` and `finishAll()`.
    init(_ script: [RuntimeConditions], finishesAfterScript: Bool = false) {
        self.script = script
        self.finishesAfterScript = finishesAfterScript
    }

    /// Streams handed out so far.
    var subscriptionCount: Int { state.withLock { $0.subscriptions } }
    /// Streams still open: neither finished nor dropped by their consumer.
    var openStreamCount: Int { state.withLock { $0.open.count } }

    func conditions() -> AsyncStream<RuntimeConditions> {
        let (stream, continuation) = AsyncStream.makeStream(of: RuntimeConditions.self)
        for conditions in script { continuation.yield(conditions) }
        if finishesAfterScript {
            state.withLock { $0.subscriptions += 1 }
            continuation.finish()
            return stream
        }
        let id = state.withLock { state in
            state.subscriptions += 1
            state.nextID += 1
            state.open[state.nextID] = continuation
            return state.nextID
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.open.removeValue(forKey: id) }
        }
        return stream
    }

    /// Yields `conditions` to every open stream.
    func send(_ conditions: RuntimeConditions) {
        for continuation in state.withLock({ Array($0.open.values) }) {
            continuation.yield(conditions)
        }
    }

    /// Finishes every open stream.
    func finishAll() {
        for continuation in state.withLock({ Array($0.open.values) }) {
            continuation.finish()
        }
    }
}

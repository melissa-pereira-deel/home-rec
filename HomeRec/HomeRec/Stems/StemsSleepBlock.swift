//
//  StemsSleepBlock.swift
//  HomeRec
//
//  Keeps the Mac from falling asleep by itself in the middle of a split.
//
//  Sleep ends an attempt, and the next one starts again from zero. On a slow
//  Mac that is left alone, a long recording would then never be split: each
//  attempt lasts longer than the Mac stays awake.
//
//  Only idle sleep, and only while it helps:
//
//  · On mains power alone. On a battery nothing is split. On a UPS, or where
//    macOS doesn't say, the attempt goes on and the Mac may sleep.
//  · Only while the attempt gets anywhere. One that has reported no progress
//    for `patience` may be stuck for good, and must not keep a Mac awake for
//    ever. If it goes on after all, so does the block.
//  · Never the display's sleep, and never sleep that the user asks for:
//    closing the lid or choosing Sleep pauses the split, as it always has.
//

import Foundation

/// One attempt's hold on idle sleep. The runner makes one per attempt, tells it
/// what it learns, and ends it as soon as the attempt is to stop.
@MainActor
final class StemsSleepBlock {
    private let patience: TimeInterval
    private let clock: any PollClock
    private let uptime: @MainActor () -> TimeInterval
    /// Starts blocking idle sleep; returns the matching end.
    private let begin: @MainActor () -> (@MainActor () -> Void)

    private var mayBlock: Bool
    private var isOver = false
    /// The furthest the attempt has come. Saying the same again is no progress.
    private(set) var furthest: Double?
    private var lastProgressAt: TimeInterval
    /// Ends what `begin` started. Let go of as it is called, so that nothing is
    /// ended twice.
    private var end: (@MainActor () -> Void)?
    /// Waits for `patience` to run out, while sleep is blocked.
    private var watch: Task<Void, Never>?

    /// Blocks sleep from here on, if it may.
    init(mayBlock: Bool, patience: TimeInterval, clock: any PollClock,
         uptime: @escaping @MainActor () -> TimeInterval,
         begin: @escaping @MainActor () -> (@MainActor () -> Void)) {
        self.mayBlock = mayBlock
        self.patience = patience
        self.clock = clock
        self.uptime = uptime
        self.begin = begin
        lastProgressAt = uptime()
        update()
    }

    /// The Mac's power may change in the middle of an attempt.
    func setMayBlock(_ mayBlock: Bool) {
        self.mayBlock = mayBlock
        update()
    }

    func progressed(to fraction: Double) {
        guard fraction > furthest ?? -1 else { return }
        furthest = fraction
        lastProgressAt = uptime()
        update()
    }

    /// The attempt is over, or is to stop. For good, and any number of times.
    func finish() {
        isOver = true
        update()
    }

    /// What is left of `patience`.
    private var patienceLeft: TimeInterval { patience - (uptime() - lastProgressAt) }

    private func update() {
        // A clock may wake the watch a hair early.
        guard !isOver, mayBlock, patienceLeft > 0.001 else {
            watch?.cancel()
            watch = nil
            let end = end
            self.end = nil
            end?()
            return
        }
        if end == nil { end = begin() }
        if watch == nil { startWatch() }
    }

    /// One wait that looks again when it is over, and not a new one for every
    /// report: those come several times a second.
    private func startWatch() {
        watch = Task { [weak self, clock] in
            while let left = self?.patienceLeft, left > 0.001 {
                do { try await clock.sleep(for: left) } catch { return }
                if Task.isCancelled { return }
            }
            if !Task.isCancelled { self?.update() }
        }
    }
}

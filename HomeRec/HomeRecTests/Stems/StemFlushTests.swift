//
//  StemFlushTests.swift
//  HomeRecTests
//
//  Stems are on the disk before they are in the user's folder. Run through the
//  real queue, runner, render job and writer, with the fake engine, because the
//  order is theirs together: the writer flushes, the runner commits.
//
//  What a flush does to the drive can't be observed from here. These tests see
//  that it is asked for, of what, when, and what a refusal leads to.
//

import AppKit
import Foundation
import os
import Testing
@testable import HomeRec

@MainActor
struct StemFlushTests {

    enum Step: Equatable, Sendable {
        case flushed(String, full: Bool)
        case committed
    }

    /// Notes each step on the way to the save folder, and what the disk held
    /// just then.
    private nonisolated final class Recorder: Sendable {
        private struct State {
            var steps: [Step] = []
            var contents: [String: Data] = [:]
            var sawVisibleFolder = false
            var refused: String?
        }
        private let state: OSAllocatedUnfairLock<State>

        init(refusing refused: String? = nil) { state = OSAllocatedUnfairLock(initialState: State(refused: refused)) }

        func stopRefusing() { state.withLock { $0.refused = nil } }

        var steps: [Step] { state.withLock { $0.steps } }
        /// Each stem file as it was when it was flushed.
        var contents: [String: Data] { state.withLock { $0.contents } }
        var sawVisibleFolder: Bool { state.withLock { $0.sawVisibleFolder } }

        func flush(_ url: URL, full: Bool) throws {
            let isFolder = StemLayout.isTemporaryDirectoryName(url.lastPathComponent)
            let name = isFolder ? StemFlushTests.folder : url.lastPathComponent
            let saveFolder = isFolder ? url.deletingLastPathComponent() : url.deletingLastPathComponent().deletingLastPathComponent()
            let bytes = isFolder ? nil : try Data(contentsOf: url)
            let isVisible = try FileManager.default.contentsOfDirectory(atPath: saveFolder.path).contains { $0.hasSuffix(" stems") }
            let isRefused = state.withLock {
                $0.steps.append(.flushed(name, full: full))
                $0.contents[name] = bytes
                $0.sawVisibleFolder = $0.sawVisibleFolder || isVisible
                return $0.refused.map(name.hasSuffix) ?? false
            }
            if isRefused { throw StemWriterError.writeFailed }
            try StemWriter.flush(url, full: full)
        }

        func noteCommit() { state.withLock { $0.steps.append(.committed) } }
    }

    private nonisolated static let folder = "the folder"

    private func makeRig(_ recorder: Recorder) async throws -> StemRunnerRig {
        let rig = try await StemRunnerRig(
            realPerformer: StemRenderPerformer(
                availableBytes: StemRenderFixtures.plentyOfSpace,
                flush: { try recorder.flush($0, full: $1) }),
            commit: {
                recorder.noteCommit()
                return try StemLayout.commit($0)
            })
        // The stems are really encoded, so as little sound as there can be in a
        // take that is long enough to split.
        rig.setMix(StemMixInfo(frameCount: 8_000 * 12, sampleRate: 8_000, channelCount: 1))
        return rig
    }

    /// For a wait on a whole job. Only the bound: nothing here is timed.
    private static let patience = Duration.seconds(60)

    @Test("Every stem is flushed after its last byte, then their folder, and only then do they appear")
    func order() async throws {
        let recorder = Recorder()
        let rig = try await makeRig(recorder)
        defer { Task { await rig.tearDown() } }
        let take = try await rig.recordTake()
        await rig.passResumeDelay()
        await waitUntil("the stems to be committed", timeout: Self.patience) { rig.stemsFolders().count == 1 }
        await rig.waitForRunnerIdle()

        let files = recorder.steps.prefix(4).compactMap { step -> String? in
            if case .flushed(let name, full: false) = step { name } else { nil }
        }
        #expect(recorder.steps.dropFirst(4) == [.flushed(Self.folder, full: true), .committed])
        #expect(!recorder.sawVisibleFolder)

        let committed = try #require(rig.stemsFolders().first)
        #expect(rig.queue.status(for: take) == .done(folder: committed))
        #expect(Set(files) == StemLayoutFixtures.allNames(in: committed) && files.count == 4)
        for name in files {
            let final = try Data(contentsOf: committed.appendingPathComponent(name))
            #expect(recorder.contents[name] == final, "\(name) was written to after its flush")
        }
    }

    /// The end of the refused item's name: the last stem, with the others
    /// already flushed, or the folder.
    @Test("Stems that can't be flushed never appear, the job fails, and Try again starts over",
          arguments: [" - other.wav", folder])
    func refusal(_ refused: String) async throws {
        let recorder = Recorder(refusing: refused)
        let rig = try await makeRig(recorder)
        defer { Task { await rig.tearDown() } }
        let take = try await rig.files.finalizeNewTake(into: rig.queue)
        let bytes = try Data(contentsOf: take)
        await waitUntil("the job to fail", timeout: Self.patience) { rig.queue.status(for: take) == .failed(.writeFailed) }
        await rig.waitForRunnerIdle()

        #expect(recorder.steps.last.map { if case .flushed(let name, _) = $0 { name.hasSuffix(refused) } else { false } } == true)
        #expect(!recorder.steps.contains(.committed))
        #expect(!recorder.sawVisibleFolder && rig.stemsFolders().isEmpty)
        #expect(rig.temporaryFolders().isEmpty)
        #expect(rig.queue.pendingCleanup.isEmpty)
        #expect(rig.engine.runsStarted == 1, "it was tried again without being asked")
        #expect(rig.queue.lastOutcome?.reason == "write")
        #expect(try Data(contentsOf: take) == bytes)

        recorder.stopRefusing()
        rig.queue.retry(mix: take)
        await waitUntil("the stems to be committed", timeout: Self.patience) { rig.stemsFolders().count == 1 }
        await rig.waitForRunnerIdle()
        #expect(recorder.steps.last == .committed)
    }

    /// Stands in for a drive that takes its time over a flush.
    private nonisolated final class SlowFlush: @unchecked Sendable {
        private let condition = NSCondition()
        private var isHeld = true
        private var flushed: [String] = []

        var folders: [String] { condition.withLock { flushed } }
        func release() { condition.withLock { isHeld = false; condition.broadcast() } }

        func callAsFunction(_ url: URL) {
            condition.withLock {
                flushed.append(url.path)
                while isHeld { condition.wait() }
            }
        }
    }

    @Test("queue.json calls a job done only once its stems' new name is on the disk, and an eject waits for that too")
    func doneIsWrittenAfterTheRename() async throws {
        let flush = SlowFlush()
        let rig = try await StemRunnerRig(flushSaveFolder: { flush($0) })
        defer { Task { flush.release(); await rig.tearDown() } }
        let take = try await rig.recordTake()
        await rig.passResumeDelay()
        await waitUntil("the save folder to be flushed") { !flush.folders.isEmpty }
        await settle()

        // The app and the Finder have them; the file waits.
        let folder = try #require(rig.stemsFolders().first)
        #expect(flush.folders == [rig.files.saveDirectory.path])
        #expect(rig.queue.status(for: take) == .done(folder: folder))
        var written = try rig.files.readQueueFile()
        #expect(written.jobs.map(\.phase) == [.queued])
        #expect(written.pendingCleanup.count == 1)

        var mayGo = false
        let eject = Task {
            await rig.runner.waitUntilUnused(volume: rig.files.saveDirectory.path)
            mayGo = true
        }
        await settle()
        #expect(!mayGo)

        flush.release()
        await eject.value
        await rig.queue.waitUntilSettled()
        written = try rig.files.readQueueFile()
        #expect(written.jobs.map(\.phase) == [.done(folderPath: folder.path)])
        #expect(written.pendingCleanup.isEmpty)
    }

    /// The write can't come then: the quit holds the main actor, which has to
    /// let it go. Nor is it needed: no attempt begun since is on disk, and the
    /// next launch looks for the stems of the one that is.
    @Test("A quit doesn't wait for queue.json while finished stems are still being flushed")
    func quitDuringTheFlush() async throws {
        let flush = SlowFlush()
        let rig = try await StemRunnerRig(quitSaveLimit: 20, flushSaveFolder: { flush($0) })
        defer { Task { flush.release(); await rig.tearDown() } }
        try await rig.recordTake()
        await rig.passResumeDelay()
        await waitUntil("the save folder to be flushed") { !flush.folders.isEmpty }
        await settle()
        #expect(rig.stemsFolders().count == 1)

        let start = ContinuousClock.now
        rig.center.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(try rig.files.readQueueFile().jobs.first?.attempts == 1, "what has the next launch look for the stems")
    }

    enum Trouble: CaseIterable { case refuses, neverAnswers }

    @Test("Stems whose drive can't flush their new name are still done, and the queue goes on", arguments: Trouble.allCases)
    func flushInTrouble(_ trouble: Trouble) async throws {
        let flush = SlowFlush()
        let rig = try await StemRunnerRig(
            policy: StemJobRunner.Policy(resumeDelayAfterTake: 5, resumeDelayAtLaunch: 0, commitFlushLimit: 0.05),
            flushSaveFolder: { url in
                if trouble == .refuses { throw StemWriterError.writeFailed }
                flush(url)
            })
        defer { Task { flush.release(); await rig.tearDown() } }
        for count in 1...2 {
            let take = try await rig.recordTake()
            await rig.passResumeDelay()
            await waitUntil("the stems") { rig.stemsFolders().count == count }
            await rig.queue.waitUntilSettled()
            #expect(try rig.files.readQueueFile().jobs.last?.takePath == take.path)
            #expect(try rig.files.readQueueFile().pendingCleanup.isEmpty)
        }
    }

    @Test("queue.json is replaced only by a file that is already on the disk, and one that can't be is left as it was")
    func queueFileIsFlushedFirst() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("queue-flush")
        defer { StemLayoutFixtures.remove(directory) }
        let old = StemQueueFile(jobs: [], pendingCleanup: ["/old"])
        let new = StemQueueFile(jobs: [], pendingCleanup: ["/new"])
        #expect(await StemJobStore(directory: directory).save(old))

        // What each step found: the item, and what a power cut would leave.
        let steps = OSAllocatedUnfairLock(initialState: [String]())
        let refuses = OSAllocatedUnfairLock(initialState: true)
        let store = StemJobStore(directory: directory) { item, full in
            let current = try JSONDecoder().decode(
                StemQueueFile.self, from: Data(contentsOf: directory.appendingPathComponent(StemJobStore.fileName)))
            steps.withLock { $0.append("\(item.lastPathComponent) \(full) \(current.pendingCleanup[0])") }
            if refuses.withLock({ $0 }) { throw StemWriterError.writeFailed }
        }
        #expect(await store.save(new) == false)
        #expect(steps.withLock { $0 } == ["queue.json.new true /old"])
        #expect(await StemsBackgroundIO.run { store.load() } == .loaded(old))

        refuses.withLock { $0 = false }
        steps.withLock { $0 = [] }
        #expect(await store.save(new))
        #expect(steps.withLock { $0 } == ["queue.json.new true /old", "\(directory.lastPathComponent) true /new"])
        #expect(await StemsBackgroundIO.run { store.load() } == .loaded(new))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [StemJobStore.fileName])
    }

    /// Some network home folders can't. The new file is in place by then.
    @Test("A disk that can't flush a folder still keeps the queue")
    func queueFolderCannotBeFlushed() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("queue-folder-flush")
        defer { StemLayoutFixtures.remove(directory) }
        let file = StemQueueFile(jobs: [], pendingCleanup: ["/new"])
        let store = StemJobStore(directory: directory) { item, _ in
            if item.lastPathComponent == directory.lastPathComponent { throw StemWriterError.writeFailed }
        }
        #expect(await store.save(file))
        #expect(await StemsBackgroundIO.run { store.load() } == .loaded(file))
    }

    @Test("A flush of something that isn't there fails, and of a file or a folder that is doesn't")
    func theFlushItself() throws {
        let directory = try StemLayoutFixtures.makeDirectory("flush")
        defer { StemLayoutFixtures.remove(directory) }
        let file = directory.appendingPathComponent("a file", isDirectory: false)
        for full in [false, true] {
            #expect(throws: StemWriterError.writeFailed) { try StemWriter.flush(file, full: full) }
        }
        try Data("bytes".utf8).write(to: file)
        for full in [false, true] {
            try StemWriter.flush(file, full: full)
            try StemWriter.flush(directory, full: full)
        }
    }
}

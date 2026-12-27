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

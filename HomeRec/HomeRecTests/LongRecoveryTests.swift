//
//  LongRecoveryTests.swift
//  HomeRecTests
//
//  Recovering a long recording takes seconds, and the app goes on meanwhile
//  (BL-202). Whatever happens in those seconds, the recording on disk must stay
//  as it was until the finished copy takes its place in one step.
//

import AppKit
import AVFoundation
import Foundation
import os
import Testing
@testable import HomeRec

// MARK: - Stopping a repair where a test needs it

/// Notes every step of the repairs, and stops one at the chosen steps, each time
/// until `release`. It stops the repairs' own queue, never a thread the tests share.
private nonisolated final class StepWatch: Sendable {
    struct Record: Sendable {
        let step: RepairJob.Step
        let onMainThread: Bool
    }

    private struct State {
        var records: [Record] = []
        var isHolding = false
        var holds = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let gate = DispatchSemaphore(value: 0)
    private let shouldHold: @Sendable (RepairJob.Step) -> Bool
    private let maximumHolds: Int

    /// Holds only the first `times` steps that match.
    init(times: Int = 1, holdAt shouldHold: @escaping @Sendable (RepairJob.Step) -> Bool = { _ in false }) {
        maximumHolds = times
        self.shouldHold = shouldHold
    }

    func note(_ step: RepairJob.Step) {
        let record = Record(step: step, onMainThread: Thread.isMainThread)
        let holds = state.withLock { state in
            state.records.append(record)
            guard state.holds < maximumHolds, shouldHold(step) else { return false }
            state.holds += 1
            state.isHolding = true
            return true
        }
        guard holds else { return }
        // Bounded, so that a test that failed doesn't stop the whole run.
        _ = gate.wait(timeout: .now() + 60)
        state.withLock { $0.isHolding = false }
    }

    func release() { gate.signal() }
    var isHolding: Bool { state.withLock { $0.isHolding } }
    /// How often it has stopped a repair so far, this time included.
    var holds: Int { state.withLock { $0.holds } }
    var records: [Record] { state.withLock { $0.records } }
    var steps: [RepairJob.Step] { records.map(\.step) }

    var queue: RepairQueue { RepairQueue(didReach: { [self] in note($0) }) }
}

/// Where in a repair something else happens.
private enum Moment: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case waiting, copying, counting, ready

    var testDescription: String { rawValue }

    @Sendable func matches(_ step: RepairJob.Step) -> Bool {
        switch (self, step) {
        case (.waiting, .began), (.copying, .copied), (.counting, .counted), (.ready, .ready): true
        default: false
        }
    }
}

// MARK: - Interrupted recordings

/// What a crash leaves of a take, made by the app's own encoders. Noise, which
/// no format can shrink, so a short take fills several pieces.
@MainActor
private enum Interrupted {
    static func make(_ format: AudioFormat, at url: URL, buffers: Int = 1_000) throws {
        let key = "\(buffers) \(format)"
        let bytes = try made[key] ?? record(format, buffers: buffers)
        made[key] = bytes
        try bytes.write(to: url)
    }

    /// Each kind is recorded once. Under Thread Sanitizer that alone takes longer
    /// than all the repairs of a test.
    private static var made: [String: Data] = [:]

    private static func record(_ format: AudioFormat, buffers: Int) throws -> Data {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Interrupted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let live = folder.appendingPathComponent("live.\(format.fileExtension)")
        let encoder = try format.makeEncoder()
        try encoder.createFile(at: live, sampleRate: 48_000, channels: 2)
        var seed: UInt32 = 1
        for _ in 0..<buffers {
            try encoder.writeBuffer(SampleBufferFixtures.makePCMBuffer(
                channels: 2, frames: 1_024, interleaved: false
            ) { _, _ in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return Float(seed >> 8) / Float(1 << 24) - 0.5
            })
        }
        let bytes = try Data(contentsOf: live)
        try encoder.finalize()
        return bytes
    }

    /// What the repair made while it still held the whole file in memory:
    /// the header it stamped, and every other byte as it was.
    static func repaired(_ original: Data, _ format: AudioFormat) throws -> Data {
        var bytes = original
        func littleEndian(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * $0) & 0xFF) } }
        if format == .wav {
            bytes.replaceSubrange(4..<8, with: littleEndian(original.count - 8))
            bytes.replaceSubrange(40..<44, with: littleEndian(original.count - 44))
            return bytes
        }
        // STREAMINFO: 4608-frame blocks, sizes unknown, 48 kHz, stereo, 24 bit.
        bytes.replaceSubrange(4..<42, with: [0, 0, 0, 34, 0x12, 0, 0x12, 0, 0, 0, 0, 0, 0, 0, 0x0B, 0xB8, 0x03, 0x70]
            + [UInt8](repeating: 0, count: 20))
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("Reference-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: copy) }
        try bytes.write(to: copy)
        let audio = try AVAudioFile(forReading: copy)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4_608))
        var frames = 0
        while (try? audio.read(into: buffer)) != nil, buffer.frameLength > 0 { frames += Int(buffer.frameLength) }
        bytes.replaceSubrange(22..<26, with: littleEndian(frames).reversed())
        return bytes
    }
}

/// A save folder with interrupted recordings, and the window's model.
@MainActor
private struct Folder {
    let directory: URL
    let location: MockSaveLocationProviding

    init(_ directory: URL? = nil) throws {
        self.directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("LongRecovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        location = MockSaveLocationProviding(directory: self.directory)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func interrupt(_ name: String, buffers: Int = 1_000) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let format = try #require(AudioFormat(rawValue: url.pathExtension))
        try Interrupted.make(format, at: url, buffers: buffers)
        return url
    }

    func open(
        _ repairs: RepairQueue = RepairQueue(), inProgressURL: @escaping @MainActor () -> URL? = { nil }
    ) -> RecoveryViewModel {
        let model = RecoveryViewModel(
            scanner: RecoveryScanner(saveLocation: location), inProgressURL: inProgressURL, repairs: repairs
        )
        model.refresh()
        return model
    }

    /// Temporary copies, which are hidden.
    func leftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(".homerec-repair-") }
    }
}

@MainActor
private func row(_ url: URL, in model: RecoveryViewModel) throws -> RecoverableRecording {
    try #require(model.recordings.first { $0.displayName == url.lastPathComponent }, "not offered")
}

private let changedMessage = "This recording changed since it was listed. The list has been refreshed."
private let noRoomMessage = "The recording couldn't be repaired. Check that there is enough free disk space, then try again."

/// What the window says about `error`, so that its words are in one place.
private func alert(_ error: AudioFileRecoveryError) -> String {
    [error.errorDescription, error.recoverySuggestion].compactMap { $0 }.map { "\($0)." }.joined(separator: " ")
}

/// A real recorder on a stand-in for the capture, saving to `location`.
@MainActor
private struct Recorder {
    let capture = MockAudioCapturing()
    let controller: RecordingController

    init(savingTo location: MockSaveLocationProviding) {
        controller = RecordingController(
            captureManager: capture, audioRecorder: AudioRecorder(),
            saveLocation: location, audioSource: MockAudioSourceProviding()
        )
    }

    /// The recorder only reads what it gets, so one buffer does for all.
    private static let second = SampleBufferFixtures.makePCMBuffer(
        channels: 2, frames: 48_000, interleaved: false
    ) { _, frame in Float(sin(Double(frame) * 0.1)) * 0.25 }

    func play(seconds: Int) {
        for _ in 0..<seconds { capture.simulateAudioBuffer(Self.second) }
    }
}

// MARK: - On the Mac's own disk

@MainActor
@Suite(.hangLimit)
struct LongRecoveryTests {

    @Test("A recording repaired in pieces is byte for byte what it was when repaired in memory",
          arguments: [AudioFormat.flac, .wav], [1_000, 3])
    func sameResult(_ format: AudioFormat, buffers: Int) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        // Three buffers are less than one FLAC packet, which leaves nothing.
        let url = try folder.interrupt("recording_a.\(format)", buffers: format == .flac ? max(buffers, 40) : buffers)
        // A crash can end anywhere, so the last packet or frame is cut.
        let whole = try Data(contentsOf: url)
        let original = whole.dropLast(5)
        try Data(original).write(to: url)
        chmod(url.path, 0o640)
        if buffers == 1_000 { try #require(original.count > 3 * RepairJob.pieceBytes) }

        let watch = StepWatch()
        let model = folder.open(watch.queue)
        await model.recover(try row(url, in: model))

        #expect(model.errorMessage == nil)
        #expect(model.recordings.isEmpty)
        #expect(try Data(contentsOf: url) == Interrupted.repaired(Data(original), format))
        #expect(folder.leftovers().isEmpty)
        var info = stat()
        #expect(lstat(url.path, &info) == 0 && info.st_mode & 0o777 == 0o640, "the permissions changed")

        // Nothing slow on the main thread, and never more than a piece at once.
        #expect(!watch.steps.isEmpty)
        #expect(watch.records.allSatisfy { !$0.onMainThread })
        var copied = 0
        for case .copied(let bytes) in watch.steps {
            #expect(bytes - copied <= RepairJob.pieceBytes + 44)
            copied = bytes
        }
        #expect(copied == original.count)
    }

    @Test("While one recording is recovered its row is busy, and the rest of the window works")
    func windowStaysUsable() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let long = try folder.interrupt("recording_long.flac")
        let other = try folder.interrupt("recording_other.wav", buffers: 3)
        let before = try Data(contentsOf: long)
        let watch = StepWatch(holdAt: Moment.copying.matches)
        defer { watch.release() }
        let model = folder.open(watch.queue)
        let busy = try row(long, in: model)

        let recovery = Task { await model.recover(busy) }
        await waitUntil("the copying to begin") { watch.isHolding }
        #expect(model.isRecovering(busy))
        #expect(!model.isRecovering(try row(other, in: model)))

        // Pressed again, or put in the Trash by another way in: neither counts.
        await model.recover(busy)
        model.moveToTrash(busy)
        #expect(try Data(contentsOf: long) == before)
        #expect(model.errorMessage == nil)
        // The rest of the list can still change.
        try FileManager.default.removeItem(at: other)
        model.refresh()
        #expect(model.recordings.map(\.url) == [busy.url])
        #expect(model.isRecovering(busy), "a refresh made the row look idle")

        watch.release()
        await recovery.value
        #expect(!model.isRecovering(busy))
        #expect(model.recordings.isEmpty)
        #expect(watch.steps.filter { $0 == .began }.count == 1)
        #expect(try AVAudioFile(forReading: long).length > 0)
    }

    @Test("Two rows at once are both busy, take turns, and are both recovered")
    func twoRows() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let first = try folder.interrupt("recording_a.flac")
        let second = try folder.interrupt("recording_b.wav")
        let expected = [
            try Interrupted.repaired(Data(contentsOf: first), .flac),
            try Interrupted.repaired(Data(contentsOf: second), .wav)
        ]
        let watch = StepWatch(holdAt: Moment.copying.matches)
        defer { watch.release() }
        let model = folder.open(watch.queue)
        let rows = [try row(first, in: model), try row(second, in: model)]

        let one = Task { await model.recover(rows[0]) }
        await waitUntil("the first copy to begin") { watch.isHolding }
        let two = Task { await model.recover(rows[1]) }
        await waitUntil("the second row to be busy") { model.isRecovering(rows[1]) }
        #expect(model.isRecovering(rows[0]))
        // Time for a second copy to begin, if it could. Not `settle()`: the copies
        // are made off the main actor, and its turns there only cost time.
        try await Task.sleep(for: .milliseconds(50))
        #expect(folder.leftovers().count == 1)

        watch.release()
        await one.value
        await two.value
        #expect(model.errorMessage == nil)
        #expect(model.recordings.isEmpty)
        #expect(try [Data(contentsOf: first), Data(contentsOf: second)] == expected)
        let turns = watch.steps.filter { $0 == .began || $0 == .ready }
        #expect(turns == [.began, .ready, .began, .ready], "two copies at once need twice the room")
        #expect(folder.leftovers().isEmpty)
    }

    // MARK: Giving up

    @Test("Closing the window during a repair leaves the recording as it was, and still offered",
          arguments: Moment.allCases)
    private func windowClosed(_ moment: Moment) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac")
        let before = try Data(contentsOf: url)
        let version = try #require(FileVersion(atPath: url.path))
        let watch = StepWatch(holdAt: moment.matches)
        defer { watch.release() }
        let model = folder.open(watch.queue)
        let target = try row(url, in: model)
        let controller = RecoveryWindowController(notificationCenter: NotificationCenter())
        // Never shown: closing it tells its delegate all the same.
        let window = controller.makeWindow(for: model)

        let recovery = Task { await model.recover(target) }
        await waitUntil("the repair to get there") { watch.isHolding }
        window.close()
        #expect(!model.isRecovering(target))

        // Opened and pressed again at once, before the first one has noticed.
        let again = Task { await model.recover(target) }
        await waitUntil("the row to be busy again") { model.isRecovering(target) }
        #expect(FileVersion(atPath: url.path) == version)
        #expect(try Data(contentsOf: url) == before)
        // AppKit tells the delegate only once about a window that never came back.
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        watch.release()
        await recovery.value
        await again.value

        #expect(FileVersion(atPath: url.path) == version)
        #expect(try Data(contentsOf: url) == before)
        #expect(model.errorMessage == nil, "nobody is there to read it")
        #expect(folder.leftovers().isEmpty)
        model.refresh()
        await model.recover(try row(url, in: model))
        #expect(try Data(contentsOf: url) == Interrupted.repaired(before, .flac))
    }

    @Test("A window closed after the copy is finished, but before it is put in place, is in time")
    func windowClosedAtTheLastInstant() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let first = try folder.interrupt("recording_a.wav")
        let second = try folder.interrupt("recording_b.wav")
        let versions = [FileVersion(atPath: first.path), FileVersion(atPath: second.path)]
        let watch = StepWatch(holdAt: Moment.ready.matches)
        defer { watch.release() }
        let model = folder.open(watch.queue)
        let rows = [try row(first, in: model), try row(second, in: model)]
        let one = Task { await model.recover(rows[0]) }
        await waitUntil("the first copy to be finished") { watch.isHolding }
        let two = Task { await model.recover(rows[1]) }
        await waitUntil("the second row to be busy") { model.isRecovering(rows[1]) }

        // The second one begins once the first has handed over its result. This
        // test holds the main actor until then, so that nobody has taken it yet.
        watch.release()
        let limit = ContinuousClock.now + .seconds(30)
        while watch.steps.filter({ $0 == .began }).count < 2, ContinuousClock.now < limit { sched_yield() }
        try #require(watch.steps.filter { $0 == .began }.count == 2)
        model.cancelRepairs()
        await one.value
        await two.value

        #expect([FileVersion(atPath: first.path), FileVersion(atPath: second.path)] == versions)
        #expect(folder.leftovers().isEmpty)
        #expect(model.recordings.count == 2)
    }

    @Test("Quitting during a repair leaves the recording as it was, and no copy", arguments: Moment.allCases)
    private func quit(_ moment: Moment) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac")
        let version = try #require(FileVersion(atPath: url.path))
        let watch = StepWatch(holdAt: moment.matches)
        defer { watch.release() }
        let model = folder.open(watch.queue)
        let center = NotificationCenter()
        let controller = RecoveryWindowController(notificationCenter: center)
        _ = controller.makeWindow(for: model)

        let recovery = Task { await model.recover(try row(url, in: model)) }
        await waitUntil("the repair to get there") { watch.isHolding }
        #expect(folder.leftovers().count == (moment == .waiting ? 0 : 1))
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        // Now, not later: the app ends here, and the repair's thread with it.
        #expect(folder.leftovers().isEmpty)
        #expect(FileVersion(atPath: url.path) == version)

        // Should that thread live a moment longer, it changes nothing.
        watch.release()
        try await recovery.value
        #expect(folder.leftovers().isEmpty)
        #expect(FileVersion(atPath: url.path) == version)
    }

    @Test("Quitting before the copy exists means that none is made")
    func quitBeforeTheCopy() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac")
        let watch = StepWatch(holdAt: { $0 == .hasRoom })
        defer { watch.release() }
        let model = folder.open(watch.queue)
        let recovery = Task { await model.recover(try row(url, in: model)) }
        await waitUntil("the copy to be next") { watch.isHolding }

        model.abandonRepairs(limit: .seconds(20))
        #expect(folder.leftovers().isEmpty)
        watch.release()
        try await recovery.value

        // The app may end at any moment here, so one that is made and removed
        // again is one too many.
        #expect(watch.steps == [.began, .hasRoom])
        #expect(folder.leftovers().isEmpty)
    }

    @Test("Quitting while the copy is being created removes it once it is there")
    func quitDuringTheCreation() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac")
        let watch = StepWatch(holdAt: { $0 == .creating })
        defer { watch.release() }
        let foundCopy = OSAllocatedUnfairLock(initialState: [Bool]())
        let model = folder.open(RepairQueue(didReach: { watch.note($0) }, removeFile: { copy in
            let exists = access(copy.path, F_OK) == 0
            foundCopy.withLock { $0.append(exists) }
            RepairJob.unlink(copy)
        }))
        let recovery = Task { await model.recover(try row(url, in: model)) }
        await waitUntil("the creation to begin") { watch.isHolding }

        model.abandonRepairs(limit: .milliseconds(200))
        watch.release()
        try await recovery.value
        await waitUntil("both removals") { foundCopy.withLock { $0.count } == 2 }

        #expect(foundCopy.withLock { $0.first } == true, "it looked for the copy before there was one")
        #expect(folder.leftovers().isEmpty)
    }

    @Test("A repair asks for the free space now and then, not at every piece")
    func freeSpaceIsAskedRarely() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac")
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let watch = StepWatch()
        let model = folder.open(RepairQueue(didReach: { watch.note($0) }, freeSpace: { _ in
            asked.withLock { $0 += 1 }
            return nil
        }))
        let start = ContinuousClock.now
        await model.recover(try row(url, in: model))
        let seconds = Int((ContinuousClock.now - start).components.seconds)

        #expect(model.errorMessage == nil, "unknown is not full")
        #expect(model.recordings.isEmpty)
        let pieces = watch.steps.count
        try #require(pieces > 100)
        let times = asked.withLock { $0 }
        // Once before the copy, then at most once a second.
        #expect(times >= 1 && times <= seconds + 2, "\(times) times for \(pieces) steps in \(seconds) s")
    }

    @Test("Quitting doesn't wait for a drive that never answers")
    func quitWithDeadDrive() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac")
        let watch = StepWatch(holdAt: Moment.copying.matches)
        defer { watch.release() }
        let stuck = DispatchSemaphore(value: 0)
        let model = folder.open(RepairQueue(didReach: { watch.note($0) }, removeFile: { copy in
            _ = stuck.wait(timeout: .now() + 30)
            RepairJob.unlink(copy)
        }))
        let recovery = Task { await model.recover(try row(url, in: model)) }
        await waitUntil("the copying to begin") { watch.isHolding }

        let start = ContinuousClock.now
        model.abandonRepairs(limit: .milliseconds(100))
        #expect(ContinuousClock.now - start < .seconds(15))
        for _ in 0..<2 { stuck.signal() }
        watch.release()
        try await recovery.value
    }

    // MARK: The file changes meanwhile

    enum Change: String, CaseIterable, Sendable {
        case replaced, writtenTo, finished, deleted
    }

    @Test("A file that changed during its repair is left alone",
          arguments: Change.allCases, [Moment.waiting, .copying, .ready])
    private func changedMeanwhile(_ change: Change, at moment: Moment) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.wav")
        let watch = StepWatch(holdAt: moment.matches)
        defer { watch.release() }
        let model = folder.open(watch.queue)
        let target = try row(url, in: model)
        let recovery = Task { await model.recover(target) }
        await waitUntil("the repair to get there") { watch.isHolding }

        var expected: Data? = try Data(contentsOf: url)
        switch change {
        case .replaced:
            // Another file with the same bytes.
            try expected?.write(to: url, options: .atomic)
        case .writtenTo:
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(repeating: 7, count: 4_096))
            try handle.close()
            expected?.append(Data(repeating: 7, count: 4_096))
        case .finished:
            // The same file and the same length, with a header that is right.
            let finished = try Interrupted.repaired(try #require(expected), .wav)
            let handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: finished.prefix(44))
            try handle.close()
            expected = finished
        case .deleted:
            try FileManager.default.removeItem(at: url)
            expected = nil
        }
        let version = FileVersion(atPath: url.path)

        watch.release()
        await recovery.value
        #expect((try? Data(contentsOf: url)) == expected)
        #expect(FileVersion(atPath: url.path) == version)
        // Deleted before the copy opened it, or while it had it open.
        let gone = "The recording couldn't be read. Check that the file still exists and is readable."
        #expect(model.errorMessage == (change == .deleted && moment == .waiting ? gone : changedMessage))
        #expect(folder.leftovers().isEmpty)
        #expect(!model.isRecovering(target))
    }

    @Test("Another save folder chosen during a repair doesn't stop it")
    func saveFolderChanged() async throws {
        let folder = try Folder()
        let other = try Folder()
        defer { folder.remove(); other.remove() }
        let url = try folder.interrupt("recording_a.wav")
        let expected = try Interrupted.repaired(Data(contentsOf: url), .wav)
        let watch = StepWatch(holdAt: Moment.copying.matches)
        defer { watch.release() }
        let model = folder.open(watch.queue)
        let recovery = Task { await model.recover(try row(url, in: model)) }
        await waitUntil("the copying to begin") { watch.isHolding }
        folder.location.setSaveDirectory(other.directory)
        watch.release()
        try await recovery.value
        #expect(model.errorMessage == nil)
        #expect(try Data(contentsOf: url) == expected)
    }

    // MARK: A recording starts meanwhile

    @Test("A recording that claimed the path during a repair keeps its file",
          arguments: [Moment.copying, .ready])
    private func pathClaimed(_ moment: Moment) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac")
        let version = try #require(FileVersion(atPath: url.path))
        let watch = StepWatch(holdAt: moment.matches)
        defer { watch.release() }
        var active: URL?
        let model = folder.open(watch.queue) { active }
        let recovery = Task { await model.recover(try row(url, in: model)) }
        await waitUntil("the repair to get there") { watch.isHolding }

        // The very same file, so that only the claim can protect it.
        active = folder.directory.appendingPathComponent("./\(url.lastPathComponent)")
        watch.release()
        try await recovery.value

        #expect(FileVersion(atPath: url.path) == version)
        #expect(model.errorMessage?.hasPrefix("This recording is still in use.") == true)
        #expect(model.recordings.isEmpty)
        #expect(folder.leftovers().isEmpty)
        active = nil
        model.refresh()
        #expect(model.recordings.count == 1, "refused is not recovered")
    }

    @Test("A recording starts, records and stops while another one is recovered")
    func recordingMeanwhile() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac")
        let expected = try Interrupted.repaired(Data(contentsOf: url), .flac)
        let capture = MockAudioCapturing()
        let controller = RecordingController(
            captureManager: capture, audioRecorder: AudioRecorder(),
            saveLocation: folder.location, audioSource: MockAudioSourceProviding()
        )
        func play() {
            for _ in 0..<40 {
                capture.simulateAudioBuffer(SampleBufferFixtures.makePCMBuffer(
                    channels: 2, frames: 1_024, interleaved: false
                ) { _, frame in Float(sin(Double(frame) * 0.1)) * 0.25 })
            }
        }
        let watch = StepWatch(holdAt: Moment.copying.matches)
        defer { watch.release() }
        let model = folder.open(watch.queue) { controller.recordingURL }
        let target = try row(url, in: model)
        let recovery = Task { await model.recover(target) }
        await waitUntil("the copying to begin") { watch.isHolding }

        // The repair stands still, so nothing here can have waited for it.
        let first = try await controller.startRecording(format: .wav)
        play()
        try await controller.stopRecording()
        #expect(watch.isHolding)
        #expect(try AVAudioFile(forReading: first).length == 40 * 1_024)

        // And one that is still going when the repair ends.
        let second = try await controller.startRecording(format: .wav)
        play()
        watch.release()
        await recovery.value
        #expect(model.errorMessage == nil)
        #expect(model.recordings.isEmpty, "the recording in progress was offered")
        #expect(try Data(contentsOf: url) == expected)
        play()
        try await controller.stopRecording()
        #expect(try AVAudioFile(forReading: second).length == 80 * 1_024)
    }

    // MARK: Nothing to give back

    @Test("A FLAC whose length can't be counted is not reported as recovered")
    func uncountable() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac", buffers: 40)
        // A crash with less than one packet on disk: the header is still blank.
        var bytes = try Data(contentsOf: url)
        let comment = Int(bytes[43]) << 16 | Int(bytes[44]) << 8 | Int(bytes[45])
        bytes.removeSubrange((46 + comment + 1)...)
        try bytes.write(to: url)
        let isBlank = bytes[4..<42].allSatisfy { $0 == 0 }
        try #require(isBlank)
        let model = folder.open()
        let target = try row(url, in: model)

        await model.recover(target)

        #expect(model.errorMessage == alert(.noReadableAudio))
        #expect(try Data(contentsOf: url) == bytes)
        #expect(folder.leftovers().isEmpty)
        model.refresh()
        #expect(model.recordings == [target], "it went away as if it had been recovered")
    }

    @Test("A FLAC damaged only at its beginning is kept, and not called empty")
    func damagedBeginning() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = try folder.interrupt("recording_a.flac")
        var bytes = try Data(contentsOf: url)
        let audio = 46 + (Int(bytes[43]) << 16 | Int(bytes[44]) << 8 | Int(bytes[45]))
        // Inside the first block only: noise takes over 20,000 bytes a block.
        for i in (audio + 1_000)..<(audio + 1_200) { bytes[i] = ~bytes[i] }
        try bytes.write(to: url)
        let model = folder.open()
        let target = try row(url, in: model)

        await model.recover(target)

        #expect(model.errorMessage == alert(.noReadableAudio))
        // Nearly all of its sound is there, so only the reading may be blamed.
        let words = try #require(AudioFileRecoveryError.noReadableAudio.errorDescription)
        #expect(words.hasPrefix("Home Rec couldn't"))
        #expect(try Data(contentsOf: url) == bytes)
        #expect(folder.leftovers().isEmpty)
        model.refresh()
        #expect(model.recordings == [target])
    }
}

// MARK: - On other drives

@MainActor
@Suite(.serialized, .hangLimit, .enabled("hdiutil cannot run here, so no test volume can be mounted") {
    await DiskImage.isAvailable()
})
struct LongRecoveryDriveTests {

    @Test("A drive pulled out during a repair: the recording is still there, and can be recovered later",
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus], [Moment.copying, .counting, .ready])
    private func pulledOut(_ fileSystem: DiskImage.FileSystem, at moment: Moment) async throws {
        try await DiskImage.withVolume(fileSystem) { disk in
            let folder = try Folder(disk.volume)
            let url = try folder.interrupt("recording_a.flac")
            let before = try Data(contentsOf: url)
            // As for a take that was cut short a while ago, not a moment.
            sync()
            let watch = StepWatch(holdAt: moment.matches)
            defer { watch.release() }
            let model = folder.open(watch.queue)
            let target = try row(url, in: model)
            let recovery = Task { await model.recover(target) }
            await waitUntil("the repair to get there") { watch.isHolding }
            try await disk.pullOut()
            watch.release()
            await recovery.value
            // Gone while it was copied, or in the instant before the replacement.
            #expect(model.errorMessage == (moment == .ready ? changedMessage
                : "The recording couldn't be read. Check that the file still exists and is readable."))
            #expect(!model.isRecovering(target))

            try await disk.attach()
            #expect(try Data(contentsOf: url) == before)
            model.errorMessage = nil
            model.refresh()
            await model.recover(try row(url, in: model))
            #expect(model.errorMessage == nil)
            #expect(try Data(contentsOf: url) == Interrupted.repaired(before, .flac))
        }
    }

    @Test("The copy takes its room before it starts, or is refused",
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus, .apfs])
    func room(_ fileSystem: DiskImage.FileSystem) async throws {
        try await DiskImage.withVolume(fileSystem, megabytes: 160) { disk in
            let folder = try Folder(disk.volume)
            let url = try folder.interrupt("recording_a.flac")
            let before = try Data(contentsOf: url)
            func free() throws -> Int {
                var volume = statfs()
                try #require(statfs(disk.volume.path, &volume) == 0)
                return Int(volume.f_bavail) * Int(volume.f_bsize)
            }

            // A recording started now sees how much will really be left.
            let watch = StepWatch(holdAt: Moment.copying.matches)
            defer { watch.release() }
            let model = folder.open(watch.queue)
            let target = try row(url, in: model)
            sync()
            let empty = try free()
            let recovery = Task { await model.recover(target) }
            await waitUntil("the copying to begin") { watch.isHolding }
            #expect(empty - (try free()) >= before.count)
            // Quitting, on a drive that may not let go of an open file.
            model.abandonRepairs(limit: .seconds(20))
            #expect(folder.leftovers().isEmpty)
            watch.release()
            await recovery.value
            #expect(try Data(contentsOf: url) == before)

            // Room for the copy, but then not quite enough left for a recording.
            let needed = before.count + Int(DiskSpace.minimumBytesToRecord)
            let filler = try disk.leaveFree(needed - (1 << 20))
            let full = StepWatch()
            let refused = folder.open(full.queue)
            await refused.recover(try row(url, in: refused))
            #expect(refused.errorMessage == noRoomMessage)
            #expect(full.steps == [.began], "it copied before it knew")
            #expect(folder.leftovers().isEmpty)
            #expect(try Data(contentsOf: url) == before)
            try FileManager.default.removeItem(at: filler)

            // And with just enough.
            _ = try disk.leaveFree(needed + (2 << 20))
            refused.errorMessage = nil
            await refused.recover(try row(url, in: refused))
            #expect(refused.errorMessage == nil)
            #expect(refused.recordings.isEmpty)
        }
    }

    /// 60 MB, as after five minutes of WAV.
    private func longTake(in folder: Folder) throws -> URL {
        let url = try folder.interrupt("recording_a.wav", buffers: 3)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        for _ in 0..<60 { try handle.write(contentsOf: Data(repeating: 1, count: 1_000_000)) }
        return url
    }

    @Test("A recording can start while a repair is asked for on a drive with little room",
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus, .apfs])
    func startOnASmallDrive(_ fileSystem: DiskImage.FileSystem) async throws {
        try await DiskImage.withVolume(fileSystem, megabytes: 400) { disk in
            let folder = try Folder(disk.volume)
            let url = try longTake(in: folder)
            let version = FileVersion(atPath: url.path)
            _ = try disk.leaveFree(130 << 20)
            let recorder = Recorder(savingTo: folder.location)
            let watch = StepWatch(holdAt: Moment.copying.matches)
            defer { watch.release() }
            let model = folder.open(watch.queue) { recorder.controller.recordingURL }
            let target = try row(url, in: model)

            let recovery = Task { await model.recover(target) }
            await waitUntil("the repair to copy, or to be refused") { watch.isHolding || model.errorMessage != nil }
            let take = try await recorder.controller.startRecording(format: .wav)
            recorder.play(seconds: 5)
            try await recorder.controller.stopRecording()
            #expect(try AVAudioFile(forReading: take).length == 5 * 48_000)

            watch.release()
            await recovery.value
            #expect(model.errorMessage == noRoomMessage)
            #expect(FileVersion(atPath: url.path) == version)
            #expect(folder.leftovers().isEmpty)
        }
    }

    @Test("A running recording loses nothing to a repair on a drive with little room")
    func runningOnASmallDrive() async throws {
        try await DiskImage.withVolume(.exFAT, megabytes: 400) { disk in
            let folder = try Folder(disk.volume)
            let url = try longTake(in: folder)
            let version = FileVersion(atPath: url.path)
            _ = try disk.leaveFree(110 << 20)
            let recorder = Recorder(savingTo: folder.location)
            let watch = StepWatch(holdAt: Moment.copying.matches)
            defer { watch.release() }
            let model = folder.open(watch.queue) { recorder.controller.recordingURL }
            let target = try row(url, in: model)

            let take = try await recorder.controller.startRecording(format: .wav)
            let recovery = Task { await model.recover(target) }
            await waitUntil("the repair to copy, or to be refused") { watch.isHolding || model.errorMessage != nil }
            recorder.play(seconds: 400)
            try await recorder.controller.stopRecording()
            #expect(try AVAudioFile(forReading: take).length == 400 * 48_000)

            watch.release()
            await recovery.value
            #expect(model.errorMessage == noRoomMessage)
            #expect(FileVersion(atPath: url.path) == version)
            #expect(folder.leftovers().isEmpty)
        }
    }

    @Test("A repair gives its room to a recording that comes to need it",
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus, .apfs], [Moment.copying, .counting])
    private func roomIsGivenUp(_ fileSystem: DiskImage.FileSystem, at moment: Moment) async throws {
        try await DiskImage.withVolume(fileSystem, megabytes: 300) { disk in
            let folder = try Folder(disk.volume)
            let url = try folder.interrupt("recording_a.flac")
            let version = try #require(FileVersion(atPath: url.path))
            _ = try disk.leaveFree(version.byteCount + Int(DiskSpace.minimumBytesToRecord) + (5 << 20))
            let recorder = Recorder(savingTo: folder.location)
            let watch = StepWatch(times: 2, holdAt: moment.matches)
            defer { watch.release(); watch.release() }
            var asked = 0
            let queue = RepairQueue(didReach: { watch.note($0) }, freeSpaceInterval: .zero)
            let model = folder.open(queue) { asked += 1; return recorder.controller.recordingURL }
            let target = try row(url, in: model)

            let recovery = Task { await model.recover(target) }
            await waitUntil("the repair to get there") { watch.holds == 1 }
            let take = try await recorder.controller.startRecording(format: .wav)
            recorder.play(seconds: 60)
            // Without closing the file: the recording goes on.
            #expect(recorder.controller.recordingURL == take)
            await waitUntil("the sound to be on the drive", timeout: .seconds(60)) {
                (FileVersion(atPath: take.path)?.byteCount ?? 0) >= 60 * 48_000 * 4
            }
            let before = asked
            watch.release()
            await waitUntil("the next piece") { watch.holds == 2 }
            await waitUntil("the repair to ask whether a recording is running") { asked > before }
            let steps = watch.steps.count
            #expect(model.isRecovering(target))
            watch.release()
            await recovery.value

            #expect(watch.steps.count == steps, "it went on")
            #expect(model.errorMessage == noRoomMessage)
            #expect(folder.leftovers().isEmpty)
            #expect(FileVersion(atPath: url.path) == version)
            recorder.play(seconds: 1)
            try await recorder.controller.stopRecording()
            #expect(try AVAudioFile(forReading: take).length == 61 * 48_000)
        }
    }

    @Test("Without a recording, a repair that had room at the start goes on when the room shrinks")
    func nobodyNeedsTheRoom() async throws {
        try await DiskImage.withVolume(.exFAT, megabytes: 300) { disk in
            let folder = try Folder(disk.volume)
            let url = try folder.interrupt("recording_a.flac")
            let expected = try Interrupted.repaired(Data(contentsOf: url), .flac)
            _ = try disk.leaveFree(expected.count + Int(DiskSpace.minimumBytesToRecord) + (5 << 20))
            let watch = StepWatch(holdAt: Moment.copying.matches)
            defer { watch.release() }
            let model = folder.open(RepairQueue(didReach: { watch.note($0) }, freeSpaceInterval: .zero))
            let recovery = Task { await model.recover(try row(url, in: model)) }
            await waitUntil("the copying to begin") { watch.isHolding }
            _ = try disk.leaveFree(20 << 20)
            watch.release()
            try await recovery.value
            #expect(model.errorMessage == nil)
            #expect(try Data(contentsOf: url) == expected)
        }
    }
}

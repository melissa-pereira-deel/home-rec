//
//  LastRecordingTests.swift
//  HomeRecTests
//
//  The last recording outlives the launch that made it (BL-143). It is
//  remembered once its file has closed, and only shown again while that file
//  is still where it was saved. A drive that is unplugged hides the row
//  without losing it (BL-186a).
//

import Testing
import AppKit
import Foundation
import os
@testable import HomeRec

/// A folder standing in for an external drive. Unplugging moves it aside, so
/// its files keep their identity, as they do on a real drive.
final class FakeDrive: Sendable {
    /// Answers for the next questions, in order. Then it tells the truth.
    typealias Answer = @Sendable () -> Bool

    let volume: URL
    private let elsewhere: URL
    private let state = OSAllocatedUnfairLock(
        initialState: (isPluggedIn: true, scripted: [Answer](), askedOffMain: false)
    )

    init(named name: String = "Stick", in folder: URL) throws {
        volume = folder.appendingPathComponent(name, isDirectory: true)
        elsewhere = folder.appendingPathComponent("\(name) unplugged", isDirectory: true)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
    }

    var files: SavedFileCheck { SavedFileCheck { [self] in isUnplugged($0) } }

    var askedOffMain: Bool { state.withLock { $0.askedOffMain } }

    func makeFile(_ name: String) throws -> URL {
        let url = volume.appendingPathComponent(name)
        try Data("RIFF".utf8).write(to: url)
        return url
    }

    func unplug() throws {
        try FileManager.default.moveItem(at: volume, to: elsewhere)
        state.withLock { $0.isPluggedIn = false }
    }

    func plugIn() throws {
        try FileManager.default.moveItem(at: elsewhere, to: volume)
        state.withLock { $0.isPluggedIn = true }
    }

    func answer(_ answers: Answer...) { state.withLock { $0.scripted = answers } }

    private func isUnplugged(_ path: String) -> Bool {
        guard path.hasPrefix(volume.path + "/") else { return false }
        let offMain = !Thread.isMainThread
        let scripted: Answer? = state.withLock {
            if offMain { $0.askedOffMain = true }
            return $0.scripted.isEmpty ? nil : $0.scripted.removeFirst()
        }
        return scripted?() ?? state.withLock { !$0.isPluggedIn }
    }
}

@MainActor
struct LastRecordingTests {

    /// A scratch folder holding real files, and a settings domain of its own.
    /// The test host is the app itself, so the standard domain would be the
    /// developer's own settings.
    @MainActor
    private struct Fixture {
        let directory: URL
        let defaultsName = "LastRecordingTests-\(UUID().uuidString)"
        let defaults: UserDefaults

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LastRecordingTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defaults = try #require(UserDefaults(suiteName: defaultsName))
        }

        func makeFile(_ name: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data("RIFF".utf8).write(to: url)
            return url
        }

        /// What a fresh launch would read.
        func relaunchedStore() -> LastRecordingStore {
            LastRecordingStore(defaults: defaults)
        }

        func makeViewModel(_ controller: MockRecordingControlling) -> RecorderViewModel {
            RecorderViewModel(
                controller: controller,
                permissions: MockPermissionProviding(.granted),
                clock: ManualClock(),
                audioSource: MockAudioSourceProviding(),
                lastRecordingStore: LastRecordingStore(defaults: defaults)
            )
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: defaultsName)
        }
    }

    // MARK: - The store

    @Test("A saved recording is read back by the next launch")
    func storeRoundTrip() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let url = try f.makeFile("take.wav")

        LastRecordingStore(defaults: f.defaults).save(url)

        let restored = try #require(f.relaunchedStore().load())
        #expect(restored.url == url)
        #expect(restored.drag == nil)
    }

    @Test("A recording moved or deleted since is not offered, and is forgotten")
    func storeDropsMissingFile() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let url = try f.makeFile("take.wav")
        LastRecordingStore(defaults: f.defaults).save(url)
        try FileManager.default.removeItem(at: url)

        #expect(f.relaunchedStore().load() == nil)

        // Forgotten, not just hidden: putting a file back at that path later
        // must not revive a row the user already saw disappear.
        try Data("RIFF".utf8).write(to: url)
        #expect(f.relaunchedStore().load() == nil)
    }

    @Test("Legacy paths, malformed identities and failed saves remain reveal-only")
    func unverifiedFiles() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let url = try f.makeFile("a take café.wav")
        f.defaults.set(url.path, forKey: "lastRecordingPath")
        let legacy = try #require(f.relaunchedStore().load())
        #expect(legacy.url == url)
        #expect(legacy.drag == nil)
        f.defaults.set(Data("invalid".utf8), forKey: "lastRecordingDrag")
        #expect(f.relaunchedStore().load()?.drag == nil)

        let drag = try #require(RecordingDrag(url: url))
        let store = f.relaunchedStore()
        store.save(url, drag: drag)
        #expect(f.relaunchedStore().load()?.drag == drag)
        store.save(url)
        #expect(f.relaunchedStore().load()?.drag == nil)
        store.save(url, drag: drag)
        store.save(nil)
        #expect(f.defaults.data(forKey: "lastRecordingDrag") == nil)
    }

    @Test("A stale identity never authorizes another path or a symlink back to the original")
    func replacedBeforeRelaunch() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let url = try f.makeFile("take.wav")
        let drag = try #require(RecordingDrag(url: url))
        f.relaunchedStore().save(url, drag: drag)
        let other = try f.makeFile("other.wav")
        f.defaults.set(other.path, forKey: "lastRecordingPath")
        #expect(f.relaunchedStore().load() == nil)

        f.relaunchedStore().save(url, drag: drag)
        let original = f.directory.appendingPathComponent("original.wav")
        try FileManager.default.moveItem(at: url, to: original)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: original)
        #expect(f.makeViewModel(MockRecordingControlling()).lastRecordingURL == nil)
    }

    // MARK: - The view model

    @Test("A stopped take is the last recording after a relaunch")
    func stoppedTakeSurvivesRelaunch() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let controller = MockRecordingControlling()
        controller.fileURL = try f.makeFile("take.wav")

        let first = f.makeViewModel(controller)
        await first.startRecording()
        await first.stopRecording()
        #expect(first.state == .idle)

        let relaunched = f.makeViewModel(MockRecordingControlling())
        #expect(first.recordingDrag?.url == controller.fileURL)
        #expect(relaunched.lastRecordingURL == controller.fileURL)
        let drag = try #require(relaunched.recordingDrag)
        #expect(drag == first.recordingDrag)
        #expect(RecordedFileView.pasteboardItem(for: drag) != nil)

        // Another process can replace the path after restoration.
        try FileManager.default.moveItem(at: controller.fileURL, to: f.directory.appendingPathComponent("moved.wav"))
        _ = try f.makeFile("take.wav")
        #expect(RecordedFileView.pasteboardItem(for: drag) == nil)
        #expect(f.makeViewModel(MockRecordingControlling()).lastRecordingURL == nil)
        relaunched.revealInFinder()
        #expect(relaunched.lastRecordingURL == nil)
    }

    @Test("A take that is still open is not remembered over the last closed one")
    func openTakeIsNotRemembered() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let controller = MockRecordingControlling()
        let closed = try f.makeFile("closed.wav")
        controller.fileURL = closed
        let viewModel = f.makeViewModel(controller)
        await viewModel.startRecording()
        await viewModel.stopRecording()

        // The next take is still recording when the app goes away. Its file
        // has not been closed, so it belongs to Recovery, not to this row.
        controller.fileURL = try f.makeFile("open.wav")
        await viewModel.startRecording()
        #expect(viewModel.state == .recording)

        let restored = try #require(f.relaunchedStore().load())
        #expect(restored.url == closed)
        #expect(restored.drag?.url == closed)
    }

    @Test("A failed take is remembered once its file has closed, not before")
    func failedTakeRememberedAfterTeardown() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let controller = MockRecordingControlling()
        controller.fileURL = try f.makeFile("failed.wav")
        let viewModel = f.makeViewModel(controller)
        let gate = Gate()
        defer { gate.release() }
        controller.onFinalizeHold = { await gate.wait() }

        await viewModel.startRecording()
        controller.emitStreamError("stream died")
        await waitUntil("the failed take's teardown to be in flight") { gate.isWaiting }
        #expect(f.relaunchedStore().load() == nil, "remembered while the file was still open")

        gate.release()
        await waitUntil("teardown to finish") { viewModel.allowsProcessTermination }
        let restored = try #require(f.relaunchedStore().load())
        #expect(restored.url == controller.fileURL)
        #expect(restored.drag == nil)
    }

    @Test("A launch whose last recording has gone shows no row")
    func relaunchWithMissingFileShowsNothing() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let url = try f.makeFile("take.wav")
        LastRecordingStore(defaults: f.defaults).save(url)
        try FileManager.default.removeItem(at: url)

        let viewModel = f.makeViewModel(MockRecordingControlling())

        #expect(viewModel.lastRecordingURL == nil)
    }

    /// Only the missing-file path is exercised: with the file present this
    /// opens a real Finder window.
    @Test("Reveal on a recording that has gone takes the row away")
    func revealMissingFileDropsRow() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let controller = MockRecordingControlling()
        controller.fileURL = try f.makeFile("take.wav")
        let viewModel = f.makeViewModel(controller)
        await viewModel.startRecording()
        await viewModel.stopRecording()
        try FileManager.default.removeItem(at: controller.fileURL)

        viewModel.revealInFinder()

        #expect(viewModel.lastRecordingURL == nil)
        try Data("RIFF".utf8).write(to: controller.fileURL)
        #expect(f.relaunchedStore().load() == nil, "the row came back on the next launch")
    }

    @Test("Without a store nothing is remembered")
    func noStoreRemembersNothing() async {
        let controller = MockRecordingControlling()
        let viewModel = RecorderViewModel(
            controller: controller,
            permissions: MockPermissionProviding(.granted),
            clock: ManualClock(),
            audioSource: MockAudioSourceProviding()
        )
        #expect(viewModel.lastRecordingURL == nil)
        await viewModel.startRecording()
        await viewModel.stopRecording()
        #expect(viewModel.lastRecordingURL == controller.fileURL, "this launch still shows it")
    }

    // MARK: - A drive that is away (BL-186a)

    /// The app with its last recording on an external drive.
    @MainActor
    private struct DriveFixture {
        let base: Fixture
        let drive: FakeDrive
        let center = NotificationCenter()
        let app = NotificationCenter()

        init() throws {
            base = try Fixture()
            drive = try FakeDrive(in: base.directory)
        }

        var store: LastRecordingStore { LastRecordingStore(defaults: base.defaults, files: drive.files) }

        func launch(
            _ controller: MockRecordingControlling = MockRecordingControlling(),
            permission: PermissionStatus = .granted
        ) -> RecorderViewModel {
            // Saving to the Mac, so only the last recording is on the drive.
            let location = MockSaveLocationProviding(directory: base.directory)
            location.configuredDirectory = nil
            return RecorderViewModel(
                controller: controller,
                permissions: MockPermissionProviding(permission),
                clock: ManualClock(),
                saveLocation: location,
                audioSource: MockAudioSourceProviding(),
                installLocation: MockInstallLocationProviding(),
                defaults: base.defaults,
                notificationCenter: app,
                driveNotifications: center,
                lastRecordingStore: store
            )
        }

        func saveTake() throws -> RecordingDrag {
            let drag = try #require(RecordingDrag(url: try drive.makeFile("take.wav")))
            store.save(drag.url, drag: drag)
            return drag
        }

        func unplug() throws {
            try drive.unplug()
            center.post(name: NSWorkspace.didUnmountNotification, object: nil)
        }

        func plugIn() throws {
            try drive.plugIn()
            center.post(name: NSWorkspace.didMountNotification, object: nil)
        }
    }

    @Test("Only a path in /Volumes whose drive is not mounted is on an unplugged drive", arguments: [
        ("/Volumes/Stick/a/take.wav", false),
        ("/Volumes/Gone/take.wav", true),
        ("/Volumes/Stick 1/take.wav", true),
        ("/Volumes/Sti/take.wav", true),
        ("/Volumes/take.wav", true),
        ("/Volumes/", false),
        ("/Users/me/Volumes/Gone/take.wav", false),
        ("/VolumesGone/take.wav", false),
    ])
    func unpluggedPaths(path: String, isUnplugged: Bool) {
        #expect(SavedFileCheck.isOnUnpluggedDrive(path, mountPoints: { ["/", "/Volumes/Stick"] }) == isUnplugged)
    }

    @Test("The list of mounted drives is the system's own")
    func systemMountPoints() {
        let mounted = SavedFileCheck.mountPoints()
        #expect(mounted.contains("/"))
        #expect(mounted.contains("/System/Volumes/Data"))
        #expect(SavedFileCheck().isUnplugged("/Volumes/\(UUID().uuidString)/take.wav"))
    }

    @Test("A launch with the drive away hides the recording, and a later one has it back with its drag")
    func storeKeepsAwayRecording() throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let drag = try f.saveTake()

        try f.drive.unplug()
        #expect(f.store.load() == nil)
        #expect(f.launch().lastRecordingURL == nil)

        try f.drive.plugIn()
        let relaunched = f.launch()
        #expect(relaunched.lastRecordingURL == drag.url)
        #expect(relaunched.recordingDrag == drag)
    }

    @Test("A recording saved without its identity comes back without a drag")
    func storeKeepsAwayPath() throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let url = try f.drive.makeFile("failed.wav")
        f.store.save(url)
        try f.drive.unplug()
        #expect(f.store.load() == nil)
        try f.drive.plugIn()
        let restored = try #require(f.store.load())
        #expect(restored.url.path == url.path)
        #expect(restored.drag == nil)
    }

    @Test("A recording that cannot be looked at is kept")
    func storeKeepsUnreadableRecording() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let folder = f.directory.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = try f.makeFile("locked/take.wav")
        for drag in [RecordingDrag(url: url), nil] {
            f.relaunchedStore().save(url, drag: drag)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
            let whileLocked = f.relaunchedStore().load()
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            #expect(whileLocked == nil)
            #expect(f.relaunchedStore().load()?.url.path == url.path)
        }
    }

    @Test("With its drive here, a deleted or replaced recording is forgotten")
    func storeForgetsGoneRecordingOnDrive() throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        for isReplaced in [false, true] {
            let drag = try f.saveTake()
            let kept = f.drive.volume.appendingPathComponent("kept-\(isReplaced).wav")
            try FileManager.default.moveItem(at: drag.url, to: kept)
            if isReplaced { _ = try f.drive.makeFile("take.wav") }
            #expect(f.store.load() == nil)
            #expect(f.store.saved == nil)
            try? FileManager.default.removeItem(at: drag.url)
        }
    }

    @Test("A drive that comes or goes during the look does not make its recording look deleted")
    func driveMovesDuringLook() throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        _ = try f.saveTake()
        try f.drive.unplug()
        // Here when first asked, away afterwards.
        f.drive.answer({ false }, { true })
        #expect(f.store.load() == nil)
        #expect(f.store.saved != nil)
        // Away when first asked, here afterwards.
        f.drive.answer({ true }, { false })
        #expect(f.store.load() == nil)
        #expect(f.store.saved != nil)
    }

    /// Without Screen Recording access neither view has a Save to row, whose
    /// handlers are the only ones the views have.
    @Test("The row follows its drive while the app is open", arguments: [PermissionStatus.granted, .denied])
    func rowFollowsDrive(permission: PermissionStatus) async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let drag = try f.saveTake()
        let viewModel = f.launch(permission: permission)
        #expect(viewModel.recordingDrag == drag)

        for _ in 0..<2 {
            try f.unplug()
            await waitUntil("the row to go with its drive") { viewModel.lastRecordingURL == nil }
            #expect(viewModel.recordingDrag == nil)
            #expect(!viewModel.showError)

            try f.plugIn()
            await waitUntil("the row to come back") { viewModel.lastRecordingURL != nil }
            #expect(viewModel.lastRecordingURL == drag.url)
            #expect(viewModel.recordingDrag == drag)
            #expect(!viewModel.showError)
        }
        #expect(f.drive.askedOffMain, "the returned drive was looked at on the main actor")
    }

    @Test("Opening the menu-bar popover catches up with the drive")
    func popoverOpenFollowsDrive() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let drag = try f.saveTake()
        let viewModel = f.launch()
        try f.drive.unplug()
        viewModel.refreshSaveLocationDisplay()
        #expect(viewModel.lastRecordingURL == nil, "the popover would open with the row still there")
        try f.drive.plugIn()
        viewModel.refreshSaveLocationDisplay()
        await waitUntil("the row to come back") { viewModel.recordingDrag == drag }
    }

    @Test("A recording on the Mac's own disk stays when a drive is unplugged")
    func otherDriveLeavesRow() throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let url = try f.base.makeFile("take.wav")
        f.store.save(url)
        let viewModel = f.launch()
        try f.unplug()
        viewModel.refreshSaveLocationDisplay()
        #expect(viewModel.lastRecordingURL?.path == url.path)
    }

    @Test("A recording deleted while its drive was away stays hidden, and the next launch forgets it")
    func deletedWhileAway() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let drag = try f.saveTake()
        try f.drive.unplug()
        let viewModel = f.launch()
        try f.plugIn()
        try FileManager.default.removeItem(at: drag.url)
        viewModel.refreshSaveLocationDisplay()
        await waitUntil("the drive to be looked at") { f.drive.askedOffMain }
        await settle()
        #expect(viewModel.lastRecordingURL == nil)
        #expect(f.launch().lastRecordingURL == nil)
        #expect(f.store.saved == nil)
    }

    @Test("Plugging in another drive with the same name does not lose the recording")
    func anotherDriveWithTheSameName() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let drag = try f.saveTake()
        let viewModel = f.launch()
        try f.unplug()
        #expect(viewModel.lastRecordingURL == nil)

        // The path exists again, on a drive that has no such file.
        try FileManager.default.createDirectory(at: f.drive.volume, withIntermediateDirectories: false)
        f.drive.answer({ false }, { false }, { false })
        f.center.post(name: NSWorkspace.didMountNotification, object: nil)
        await waitUntil("the other drive to be looked at") { f.drive.askedOffMain }
        await settle()
        #expect(viewModel.lastRecordingURL == nil)

        try FileManager.default.removeItem(at: f.drive.volume)
        try f.plugIn()
        await waitUntil("the row to come back") { viewModel.recordingDrag == drag }
    }

    @Test("Coming back to Home Rec looks again for a recording that could not be read")
    func activationLooksAgain() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let drag = try f.saveTake()
        let folder = f.drive.volume.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)
        let viewModel = f.launch()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        #expect(viewModel.lastRecordingURL == nil)
        f.app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await waitUntil("the row to come back") { viewModel.recordingDrag == drag }
    }

    @Test("Show in Finder with the drive away takes the row away and keeps the recording")
    func revealWhileAway() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let drag = try f.saveTake()
        let viewModel = f.launch()
        try f.drive.unplug()

        viewModel.revealInFinder()

        #expect(viewModel.lastRecordingURL == nil)
        #expect(!viewModel.showError)
        try f.plugIn()
        await waitUntil("the row to come back") { viewModel.recordingDrag == drag }
    }

    @Test("A drive that returns during a take does not bring its row over the new one, even once that is deleted")
    func newerTakeWins() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        _ = try f.saveTake()
        try f.drive.unplug()
        let controller = MockRecordingControlling()
        controller.fileURL = try f.base.makeFile("new.wav")
        let viewModel = f.launch(controller)

        await viewModel.startRecording()
        try f.plugIn()
        await settle()
        #expect(viewModel.lastRecordingURL == controller.fileURL)
        await viewModel.stopRecording()
        await settle()
        #expect(viewModel.lastRecordingURL == controller.fileURL)

        try FileManager.default.removeItem(at: controller.fileURL)
        viewModel.revealInFinder()
        viewModel.refreshSaveLocationDisplay()
        await settle()
        #expect(viewModel.lastRecordingURL == nil)
        #expect(f.launch().lastRecordingURL == nil)
    }

    @Test("A take deleted before it was stopped still replaces the recording that is away")
    func newerTakeWinsWhenDeletedWhileRecording() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        _ = try f.saveTake()
        try f.drive.unplug()
        let controller = MockRecordingControlling()
        controller.fileURL = try f.base.makeFile("new.wav")
        controller.onStop = { try? FileManager.default.removeItem(at: controller.fileURL) }
        let viewModel = f.launch(controller)
        await viewModel.startRecording()
        await viewModel.stopRecording()
        try f.plugIn()
        await settle()
        #expect(viewModel.lastRecordingURL == nil)
        #expect(f.launch().lastRecordingURL == nil)
    }

    @Test("A drive that returns while a take is starting waits until the start has failed")
    func returnDuringFailedStart() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let drag = try f.saveTake()
        try f.drive.unplug()
        let controller = MockRecordingControlling()
        controller.startError = CocoaError(.fileWriteUnknown)
        let viewModel = f.launch(controller)
        var shownWhileStarting: URL?
        controller.onStart = {
            try? f.plugIn()
            await settle()
            shownWhileStarting = viewModel.lastRecordingURL
        }
        await viewModel.startRecording()
        #expect(shownWhileStarting == nil)
        await waitUntil("the row to come back") { viewModel.recordingDrag == drag }
    }

    @Test("A drive that returns while a failed take is closing waits for the close")
    func returnDuringFailedTeardown() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let controller = MockRecordingControlling()
        controller.fileURL = try f.drive.makeFile("failed.wav")
        let gate = Gate()
        defer { gate.release() }
        controller.onFinalizeHold = { await gate.wait() }
        let viewModel = f.launch(controller)
        await viewModel.startRecording()
        controller.emitStreamError("the drive went")
        await waitUntil("the teardown to be in flight") { gate.isWaiting }
        #expect(!viewModel.showsRecordingControls)

        try f.unplug()
        await settle()
        #expect(viewModel.lastRecordingURL != nil, "the row changed before the take had closed")
        gate.release()
        await waitUntil("the teardown to finish") { viewModel.allowsProcessTermination }
        #expect(viewModel.lastRecordingURL == nil)
        #expect(f.store.saved?.path == controller.fileURL.path, "forgot a take whose drive is only away")

        try f.plugIn()
        await waitUntil("the row to come back") { viewModel.lastRecordingURL != nil }
        #expect(viewModel.lastRecordingURL?.path == controller.fileURL.path)
        #expect(viewModel.recordingDrag == nil, "a failed take may not be dragged")
    }

    @Test("An older recording whose drive returned during a failed take stays replaced")
    func returnedRowWaitsForFailedTake() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        _ = try f.saveTake()
        try f.drive.unplug()
        let controller = MockRecordingControlling()
        controller.fileURL = try f.base.makeFile("failed.wav")
        let gate = Gate()
        defer { gate.release() }
        controller.onFinalizeHold = { await gate.wait() }
        let viewModel = f.launch(controller)
        await viewModel.startRecording()
        controller.emitStreamError("stream died")
        await waitUntil("the teardown to be in flight") { gate.isWaiting }
        try f.plugIn()
        gate.release()
        await waitUntil("the teardown to finish") { viewModel.allowsProcessTermination }
        await settle()
        #expect(viewModel.lastRecordingURL == controller.fileURL)
        #expect(f.store.saved?.path == controller.fileURL.path)
    }

    @Test("A take whose drive is unplugged as it stops comes back with its drag")
    func unpluggedWhileStopping() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let controller = MockRecordingControlling()
        controller.fileURL = try f.drive.makeFile("take.wav")
        let drag = try #require(RecordingDrag(url: controller.fileURL))
        controller.onStop = { try? f.drive.unplug() }
        let viewModel = f.launch(controller)
        var reported: [URL] = []
        viewModel.onTakeFinalized = { reported.append($0.url) }
        await viewModel.startRecording()
        await viewModel.stopRecording()
        #expect(viewModel.state == .idle)
        #expect(viewModel.lastRecordingURL == nil)
        #expect(reported == [controller.fileURL], "its stems would never be made")

        try f.plugIn()
        await waitUntil("the row to come back") { viewModel.recordingDrag == drag }
    }

    @Test("A drive that returns while the last look at it is still running is looked at again")
    func returnDuringCheck() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let drag = try f.saveTake()
        try f.drive.unplug()
        let viewModel = f.launch()
        let drive = f.drive
        // Back for a moment, away again during the look, and then back for good.
        drive.answer({ false }, { false }, { try? drive.plugIn(); return true })
        viewModel.refreshSaveLocationDisplay()
        viewModel.refreshSaveLocationDisplay()
        await waitUntil("the row to come back") { viewModel.recordingDrag == drag }
    }

    @Test("What a look finds is dropped once a newer take has been saved")
    func staleLookIsDropped() async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let newer = try f.base.makeFile("newer.wav").path
        let store = f.store
        nonisolated(unsafe) let defaults = f.base.defaults
        _ = try f.saveTake()
        // Saved during the look, which then finds the older file.
        f.drive.answer({
            defaults.set(newer, forKey: "lastRecordingPath")
            return false
        })
        #expect(await store.loadInBackground() == nil)
        #expect(store.saved?.path == newer)
    }

    /// Held back by the main actor itself, which the check cannot start without:
    /// no thread is blocked to keep it waiting.
    @Test("A look at the drive that is still running when a take starts leaves the new take alone",
          arguments: [false, true])
    func takeStartsDuringLook(stops: Bool) async throws {
        let f = try DriveFixture()
        defer { f.base.cleanup() }
        let old = try f.saveTake()
        try f.drive.unplug()
        let controller = MockRecordingControlling()
        controller.fileURL = try f.base.makeFile("new.wav")
        let viewModel = f.launch(controller)
        try f.drive.plugIn()

        viewModel.refreshSaveLocationDisplay()
        await viewModel.startRecording()
        try #require(viewModel.state == .recording)
        try #require(!f.drive.askedOffMain, "the look was over before the take began, so this proves nothing")

        // Let it look, find the old recording, and report back.
        await waitUntil("the drive to be looked at") { f.drive.askedOffMain }
        #expect(await f.store.loadInBackground()?.url == old.url, "nothing was found, so this proves nothing")
        await settle()
        #expect(viewModel.lastRecordingURL == controller.fileURL)
        if stops {
            await viewModel.stopRecording()
            await settle()
            #expect(viewModel.lastRecordingURL == controller.fileURL)
            #expect(viewModel.recordingDrag?.url == controller.fileURL)
            #expect(f.store.saved?.path == controller.fileURL.path)
        }
    }

    // MARK: - A drive that stores local time (BL-186a)

    private nonisolated static let zoneChanges: [(seconds: Int, isZoneChange: Bool)] = [
        (900, true), (-900, true), (1_800, true), (3_600, true), (-19_800, true),
        (93_600, true), (-93_600, true), (94_500, false), (-94_500, false),
        (0, false), (1, false), (3_599, false), (3_601, false), (-901, false), (.min, false), (.max, false),
    ]

    @Test("Only a whole number of quarter-hours, up to 26 hours, is a time zone", arguments: zoneChanges)
    func zoneChange(seconds: Int, isZoneChange: Bool) {
        #expect(SavedFileCheck.isZoneChange(seconds) == isZoneChange)
    }

    @Test("A creation time moved by a time zone is the same file on FAT only, and only if nothing else moved")
    func savedFileRule() throws {
        let url = URL(fileURLWithPath: "/Volumes/Stick/take.wav", isDirectory: false)
        func drag(_ seconds: Int = 1_798_405_344, nanoseconds: Int = 10_000_000, number: ino_t = 4,
                  at url: URL = url, volume: String? = "drive") throws -> RecordingDrag {
            var info = stat()
            info.st_mode = S_IFREG
            info.st_ino = number
            info.st_birthtimespec = timespec(tv_sec: seconds, tv_nsec: nanoseconds)
            info.st_mtimespec.tv_sec = seconds
            return try #require(RecordingDrag(url: url, info: info, volumeID: volume))
        }
        let start = 1_798_405_344
        let saved = try drag()
        for (seconds, isZoneChange) in Self.zoneChanges where seconds.magnitude < 100_000 {
            let found = try drag(start + seconds)
            #expect(found.isSavedFile(saved) == (isZoneChange || seconds == 0))
            #expect(try found.isSavedFile(drag(volume: nil)) == (seconds == 0), "legacy identities require exact time")
            #expect((found == saved) == (seconds == 0), "equality decides deletions, so it stays strict")
        }
        #expect(try !drag(volume: "other").isSavedFile(saved))
        #expect(try !drag(start + 3_600, volume: "other").isSavedFile(saved))
        #expect(try !drag(start + 3_600, volume: nil).isSavedFile(saved))
        let elsewhere = URL(fileURLWithPath: "/Volumes/Stick/other.wav", isDirectory: false)
        #expect(try !drag(start + 3_600, number: 5).isSavedFile(saved))
        #expect(try !drag(start + 3_600, nanoseconds: 20_000_000).isSavedFile(saved))
        #expect(try !drag(start + 3_600, at: elsewhere).isSavedFile(saved))
    }

    @Test("The Mac's own disk does not store local time")
    func systemDiskStoresUTC() {
        #expect(!SavedFileCheck.storesLocalTime("/"))
        #expect(!SavedFileCheck.storesLocalTime("/\(UUID().uuidString)"))
    }
}

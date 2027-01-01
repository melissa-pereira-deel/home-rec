//
//  DiskImageTakeTests.swift
//  HomeRecTests
//
//  A finished take must be recognised on every kind of drive people record
//  to, and another file at its path must not be (BL-192). Everything here
//  runs through the app's own recorder on a real volume. Ejecting that volume
//  must not make the app forget what is on it (BL-186a).
//

import AppKit
import AVFoundation
import Combine
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized, .enabled("hdiutil cannot run here, so no test volume can be mounted") {
    await DiskImage.isAvailable()
})
struct DiskImageTakeTests {

    @Test("A different FAT32 drive cannot inherit a drag or hide a recovery", arguments: [false, true])
    func sameNamedFAT32Drives(sameLength: Bool) async throws {
        try await DiskImage.withVolume(.fat32) { disk in
            try await withDefaults { defaults in
                let store = LastRecordingStore(defaults: defaults)
                let recovered = RecoveredRecordingsStore(defaults: defaults)
                let url = disk.volume.appendingPathComponent("recording_2026-12-25_12-00-00.m4a")
                let date = Date(timeIntervalSince1970: 1_798_200_000)
                let scanner = RecoveryScanner(saveLocation: MockSaveLocationProviding(directory: disk.volume))

                // Even both timestamps moving together can be a different drive.
                func write(_ n: Int, _ time: Date) throws -> RecordingDrag {
                    var data = Data([0, 0, 0, 8]) + Data("moof".utf8)
                    data.append(Data(repeating: UInt8(n), count: sameLength ? 4096 : n * 4096))
                    try data.write(to: url)
                    try FileManager.default.setAttributes([.creationDate: time, .modificationDate: time + 60], ofItemAtPath: url.path)
                    return try #require(RecordingDrag(url: url))
                }

                let first = try write(1, date)
                store.save(url, drag: first)
                let original = try #require(scanner.scan().first)
                let recovery = RecoveryViewModel(scanner: scanner, recoveredStore: recovered)
                await recovery.recover(original)
                try #require(recovery.recordings.isEmpty && recovered.load().count == 1)
                try await disk.swapForNewFAT32()
                let second = try write(2, date.addingTimeInterval(3600))
                let replacement = try #require(scanner.scan().first)
                try #require(first != second)
                try #require((original.byteCount == replacement.byteCount) == sameLength)
                try #require(original.identity.fileNumber == replacement.identity.fileNumber)

                #expect(!second.isSavedFile(first))
                #expect(RecordedFileView.pasteboardItem(for: first) == nil)
                #expect(store.load() == nil)
                #expect(recovered.load().isEmpty)
                recovery.refresh()
                #expect(recovery.recordings.count == 1)
            }
        }
    }

    private struct StartFailure: Error {}

    /// The app from its view model down to the disk. Only the audio is fake.
    @MainActor
    private struct App {
        let viewModel: RecorderViewModel
        let capture = MockAudioCapturing()
        let location: MockSaveLocationProviding

        init(
            savingTo folder: URL, remembering defaults: UserDefaults,
            files: SavedFileCheck = SavedFileCheck(), driveNotifications: NotificationCenter = NotificationCenter()
        ) {
            location = MockSaveLocationProviding(directory: folder)
            let source = MockAudioSourceProviding()
            viewModel = RecorderViewModel(
                controller: RecordingController(
                    captureManager: capture, audioRecorder: AudioRecorder(),
                    saveLocation: location, audioSource: source
                ),
                permissions: MockPermissionProviding(.granted),
                clock: ManualClock(),
                saveLocation: location,
                audioSource: source,
                defaults: defaults,
                driveNotifications: driveNotifications,
                lastRecordingStore: LastRecordingStore(defaults: defaults, files: files)
            )
        }

        func start(_ format: AudioFormat) async throws -> URL {
            viewModel.setFormat(format)
            await viewModel.startRecording()
            try #require(viewModel.state == .recording, "\(viewModel.errorMessage ?? "")")
            return try #require(viewModel.lastRecordingURL)
        }

        func play(buffers: Int = 40) {
            for _ in 0..<buffers {
                capture.simulateAudioBuffer(SampleBufferFixtures.makePCMBuffer(
                    channels: 2, frames: 1_024, interleaved: false
                ) { _, frame in Float(sin(Double(frame) * 0.1)) * 0.25 })
            }
        }

        /// Sound no format can shrink much.
        func playNoise(buffers: Int = 40) {
            for _ in 0..<buffers {
                capture.simulateAudioBuffer(SampleBufferFixtures.makePCMBuffer(
                    channels: 2, frames: 1_024, interleaved: false
                ) { _, _ in Float.random(in: -0.5...0.5) })
            }
        }
    }

    private func withDefaults(_ body: (UserDefaults) async throws -> Void) async throws {
        let name = "DiskImageTakeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    /// One volume per file system, for everything that depends on it: mounting
    /// takes a second or two. The rest of the suite covers APFS, which a
    /// Mac's temporary folder is on.
    @Test("A take is recognised, and nothing else is taken for it, on each kind of drive",
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus])
    func takes(on fileSystem: DiskImage.FileSystem) async throws {
        try await DiskImage.withVolume(fileSystem) { disk in
            try await withDefaults { defaults in
                let app = App(savingTo: disk.volume, remembering: defaults)
                for format in AudioFormat.available {
                    try await replacedWhileRecording(format, in: app, on: disk)
                    try await failedStarts(format, in: app, on: disk)
                }
                try discardsLateBytes(on: disk)
                let recovered = try recoverTake(on: disk)
                RecoveredRecordingsStore(defaults: defaults).save(recovered)
                for format in AudioFormat.available {
                    try await finishedTake(format, in: app, remembering: defaults)
                }

                // The app still remembers the take, and must not keep the drive busy.
                let drag = try #require(app.viewModel.recordingDrag)
                try await disk.eject()
                #expect(!drag.canStartDrag())
                try await disk.attach()
                #expect(drag.canStartDrag(), "not recognised once the drive came back")
                #expect(LastRecordingStore(defaults: defaults).load()?.drag == drag)
                #expect(RecoveredRecordingsStore(defaults: defaults).load() == recovered)

                // Another file at the path, though, is not the take.
                try FileManager.default.moveItem(at: drag.url, to: disk.volume.appendingPathComponent("mine"))
                try Data(repeating: 1, count: 4_096).write(to: drag.url)
                #expect(!drag.canStartDrag())
                #expect(LastRecordingStore(defaults: defaults).load() == nil)
            }
        }
    }

    @Test("The last recording and the recovered list outlast an eject on each kind of drive",
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus])
    func outlastsEject(on fileSystem: DiskImage.FileSystem) async throws {
        try await DiskImage.withVolume(fileSystem) { disk in
            try await withDefaults { defaults in
                let files = checkingMounts(of: disk)
                let drives = NotificationCenter()
                @MainActor func launch() -> App {
                    App(savingTo: disk.volume, remembering: defaults, files: files, driveNotifications: drives)
                }
                let recovered = try recoverTake(on: disk)
                RecoveredRecordingsStore(defaults: defaults, files: files).save(recovered)
                let open = launch()
                let url = try await open.start(.wav)
                open.play()
                await open.viewModel.stopRecording()
                let drag = try #require(open.viewModel.recordingDrag)

                try await disk.eject()
                // Before the app hears of it, so the row is still there to click.
                #expect(open.viewModel.lastRecordingURL == url)
                open.viewModel.revealInFinder()
                #expect(open.viewModel.lastRecordingURL == nil)
                let relaunched = launch()
                #expect(relaunched.viewModel.lastRecordingURL == nil)
                #expect(RecoveredRecordingsStore(defaults: defaults, files: files).load() == recovered)

                try await disk.attach()
                drives.post(name: NSWorkspace.didMountNotification, object: nil)
                for app in [open, relaunched, launch()] {
                    await waitUntil("the row to come back") { app.viewModel.lastRecordingURL != nil }
                    #expect(app.viewModel.lastRecordingURL == url)
                    #expect(app.viewModel.recordingDrag == drag)
                    #expect(app.viewModel.recordingDrag?.canStartDrag() == true)
                }
                #expect(RecoveredRecordingsStore(defaults: defaults, files: files).load() == recovered)

                // With the drive here, a file that has gone is still forgotten.
                try FileManager.default.removeItem(at: url)
                for path in recovered.keys { try FileManager.default.removeItem(atPath: path) }
                #expect(launch().viewModel.lastRecordingURL == nil)
                #expect(LastRecordingStore(defaults: defaults, files: files).saved == nil)
                #expect(RecoveredRecordingsStore(defaults: defaults, files: files).load().isEmpty)
            }
        }
    }

    /// The likeliest accident with a USB drive. Whatever was saved is on the
    /// drive; what must survive on the Mac is the app: one message, the file let
    /// go of, and a next take that records.
    @Test("Pulling the drive out during a take ends it with one message, and the next take records",
          .timeLimit(.minutes(3)),
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus], AudioFormat.available)
    func pulledOutDuringTake(fileSystem: DiskImage.FileSystem, format: AudioFormat) async throws {
        try await DiskImage.withVolume(fileSystem) { disk in
            try await withDefaults { defaults in
                // Told where drives mount, so this is a drive that is away, not a lost file.
                let app = App(savingTo: disk.volume, remembering: defaults, files: checkingMounts(of: disk))
                var messages: [String] = []
                let subscription = app.viewModel.$errorMessage.sink { if let message = $0 { messages.append(message) } }
                defer { subscription.cancel() }

                let url = try await app.start(format)
                // Several seconds, so the M4A writer has saved part of the take.
                for _ in 0..<10 {
                    app.play()
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(isOpen(url), "not seen open, so nothing was interrupted")
                try await disk.pullOut()

                // The sound goes on until the app says it can't save it.
                await waitUntil("the app to notice the drive has gone", timeout: .seconds(30)) {
                    if app.viewModel.state == .recording { app.play(buffers: 5) }
                    return app.viewModel.state != .recording
                }
                await waitUntil("the file to be let go of", timeout: .seconds(30)) {
                    app.viewModel.allowsProcessTermination
                }
                // Required, because starting again waits for this and would hang.
                try #require(app.viewModel.allowsProcessTermination, "the take never finished closing")
                #expect(messages == [RecorderError.driveDisconnected("").message])

                // To the Mac's own disk while the drive is away, then to the drive.
                let elsewhere = FileManager.default.temporaryDirectory
                    .appendingPathComponent("PulledOut-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: elsewhere) }
                app.location.resolvedDirectory = elsewhere
                try await finishedTake(format, in: app, remembering: defaults)
                try await disk.attach()
                app.location.resolvedDirectory = disk.volume
                try await finishedTake(format, in: app, remembering: defaults)

                // Stop, pressed before the app has noticed: only the close can tell.
                messages = []
                _ = try await app.start(format)
                app.play()
                try await disk.pullOut()
                let stop = Task { await app.viewModel.stopRecording() }
                await waitUntil("Stop to end", timeout: .seconds(30)) { app.viewModel.allowsProcessTermination }
                try #require(app.viewModel.allowsProcessTermination, "Stop never ended")
                await stop.value
                #expect(messages == [RecorderError.driveDisconnected("").message], "after Stop")
            }
        }
    }

    @Test("On each kind of drive, a take with no sound goes, and nothing else goes with it",
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus])
    func emptyTakes(on fileSystem: DiskImage.FileSystem) async throws {
        try await DiskImage.withVolume(fileSystem) { disk in
            try await withDefaults { defaults in
                let app = App(savingTo: disk.volume, remembering: defaults)
                try await finishedTake(.wav, in: app, remembering: defaults)
                let earlier = try #require(app.viewModel.recordingDrag)
                let before = try contents(of: disk)
                @MainActor func expectEarlier(_ format: AudioFormat) {
                    #expect(app.viewModel.errorMessage == RecorderError.noAudioCaptured.message)
                    #expect(app.viewModel.recordingDrag == earlier, "\(format)")
                    #expect(earlier.canStartDrag(), "\(format)")
                    #expect(LastRecordingStore(defaults: defaults).load()?.drag == earlier, "\(format)")
                }

                for format in AudioFormat.available {
                    _ = try await app.start(format)
                    try #require(try contents(of: disk).count == before.count + 1)
                    await app.viewModel.stopRecording()
                    #expect(try contents(of: disk) == before, "\(format): the empty file stayed")
                    expectEarlier(format)

                    // Another file at its path, made at once: on FAT32 it can
                    // have the same creation time. Empty too, or with something.
                    for other in [Data(), Data("somebody else's".utf8)] {
                        for isRenamed in [true, false] {
                            let url = try await app.start(format)
                            let renamed = disk.volume.appendingPathComponent("renamed.\(format)")
                            if isRenamed {
                                try FileManager.default.moveItem(at: url, to: renamed)
                            } else {
                                try FileManager.default.removeItem(at: url)
                            }
                            try other.write(to: url)
                            await app.viewModel.stopRecording()
                            #expect(try Data(contentsOf: url) == other, "\(format): removed another file")
                            #expect(FileManager.default.fileExists(atPath: renamed.path) == isRenamed)
                            expectEarlier(format)
                            try FileManager.default.removeItem(at: url)
                            if isRenamed { try FileManager.default.removeItem(at: renamed) }
                        }
                    }
                }
                // Nothing of those takes may keep the drive in use.
                try await disk.eject()
            }
        }
    }

    @Test("Stop after the drive was pulled out of a take with no sound removes nothing, and the earlier one comes back",
          .timeLimit(.minutes(3)),
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus], AudioFormat.available)
    func pulledOutOfEmptyTake(fileSystem: DiskImage.FileSystem, format: AudioFormat) async throws {
        try await DiskImage.withVolume(fileSystem) { disk in
            try await withDefaults { defaults in
                let drives = NotificationCenter()
                let app = App(
                    savingTo: disk.volume, remembering: defaults,
                    files: checkingMounts(of: disk), driveNotifications: drives
                )
                let earlier = try await app.start(.wav)
                app.play()
                await app.viewModel.stopRecording()
                let drag = try #require(app.viewModel.recordingDrag)

                let url = try await app.start(format)
                try await disk.pullOut()
                // On the Mac's own disk now, at the path the take had.
                let other = Data("somebody else's".utf8)
                try other.write(to: url)
                let stop = Task { await app.viewModel.stopRecording() }
                await waitUntil("Stop to end", timeout: .seconds(30)) { app.viewModel.allowsProcessTermination }
                try #require(app.viewModel.allowsProcessTermination, "Stop never ended")
                await stop.value

                #expect(app.viewModel.errorMessage == RecorderError.noAudioCaptured.message)
                #expect(try Data(contentsOf: url) == other)
                #expect(app.viewModel.lastRecordingURL == nil, "its drive is away")
                #expect(LastRecordingStore(defaults: defaults).saved?.path == earlier.path)

                try FileManager.default.removeItem(at: url)
                try await disk.attach()
                drives.post(name: NSWorkspace.didMountNotification, object: nil)
                await waitUntil("the row to come back") { app.viewModel.lastRecordingURL != nil }
                #expect(app.viewModel.recordingDrag == drag)
                #expect(app.viewModel.recordingDrag?.canStartDrag() == true)
            }
        }
    }

    /// Small USB sticks fill up. The part of the take that fitted must play once
    /// there is room again, through Recover Recordings if it is offered there.
    @Test("A drive that fills up during a take ends it with one message, and what fitted plays",
          .timeLimit(.minutes(3)),
          arguments: [DiskImage.FileSystem.exFAT, .fat32, .hfsPlus, .apfs], AudioFormat.available)
    func fillsUpDuringTake(fileSystem: DiskImage.FileSystem, format: AudioFormat) async throws {
        try await DiskImage.withVolume(fileSystem, megabytes: 160) { disk in
            try await withDefaults { defaults in
                let app = App(savingTo: disk.volume, remembering: defaults)
                var messages: [String] = []
                let subscription = app.viewModel.$errorMessage.sink { if let message = $0 { messages.append(message) } }
                defer { subscription.cancel() }

                let url = try await app.start(format)
                for _ in 0..<10 {
                    app.playNoise()
                    try await Task.sleep(for: .milliseconds(50))
                }
                let filler = try disk.fill()
                await waitUntil("the app to notice the drive is full", timeout: .seconds(30)) {
                    if app.viewModel.state == .recording { app.playNoise(buffers: 5) }
                    return app.viewModel.state != .recording
                }
                await waitUntil("the file to be let go of", timeout: .seconds(30)) {
                    app.viewModel.allowsProcessTermination
                }
                try #require(app.viewModel.allowsProcessTermination, "the take never finished closing")
                #expect(messages.count == 1 && couldNotSave.contains(messages[0]), "\(messages)")
                #expect(!isOpen(url))

                let recovery = RecoveryViewModel(
                    scanner: RecoveryScanner(saveLocation: MockSaveLocationProviding(directory: disk.volume)),
                    recoveredStore: RecoveredRecordingsStore(defaults: defaults)
                )
                recovery.refresh()
                if format == .flac {
                    // Its repair needs room for one copy, and leaves what a new
                    // recording needs: refused, harmlessly, on the full drive, and
                    // done with that much free and half a copy to spare.
                    let take = try #require(recovery.recordings.first { $0.url.lastPathComponent == url.lastPathComponent })
                    let before = try Data(contentsOf: url)
                    await recovery.recover(take)
                    #expect(recovery.errorMessage?.contains("free disk space") == true, "\(recovery.errorMessage ?? "no message")")
                    #expect(try Data(contentsOf: url) == before)
                    #expect(try FileManager.default.contentsOfDirectory(atPath: disk.volume.path)
                        .allSatisfy { !$0.hasPrefix(".homerec-repair-") })
                    recovery.errorMessage = nil

                    // A full APFS drive can't even shorten a file, only delete one.
                    if fileSystem != .apfs {
                        let handle = try FileHandle(forWritingTo: filler)
                        try handle.truncate(atOffset: handle.seekToEnd() - UInt64(before.count * 3 / 2) - UInt64(DiskSpace.minimumBytesToRecord))
                        try handle.synchronize()
                        try handle.close()
                        await recovery.recover(take)
                        #expect(recovery.errorMessage == nil)
                    }
                }
                try FileManager.default.removeItem(at: filler)
                recovery.refresh()
                let offered = recovery.recordings.first { $0.url.lastPathComponent == url.lastPathComponent }
                if let offered { await recovery.recover(offered) }
                let audio = try AVAudioFile(forReading: url)
                let seconds = Double(audio.length) / audio.fileFormat.sampleRate
                #expect(seconds > 6, "only \(seconds) s of the 8.5 s recorded before the drive filled up")

                try await finishedTake(format, in: app, remembering: defaults)
            }
        }
    }

    /// FAT32 stores local time, so a trip or a clock change moves every time on
    /// it. Only the mount helper is told another zone; this process and the
    /// Mac keep theirs.
    @Test("Recordings on a FAT32 drive are recognised in another time zone")
    func otherTimeZone() async throws {
        try await DiskImage.withVolume(.fat32) { disk in
            try await withDefaults { defaults in
                let files = checkingMounts(of: disk)
                let store = LastRecordingStore(defaults: defaults, files: files)
                let recoveredStore = RecoveredRecordingsStore(defaults: defaults, files: files)
                let recovered = try recoverTake(on: disk)
                recoveredStore.save(recovered)
                // Repairing an M4A leaves it as it was, so only the list hides it.
                let interrupted = disk.volume.appendingPathComponent("recording_interrupted.m4a")
                try (Data([0, 0, 0, 8]) + Data("moof".utf8)).write(to: interrupted)
                let scanner = RecoveryScanner(saveLocation: MockSaveLocationProviding(directory: disk.volume))
                let recovery = RecoveryViewModel(scanner: scanner, recoveredStore: recoveredStore)
                recovery.refresh()
                await recovery.recover(try #require(recovery.recordings.first { $0.url.lastPathComponent == interrupted.lastPathComponent }))
                #expect(recovery.recordings.isEmpty)

                let app = App(savingTo: disk.volume, remembering: defaults, files: files)
                let url = try await app.start(.wav)
                app.play()
                await app.viewModel.stopRecording()
                let original = try #require(app.viewModel.recordingDrag)

                // The second is measured from the same saved identity.
                for zone in ["Asia/Kathmandu", "Pacific/Pago_Pago"] {
                    try await remount(disk, inZone: zone)
                    let now = try #require(RecordingDrag(url: url))
                    try #require(now != original, "\(zone): the time did not move, so this proves nothing")

                    let restored = try #require(store.load(), "\(zone): forgotten")
                    let drag = try #require(restored.drag, "\(zone): the row lost its drag")
                    #expect(drag.canStartDrag())
                    #expect(RecordedFileView.pasteboardItem(for: drag) != nil)
                    #expect(files.find(original) == .here, "\(zone): Show in Finder would take the row away")
                    #expect(recoveredStore.load().count == 2)
                    let relaunched = RecoveryViewModel(scanner: scanner, recoveredStore: recoveredStore)
                    for viewModel in [recovery, relaunched] {
                        viewModel.refresh()
                        #expect(viewModel.recordings.isEmpty, "\(zone): offered a recovered recording again")
                    }

                    // Cleaning up asks for the very same file, to the second.
                    for identity in [original, drag] { identity.discardUnfinishedFile() }
                    #expect(FileManager.default.fileExists(atPath: url.path))
                }
                try FileManager.default.removeItem(at: url)
                #expect(store.load() == nil)
                #expect(store.saved == nil)
            }
        }
    }

    private func remount(_ disk: DiskImage, inZone zone: String) async throws {
        var volume = statfs()
        try #require(statfs(disk.volume.path, &volume) == 0)
        let device = withUnsafeBytes(of: volume.f_mntfromname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        try #require(device.hasPrefix("/dev/disk"))
        // The system looks into a new volume by itself for a moment.
        for attempt in 1...5 {
            if try await run("/sbin/umount", disk.volume.path) == 0 { break }
            try #require(attempt < 5, "the volume stayed busy")
            try await Task.sleep(for: .seconds(1))
        }
        try #require(await run("/sbin/mount_msdos", device, disk.volume.path, zone: zone) == 0)
    }

    private func run(_ tool: String, _ arguments: String..., zone: String? = nil) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if let zone {
            process.environment = ProcessInfo.processInfo.environment.merging(["TZ": zone]) { $1 }
        }
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }

    /// The app's own rule and the system's own list of drives, for a volume
    /// that is mounted in a test's folder rather than in `/Volumes`.
    /// The two messages that say a take could not be saved whole.
    private var couldNotSave: [String?] {
        [RecorderError.writeFailed("").message, RecorderError.stopFailed("").message]
    }

    private func checkingMounts(of disk: DiskImage) -> SavedFileCheck {
        let volumes = disk.volume.deletingLastPathComponent().path
        return SavedFileCheck { path in
            SavedFileCheck.isOnUnpluggedDrive(path, volumes: volumes) {
                // The temporary folder is behind a link, which the list doesn't show.
                Set(SavedFileCheck.mountPoints().map {
                    $0.hasPrefix("/private/var/") ? String($0.dropFirst("/private".count)) : $0
                })
            }
        }
    }

    private func finishedTake(_ format: AudioFormat, in app: App, remembering defaults: UserDefaults) async throws {
        let url = try await app.start(format)
        // Other tests run at the same time, and recordings made in the same
        // second have the same name.
        let namesake = try OpenFile(named: url.lastPathComponent)
        defer { namesake.remove() }
        app.play()
        #expect(isOpen(url), "\(format): not seen open, so the check below proves nothing")
        await app.viewModel.stopRecording()
        #expect(app.viewModel.state == .idle)
        #expect(app.viewModel.lastRecordingURL == url, "\(format): the row went away")
        guard let drag = app.viewModel.recordingDrag else {
            Issue.record("\(format): nothing to drag")
            return
        }
        #expect(!isOpen(url), "\(format): still open, so the drive cannot be ejected")
        #expect(RecordedFileView.pasteboardItem(for: drag) != nil, "\(format): the drag was refused")
        #expect(await RecordingDetails.read(url, matching: drag) != nil, "\(format): no tooltip")
        #expect(LastRecordingStore(defaults: defaults).load()?.drag == drag, "\(format): forgotten")
    }

    /// The take is renamed while recording, and an unrelated file put in its place.
    private func replacedWhileRecording(_ format: AudioFormat, in app: App, on disk: DiskImage) async throws {
        let other = Data("somebody else's".utf8)
        let url = try await app.start(format)
        app.play()
        try FileManager.default.moveItem(at: url, to: disk.volume.appendingPathComponent("renamed.\(format)"))
        try other.write(to: url)
        await app.viewModel.stopRecording()
        #expect(app.viewModel.lastRecordingURL == nil, "\(format): offered another file")
        #expect(app.viewModel.recordingDrag == nil)
        #expect(try Data(contentsOf: url) == other)
    }

    private func failedStarts(_ format: AudioFormat, in app: App, on disk: DiskImage) async throws {
        let files = FileManager.default
        app.capture.startCaptureError = StartFailure()
        defer {
            app.capture.startCaptureError = nil
            app.capture.onStartCapture = nil
        }
        let before = try contents(of: disk)
        app.viewModel.setFormat(format)
        await app.viewModel.startRecording()
        #expect(try contents(of: disk) == before, "\(format): a failed start left its file")

        // The same failure, with the path taken over first. Made at once, so
        // on FAT32 both files carry the same creation time.
        for other in [Data(), Data("somebody else's".utf8)] {
            var taken: URL?
            app.capture.onStartCapture = {
                guard let name = try? contents(of: disk).subtracting(before).first else { return }
                let path = disk.volume.appendingPathComponent(name)
                try? files.removeItem(at: path)
                if files.createFile(atPath: path.path, contents: other) { taken = path }
            }
            await app.viewModel.startRecording()
            let path = try #require(taken, "\(format): the path was never taken over")
            #expect(try Data(contentsOf: path) == other, "\(format): deleted another file")
            try files.removeItem(at: path)
        }
    }

    /// A start that fails before any byte lands must still know its file if the
    /// first bytes, and with them a new file number, arrive afterwards.
    private func discardsLateBytes(on disk: DiskImage) throws {
        let url = disk.volume.appendingPathComponent("late.m4a")
        let handle = try WAVWriter.createOutput(url)
        let drag = try #require(RecordingDrag(createdAt: url))
        drag.fileDidClose()
        try handle.write(contentsOf: Data("late".utf8))
        try handle.close()
        drag.discardUnfinishedFile()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// Recovers what a crash leaves: a WAV whose header was never completed.
    private func recoverTake(on disk: DiskImage) throws -> [String: FileIdentity] {
        let live = disk.volume.appendingPathComponent("live.wav")
        let crashed = disk.volume.appendingPathComponent("recording_crashed.wav")
        let writer = WAVWriter()
        try writer.createFile(at: live, sampleRate: 48_000, channels: 2)
        try writer.writeBuffer(SampleBufferFixtures.makePCMBuffer(
            channels: 2, frames: 1_024, interleaved: false
        ) { _, _ in 0.25 })
        try FileManager.default.copyItem(at: live, to: crashed)
        try writer.finalize()

        let scanner = RecoveryScanner(saveLocation: MockSaveLocationProviding(directory: disk.volume))
        let found = try #require(scanner.scan(excluding: nil).first { $0.displayName == crashed.lastPathComponent })
        let repaired = try WAVWriter.repair(at: crashed, expectedIdentity: found.identity)
        return [crashed.path: try #require(repaired, "the repaired file was not recognised")]
    }

    /// A file this process has open, in a folder of its own.
    private struct OpenFile {
        private let folder: URL
        private let handle: FileHandle

        init(named name: String) throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("OpenFile-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name)
            try Data().write(to: url)
            handle = try FileHandle(forReadingFrom: url)
        }

        func remove() {
            try? handle.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Whether this process still has the file open.
    private func isOpen(_ url: URL) -> Bool {
        // The temporary folder is behind a link, which descriptors don't show.
        guard let resolved = realpath(url.path, nil) else { return false }
        defer { free(resolved) }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return (0..<getdtablesize()).contains { descriptor in
            fcntl(descriptor, F_GETPATH, &path) == 0 && strcmp(path, resolved) == 0
        }
    }

    private func contents(of disk: DiskImage) throws -> Set<String> {
        // macOS adds its own hidden files, such as .fseventsd, when it likes.
        Set(try FileManager.default.contentsOfDirectory(atPath: disk.volume.path).filter { !$0.hasPrefix(".") })
    }
}

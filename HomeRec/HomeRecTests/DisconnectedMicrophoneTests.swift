//
//  DisconnectedMicrophoneTests.swift
//  HomeRecTests
//
//  BL-152: a microphone that was chosen and then unplugged keeps its name.
//
//  The older menu tests hand-fed `selectedMicName`, a value the real context
//  builder never produced for a missing device, so they passed while every
//  unplugged interface read "Microphone (not connected)". These build the
//  context through `MenuBarController.context(for:…)`, on the real
//  `AudioSourceManager`, with only the device list faked.
//

import Testing
import AVFoundation
import Combine
import Foundation
@testable import HomeRec

@MainActor
struct DisconnectedMicrophoneTests {

    private let scarlett = InputDeviceInfo(uid: "USB:Scarlett", name: "Scarlett 2i2 USB")
    private let builtIn = InputDeviceInfo(uid: "BuiltInMic", name: "MacBook Pro Microphone")

    /// A real suite of its own per test, removed afterwards.
    private func withDefaults(_ body: (UserDefaults) async throws -> Void) async rethrows {
        let name = "disconnected-mic-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    /// The microphone submenu as the app would build it now.
    private func submenu(_ source: AudioSourceManager, _ defaults: UserDefaults) throws -> OverflowSubmenu {
        let viewModel = RecorderViewModel(
            controller: MockRecordingControlling(), permissions: MockPermissionProviding(.granted),
            clock: ManualClock(), saveLocation: MockSaveLocationProviding(directory: URL(filePath: "/tmp")), audioSource: source,
            installLocation: MockInstallLocationProviding(), defaults: defaults,
            installNoticePresenter: {}, notificationCenter: NotificationCenter()
        )
        let context = MenuBarController.context(for: viewModel, apps: nil, updaterIsUsable: true, stems: nil)
        return try #require(OverflowMenu.captureSourceEntries(context).compactMap { entry in
            if case .submenu(let submenu) = entry, submenu.id == "sourceMicrophone" { return submenu }
            return nil
        }.first)
    }

    private func missingRow(_ submenu: OverflowSubmenu) -> OverflowAction? {
        submenu.entries.compactMap { entry in
            if case .action(let row) = entry, row.id == "sourceMicNotAvailable" { return row }
            return nil
        }.first
    }

    @Test("Unplugging the chosen microphone keeps its name in the menu")
    func unpluggedKeepsItsName() async throws {
        try await withDefaults { defaults in
            let devices = StubInputDevices([builtIn, scarlett])
            let source = AudioSourceManager(defaults: defaults, deviceEnumerator: devices)
            source.setSelectedSource(.mic(deviceUID: scarlett.uid))
            let connected = try submenu(source, defaults)
            #expect(connected.title == "Scarlett 2i2 USB")
            #expect(missingRow(connected) == nil)

            devices.devices = [builtIn]
            let unplugged = try submenu(source, defaults)
            let row = try #require(missingRow(unplugged))
            #expect(row.title == "Scarlett 2i2 USB (not connected)")
            #expect(row.isChecked)
            #expect(!row.isEnabled)
            // The root row reads as it did when connected.
            #expect(unplugged.title == "Scarlett 2i2 USB")

            devices.devices = [builtIn, scarlett]
            let reconnected = try submenu(source, defaults)
            #expect(missingRow(reconnected) == nil)
        }
    }

    @Test("The name survives a relaunch with the microphone still unplugged")
    func nameSurvivesRelaunch() async throws {
        try await withDefaults { defaults in
            let before = AudioSourceManager(defaults: defaults, deviceEnumerator: StubInputDevices([scarlett]))
            before.setSelectedSource(.mic(deviceUID: scarlett.uid))
            _ = before.availableInputDevices()

            let after = AudioSourceManager(defaults: defaults, deviceEnumerator: StubInputDevices([]))
            let menu = try submenu(after, defaults)
            #expect(missingRow(menu)?.title == "Scarlett 2i2 USB (not connected)")
        }
    }

    @Test("A microphone this copy never saw is called Microphone, not a raw identifier")
    func neverSeenFallsBack() async throws {
        try await withDefaults { defaults in
            let source = AudioSourceManager(defaults: defaults, deviceEnumerator: StubInputDevices([builtIn]))
            source.setSelectedSource(.mic(deviceUID: "USB:Unknown"))
            let menu = try submenu(source, defaults)
            #expect(missingRow(menu)?.title == "Microphone (not connected)")
            #expect(source.inputDeviceStatus(forUID: "USB:Unknown")
                == InputDeviceStatus(name: nil, isConnected: false))
        }
    }

    @Test("The device status follows the plug, and a renamed device takes its new name")
    func statusFollowsThePlug() async {
        await withDefaults { defaults in
            let devices = StubInputDevices([scarlett])
            let source = AudioSourceManager(defaults: defaults, deviceEnumerator: devices)
            #expect(source.inputDeviceStatus(forUID: scarlett.uid)
                == InputDeviceStatus(name: "Scarlett 2i2 USB", isConnected: true))

            devices.devices = []
            #expect(source.inputDeviceStatus(forUID: scarlett.uid)
                == InputDeviceStatus(name: "Scarlett 2i2 USB", isConnected: false))

            devices.devices = [InputDeviceInfo(uid: scarlett.uid, name: "Vocals")]
            _ = source.availableInputDevices()
            devices.devices = []
            #expect(source.inputDeviceStatus(forUID: scarlett.uid)
                == InputDeviceStatus(name: "Vocals", isConnected: false))
        }
    }

    /// Remembering a name must stay cosmetic: it can't make a missing device
    /// look recordable, or move the selection to one that is there.
    @Test("A remembered name changes neither the selection nor the refusal to record")
    func rememberingDoesNotChangeRecording() async {
        await withDefaults { defaults in
            let devices = StubInputDevices([builtIn, scarlett])
            let source = AudioSourceManager(defaults: defaults, deviceEnumerator: devices)
            source.setSelectedSource(.mic(deviceUID: scarlett.uid))
            await #expect(throws: Never.self) { try await source.validate(.mic(deviceUID: scarlett.uid)) }

            devices.devices = [builtIn]
            #expect(source.inputDeviceStatus(forUID: scarlett.uid).name == "Scarlett 2i2 USB")
            await #expect(throws: AudioSourceError.micNotAvailable(scarlett.uid)) {
                try await source.validate(.mic(deviceUID: scarlett.uid))
            }
            #expect(source.selectedSource == .mic(deviceUID: scarlett.uid))
        }
    }

    @Test("Listing the same devices again writes nothing")
    func unchangedListDoesNotWrite() async {
        await withDefaults { defaults in
            let source = AudioSourceManager(defaults: defaults, deviceEnumerator: StubInputDevices([scarlett]))
            _ = source.availableInputDevices()
            // Taken away behind the manager's back: a second write would restore it.
            defaults.removeObject(forKey: "knownInputDeviceNames")
            _ = source.availableInputDevices()
            #expect(defaults.dictionary(forKey: "knownInputDeviceNames") == nil)
        }
    }
}

/// A device list the test plugs and unplugs. The real enumerator would report
/// whatever is attached to the machine running the suite.
@MainActor
private final class StubInputDevices: InputDeviceEnumerating {
    var devices: [InputDeviceInfo]
    init(_ devices: [InputDeviceInfo]) { self.devices = devices }
    func availableInputDevices() -> [InputDeviceInfo] { devices }
}

extension DisconnectedMicrophoneTests {
    @Test func statusFollowsDeviceNotifications() async {
        await withDefaults { defaults in
            let devices = StubInputDevices([scarlett])
            let source = AudioSourceManager(defaults: defaults, deviceEnumerator: devices)
            source.setSelectedSource(.mic(deviceUID: scarlett.uid))
            let center = NotificationCenter()
            let model = RecorderViewModel(
                controller: MockRecordingControlling(), permissions: MockPermissionProviding(.granted),
                clock: ManualClock(), saveLocation: MockSaveLocationProviding(directory: URL(filePath: "/tmp")),
                audioSource: source, installLocation: MockInstallLocationProviding(), defaults: defaults,
                installNoticePresenter: {}, notificationCenter: center
            )
            #expect(model.statusText == "Ready to record Scarlett 2i2 USB")
            var changes = 0
            let subscription = model.objectWillChange.sink { changes += 1 }
            defer { subscription.cancel() }
            devices.devices = []
            center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
            await waitUntil("the disconnect to redraw the status") { changes == 1 }
            #expect(model.statusText == "Scarlett 2i2 USB isn’t connected")
            devices.devices = [scarlett]
            center.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
            await waitUntil("the reconnect to redraw the status") { changes == 2 }
            #expect(model.statusText == "Ready to record Scarlett 2i2 USB")
        }
    }
}

//
//  StemsLimitsTests.swift
//  HomeRecTests
//
//  BL-189o: the least memory and the oldest macOS that Stems works on. Either can
//  be raised in one place, and a Mac below it shows nothing of Stems, also when
//  someone there already uses it. Only the support report says why.
//
//  A test can't raise a constant, so the Macs here are just below today's limits,
//  which is where a raised one leaves a Mac that was above it.
//

import Foundation
import Testing
@testable import HomeRec

nonisolated extension HardwareFacts {
    /// A Mac with a macOS that is recent enough: what most tests are about.
    init(isArm64Process: Bool, isTranslated: Bool, physicalMemoryBytes: UInt64, hasGPUComputeDevice: Bool) {
        self.init(isArm64Process: isArm64Process, isTranslated: isTranslated, physicalMemoryBytes: physicalMemoryBytes,
                  hasGPUComputeDevice: hasGPUComputeDevice, macOSMajorVersion: 26)
    }
}

@MainActor
struct StemsLimitsTests {
    private typealias Limits = CapabilityProbe.Thresholds

    // MARK: - The limits

    @Test("Today Stems needs 8 GB, and no newer macOS than Home Rec itself does")
    func todaysLimits() throws {
        #expect(Limits.minimumMemoryBytes == 8 << 30)
        let needed = try #require(Bundle.main.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String)
        let major = try #require(needed.split(separator: ".").first.flatMap { Int($0) })
        #expect(Limits.minimumMacOSMajorVersion == major)
    }

    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        var arm64 = true
        var memory: UInt64 = 16 << 30
        var gpu = true
        let macOS: Int
        let expected: StemsCapability
        var testDescription: String { name }
    }

    nonisolated static let rows: [Row] = [
        Row(name: "the oldest macOS that will do", macOS: 15, expected: .supported(.standard)),
        Row(name: "the same with 8 GB", memory: 8 << 30, macOS: 15, expected: .supported(.constrained)),
        Row(name: "a later macOS", macOS: 27, expected: .supported(.standard)),
        Row(name: "one macOS too old", macOS: 14, expected: .unsupported(.macOSTooOld)),
        // What an update of macOS would not change is the reason to give.
        Row(name: "too little memory as well", memory: 8 << 30 - 1, macOS: 14, expected: .unsupported(.belowMinimumMemory)),
        Row(name: "no GPU as well", gpu: false, macOS: 14, expected: .unsupported(.noGPU)),
        Row(name: "Intel as well", arm64: false, macOS: 14, expected: .unsupported(.intel)),
    ]

    @Test("The macOS limit, on both sides, and after every reason that an update of macOS can't change", arguments: rows)
    func macOSLimit(_ row: Row) {
        let facts = HardwareFacts(isArm64Process: row.arm64, isTranslated: false, physicalMemoryBytes: row.memory,
                                  hasGPUComputeDevice: row.gpu, macOSMajorVersion: row.macOS)
        #expect(CapabilityProbe.capability(for: facts) == row.expected)
    }

    @Test("The version is the one of the macOS that is running")
    func liveVersion() {
        #expect(LiveHardwareFacts.read().macOSMajorVersion == ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    }

    // MARK: - A Mac that a raised limit leaves out

    enum Limit: CaseIterable, Sendable {
        case memory, macOS

        var macBelowIt: HardwareFacts {
            HardwareFacts(isArm64Process: true, isTranslated: false,
                          physicalMemoryBytes: self == .memory ? CapabilityProbe.Thresholds.minimumMemoryBytes - 1 : 16 << 30,
                          hasGPUComputeDevice: true,
                          macOSMajorVersion: CapabilityProbe.Thresholds.minimumMacOSMajorVersion - (self == .macOS ? 1 : 0))
        }

        var reason: String {
            switch self {
            case .memory: "Capability: unsupported (below minimum memory)"
            case .macOS: "Capability: unsupported (macos too old)"
            }
        }
    }

    /// The Mac has Stems on, a model installed and a recording waiting from the
    /// launch before, as after an update that raised the limit.
    @Test("Below a limit nothing of Stems shows, also with it on, a model and a recording that waits, and the report says why",
          .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"),
          arguments: Limit.allCases)
    func nothingBelowALimit(_ limit: Limit) async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try await rig.launch(installing: "gains")
        // Not before there is a model: the app takes back an On without one.
        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        rig.components.stemsPreferenceDidChange()
        #expect(rig.components.status.settings.isOn == true)
        #expect(OverflowMenu.actions(menu(rig, rig.components.status)).contains { $0.id.hasPrefix("stems") },
                "above the limit there is something to hide")
        let waiting = try await rig.recordTake()
        await rig.startNextLaunch()
        let queueFile = try Data(contentsOf: rig.queueFile)
        #expect(try rig.readQueueFile().jobs.map(\.takePath) == [waiting.path])
        rig.defaults.removeObject(forKey: StemsFeature.devArchivePathDefaultsKey)
        rig.defaults.removeObject(forKey: StemsFeature.devArchiveSHA256DefaultsKey)
        #expect(rig.defaults.bool(forKey: StemsFeature.enabledPreferenceKey))
        rig.offer = DownloadHarness()
        let installed = rig.names(in: rig.modelsFolder)

        rig.hardware = limit.macBelowIt
        rig.compose()
        rig.delegate.connectStems(to: rig.recorder)
        await waitUntil("the answer") { rig.components.capability != nil }
        await settle()

        let status = rig.components.status
        #expect(status.settings == .hidden)
        #expect(status.recording == .nothing)
        expectNoRow(rig, status)
        rig.controller.fileURL = try await rig.writeTake(seconds: 2)
        await rig.recorder.startRecording()
        #expect(rig.recorder.state == .recording)
        expectNoRow(rig, status)
        await rig.recorder.stopRecording()
        #expect(status.recording == .nothing)

        for click in StemsMenuClick.allCases {
            status.menuRowChosen(click) { Issue.record("the window was to be shown") }
        }
        #expect(rig.offer?.server.requests.isEmpty == true)
        #expect(rig.announced.isEmpty)
        #expect(rig.clock.sleeperCount == 0, "a delay began, after which something would start")
        #expect(rig.runner.attemptsStarted == 0)
        #expect(rig.stemsFolders.isEmpty)

        let snapshot = try #require(rig.diagnostics?())
        #expect(StemsDiagnostics.lines(for: snapshot).contains(limit.reason))
        // Left alone, for a limit that is lowered again, or a macOS that is updated.
        #expect(rig.names(in: rig.modelsFolder) == installed)
        #expect(try Data(contentsOf: rig.queueFile) == queueFile)
        #expect(rig.defaults.bool(forKey: StemsFeature.enabledPreferenceKey))
    }

    @Test("A recording that waited on a Mac below a limit is split once the Mac is above it",
          .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"),
          arguments: Limit.allCases)
    func aboveTheLimitAgain(_ limit: Limit) async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try await rig.launch(installing: "gains")
        let waiting = try await rig.recordTake()
        await rig.startNextLaunch()

        let enough = rig.hardware
        rig.hardware = limit.macBelowIt
        rig.compose()
        rig.delegate.connectStems(to: rig.recorder)
        await waitUntil("the answer") { rig.components.capability != nil }
        await settle()
        #expect(rig.clock.sleeperCount == 0, "a delay began, after which something would start")
        await rig.startNextLaunch()

        rig.hardware = enough
        await rig.launch()
        await waitUntil("the model to be ready", timeout: ModelInstallRig.coreMLTimeout) { rig.models.isModelReady }
        await rig.passLaunchDelay()
        await rig.waitForOutcome(.done)
        #expect(rig.queue.status(for: waiting) == .done(folder: rig.stemsFolder(of: waiting)))
    }

    private func menu(_ rig: StemsAppRig, _ stems: StemsStatusModel?) -> OverflowContext {
        MenuBarController.context(for: rig.recorder, apps: nil, updaterIsUsable: true, stems: stems)
    }

    private func expectNoRow(_ rig: StemsAppRig, _ status: StemsStatusModel, sourceLocation: SourceLocation = #_sourceLocation) {
        let entries = MenuOutline.everything(OverflowMenu.entries(menu(rig, status)))
        let without = MenuOutline.everything(OverflowMenu.entries(menu(rig, nil)))
        #expect(entries == without, sourceLocation: sourceLocation)
        #expect(!OverflowMenu.actions(menu(rig, status)).contains { $0.id.hasPrefix("stems") }, sourceLocation: sourceLocation)
    }
}

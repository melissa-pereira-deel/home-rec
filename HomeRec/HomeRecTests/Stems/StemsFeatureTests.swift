//
//  StemsFeatureTests.swift
//  HomeRecTests
//
//  The stems feature ships dark: one compile-time constant decides whether it
//  exists for users, and with it off nothing stems-related may be built, read
//  or created at launch. These tests pin both halves: the constant itself, and
//  the composition factory's "off means inert" contract.
//
//  The Debug-only developer switch is tested through the pure decision
//  function, never through `UserDefaults.standard`, so the suite neither
//  depends on nor pollutes the host's real defaults.
//

import CoreML
import Testing
import Foundation
@testable import HomeRec

@MainActor
struct StemsFeatureTests {

    // MARK: - The shipping constant

    /// Tripwire. Flipping `isShipping` is a release decision that must arrive
    /// together with the README, NOTICE, Credits and CHANGELOG changes in one
    /// commit; this test makes that commit edit a test on purpose.
    @Test("isShipping is false until the flip commit; change this test only in that commit")
    func isShippingIsFalseUntilTheFlipCommit() {
        #expect(StemsFeature.isShipping == false)
    }

    // MARK: - The enable decision

    @Test("Shipping off and no developer flag: disabled")
    func offWithoutDevFlag() {
        #expect(StemsFeature.isEnabled(isShipping: false, isDebugBuild: true, devFlag: false) == false)
        #expect(StemsFeature.isEnabled(isShipping: false, isDebugBuild: false, devFlag: false) == false)
    }

    @Test("Shipping off with the developer flag in a Debug build: enabled")
    func devFlagEnablesInDebug() {
        #expect(StemsFeature.isEnabled(isShipping: false, isDebugBuild: true, devFlag: true))
    }

    /// The branch a Release build takes. This tests the pure decision only;
    /// that Release compiles the developer switch out entirely is a property
    /// of the binary, checked there.
    @Test("Non-Debug decision ignores the developer flag")
    func nonDebugDecisionIgnoresDevFlag() {
        #expect(StemsFeature.isEnabled(isShipping: false, isDebugBuild: false, devFlag: true) == false)
    }

    @Test("Shipping on: enabled regardless of build or flag")
    func shippingOnAlwaysEnabled() {
        for debug in [false, true] {
            for flag in [false, true] {
                #expect(StemsFeature.isEnabled(isShipping: true, isDebugBuild: debug, devFlag: flag))
            }
        }
    }

    // MARK: - Composition factory

    private func makeTempApplicationSupport() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stems-appsupport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func contents(of dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path)
    }

    /// The enabled path's inputs, which the disabled one must not even make:
    /// among them are the monitor of the Mac's condition and the installer's.
    private static func neverNeeded() -> StemsEnvironment {
        Issue.record("the environment was made while disabled")
        return StemsEnvironment()
    }

    /// The app's own environment, except that the support report's provider,
    /// which is one for the whole process, is kept instead of registered, and
    /// defaults are not the host's.
    private func liveEnvironment(registering register: @escaping @MainActor () -> Void = {}) -> StemsEnvironment {
        var environment = StemsEnvironment()
        environment.registerDiagnostics = { _ in register() }
        environment.defaults = UserDefaults(suiteName: "stems-feature-\(UUID().uuidString)") ?? .standard
        return environment
    }

    /// Proves "off means inert" twice over: nothing appears on disk, and the
    /// file manager is never called, so reads and existence checks that
    /// leave no trace on disk are caught too.
    @Test("Disabled composition returns nil, never touches the file manager, and leaves Application Support empty")
    func disabledCompositionIsInert() throws {
        let appSupport = try makeTempApplicationSupport()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let spy = SpyFileManager()

        let components = StemsComposition.make(
            isEnabled: false,
            applicationSupportDirectory: appSupport,
            fileManager: spy,
            environment: Self.neverNeeded()
        )

        #expect(components == nil)
        #expect(spy.calls.isEmpty, "file manager was used while disabled: \(spy.calls)")
        #expect(try contents(of: appSupport).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: appSupport.appendingPathComponent("Home Rec/Models").path))
        #expect(!FileManager.default.fileExists(atPath: appSupport.appendingPathComponent("Home Rec/Stems").path))
    }

    /// The launch's main thread pays for construction alone: with the app's
    /// real parts, nothing is read, created or started until a recorder is
    /// connected.
    @Test("Enabled composition builds everything idle, and creates nothing on disk")
    func enabledCompositionBuildsIdleComponents() throws {
        let appSupport = try makeTempApplicationSupport()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let spy = SpyFileManager()
        var registrations = 0

        let components = try #require(StemsComposition.make(
            isEnabled: true,
            applicationSupportDirectory: appSupport,
            fileManager: spy,
            environment: liveEnvironment(registering: { registrations += 1 })
        ))

        #expect(registrations == 1)
        #expect(components.capability == nil)
        #expect(components.machinePolicy == nil)
        #expect(!components.models.isStateKnown)
        #expect(!components.queue.isLoaded)
        #expect(!components.queue.isEnabled)
        #expect(components.runner.attemptsStarted == 0)
        #expect(spy.calls.isEmpty)
        #expect(try contents(of: appSupport).isEmpty)
    }

    @Test("Models load on the GPU and CPU, never the Neural Engine")
    func theAppsComputeUnits() {
        #expect(StemsEnvironment().install.computeUnits == .cpuAndGPU)
        #expect(StemsEnvironment().install.computeUnits.coreML == .cpuAndGPU)
    }

    // MARK: - Launch call site

    /// The same call `applicationDidFinishLaunching` makes, with the switch
    /// off and an injected directory: the delegate holds nothing and the
    /// directory stays empty.
    @Test("Launch composition with the switch off constructs nothing and creates nothing")
    func launchCompositionIsInertWhenOff() throws {
        let appSupport = try makeTempApplicationSupport()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let spy = SpyFileManager()
        let delegate = AppDelegate()

        let recorder = RecorderViewModel(
            controller: MockRecordingControlling(), permissions: MockPermissionProviding(.granted),
            audioSource: MockAudioSourceProviding()
        )

        delegate.composeStems(isEnabled: false, applicationSupportDirectory: appSupport, fileManager: spy,
                              environment: Self.neverNeeded())
        delegate.connectStems(to: recorder)

        #expect(delegate.stemsComponents == nil)
        #expect(recorder.onTakeFinalized == nil)
        #expect(StemsDiagnostics.snapshotProvider == nil)
        #expect(spy.calls.isEmpty, "file manager was used while disabled: \(spy.calls)")
        #expect(try contents(of: appSupport).isEmpty)
    }

    @Test("Launch composition with the switch on keeps the components on the delegate")
    func launchCompositionKeepsComponentsWhenOn() throws {
        let appSupport = try makeTempApplicationSupport()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let delegate = AppDelegate()

        delegate.composeStems(isEnabled: true, applicationSupportDirectory: appSupport, fileManager: .default,
                              environment: liveEnvironment())

        #expect(delegate.stemsComponents != nil)
    }

    /// This process did launch, with the feature dark.
    ///
    /// All but the last step: a test host opens no window, and it is the window
    /// that hands the recorder over. The test does it in its place, or the hook
    /// would be missing whatever the launch had built.
    @Test("This very launch hooked nothing and registered nothing")
    func thisLaunchIsDark() async throws {
        await settle()
        let recorder = try #require(HomeRecApp.launchedViewModel, "the app's scene was never built")
        let delegate = try #require(AppDelegate.launched, "the app never finished launching")
        #expect(delegate.stemsComponents == nil)
        delegate.connectStems(to: recorder)
        #expect(recorder.onTakeFinalized == nil)
        #expect(StemsDiagnostics.snapshotProvider == nil)
    }

    enum Absence: CaseIterable, Sendable { case switchedOff, intel, nothingOffered }

    /// With Stems on in the preference, as if it had been there before.
    @Test("Where there is no Stems the menu is the one without it, no window is made and nothing is requested",
          arguments: Absence.allCases)
    func nothingWhenSwitchedOff(_ absence: Absence) async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        rig.defaults.set(true, forKey: StemsFeature.enabledPreferenceKey)
        if absence != .nothingOffered { rig.offer = DownloadHarness() }
        if absence == .intel { rig.hardware = StemsAppRig.intel }
        rig.compose(isEnabled: absence != .switchedOff)
        rig.delegate.connectStems(to: rig.recorder)
        let components = rig.delegate.stemsComponents
        switch absence {
        case .switchedOff: #expect(components == nil)
        case .intel: await waitUntil("the answer") { components?.capability != nil }
        case .nothingOffered:
            await waitUntil("the launch") { components?.queue.isLoaded == true && components?.models.isStateKnown == true }
        }
        await settle()
        let status = components?.status

        func menu(_ stems: StemsStatusModel?) -> OverflowContext {
            MenuBarController.context(for: rig.recorder, apps: nil, updaterIsUsable: true, stems: stems)
        }
        func expectNoTrace(sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(menu(status) == menu(nil), sourceLocation: sourceLocation)
            let entries = MenuOutline.everything(OverflowMenu.entries(menu(status)))
            let without = MenuOutline.everything(OverflowMenu.entries(menu(nil)))
            #expect(entries == without, sourceLocation: sourceLocation)
            #expect(!OverflowMenu.actions(menu(status)).contains { $0.id.hasPrefix("stems") }, sourceLocation: sourceLocation)
        }
        expectNoTrace()
        rig.controller.fileURL = try await rig.writeTake(seconds: 2)
        await rig.recorder.startRecording()
        #expect(rig.recorder.state == .recording)
        expectNoTrace()
        await rig.recorder.stopRecording()

        for click in StemsMenuClick.allCases {
            status?.menuRowChosen(click) { Issue.record("the window was to be shown") }
        }
        let window = StemsWindowController.reusing(nil, for: status) {
            StemsWindowPlace(icon: nil, displays: [], pointer: .zero)
        }
        #expect((window == nil) == (absence == .switchedOff))
        window?.show()
        #expect(window?.window == nil && window?.isOpen != true)
        #expect(rig.offer?.server.requests.isEmpty != false)
        #expect(rig.announced.isEmpty)
    }

    /// What a support report reads, and that it keeps nothing alive.
    @Test("The support report's provider is registered by the composition")
    func diagnosticsAreRegistered() throws {
        let appSupport = try makeTempApplicationSupport()
        defer {
            StemsDiagnostics.snapshotProvider = nil
            try? FileManager.default.removeItem(at: appSupport)
        }
        var environment = liveEnvironment()
        environment.registerDiagnostics = StemsEnvironment().registerDiagnostics

        var components = StemsComposition.make(isEnabled: true, applicationSupportDirectory: appSupport,
                                               fileManager: .default, environment: environment)
        let provider = try #require(StemsDiagnostics.snapshotProvider)
        #expect(provider().queue != nil)
        #expect(components != nil)
        components = nil
        #expect(provider().queue == nil)
    }
}

/// Records every file-system call the composition code could plausibly make,
/// including reads that leave no trace on disk. Used on one thread at a time.
private final class SpyFileManager: FileManager, @unchecked Sendable {
    private(set) var calls: [String] = []

    override func fileExists(atPath path: String) -> Bool {
        calls.append("fileExists"); return super.fileExists(atPath: path)
    }
    override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        calls.append("fileExists(isDirectory:)"); return super.fileExists(atPath: path, isDirectory: isDirectory)
    }
    override func createDirectory(at url: URL, withIntermediateDirectories: Bool, attributes: [FileAttributeKey: Any]? = nil) throws {
        calls.append("createDirectory(at:)")
        try super.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories, attributes: attributes)
    }
    override func createDirectory(atPath path: String, withIntermediateDirectories: Bool, attributes: [FileAttributeKey: Any]? = nil) throws {
        calls.append("createDirectory(atPath:)")
        try super.createDirectory(atPath: path, withIntermediateDirectories: withIntermediateDirectories, attributes: attributes)
    }
    override func createFile(atPath path: String, contents data: Data?, attributes attr: [FileAttributeKey: Any]? = nil) -> Bool {
        calls.append("createFile"); return super.createFile(atPath: path, contents: data, attributes: attr)
    }
    override func contents(atPath path: String) -> Data? {
        calls.append("contents"); return super.contents(atPath: path)
    }
    override func contentsOfDirectory(atPath path: String) throws -> [String] {
        calls.append("contentsOfDirectory(atPath:)"); return try super.contentsOfDirectory(atPath: path)
    }
    override func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: FileManager.DirectoryEnumerationOptions = []) throws -> [URL] {
        calls.append("contentsOfDirectory(at:)")
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }
    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        calls.append("attributesOfItem"); return try super.attributesOfItem(atPath: path)
    }
    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        calls.append("urls(for:in:)"); return super.urls(for: directory, in: domainMask)
    }
    override func url(for directory: FileManager.SearchPathDirectory, in domain: FileManager.SearchPathDomainMask, appropriateFor url: URL?, create shouldCreate: Bool) throws -> URL {
        calls.append("url(for:in:appropriateFor:create:)")
        return try super.url(for: directory, in: domain, appropriateFor: url, create: shouldCreate)
    }
    override func removeItem(at URL: URL) throws {
        calls.append("removeItem"); try super.removeItem(at: URL)
    }
    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        calls.append("moveItem"); try super.moveItem(at: srcURL, to: dstURL)
    }
}

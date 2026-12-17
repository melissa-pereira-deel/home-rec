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

    /// A Release build must not be switchable from the command line or a
    /// defaults write: only the shipping constant counts.
    @Test("Release-shaped decision ignores the developer flag")
    func releaseIgnoresDevFlag() {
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

    @Test("The developer switch uses the documented defaults key")
    func devDefaultsKeyName() {
        #expect(StemsFeature.devEnabledDefaultsKey == "StemsDevEnabled")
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

    @Test("Disabled composition returns nil and leaves Application Support empty")
    func disabledCompositionIsInert() throws {
        let appSupport = try makeTempApplicationSupport()
        defer { try? FileManager.default.removeItem(at: appSupport) }

        let components = StemsComposition.make(
            isEnabled: false,
            applicationSupportDirectory: appSupport,
            fileManager: .default
        )

        #expect(components == nil)
        #expect(try contents(of: appSupport).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: appSupport.appendingPathComponent("Home Rec/Models").path))
        #expect(!FileManager.default.fileExists(atPath: appSupport.appendingPathComponent("Home Rec/Stems").path))
    }

    @Test("Enabled composition returns components and, for now, creates nothing on disk")
    func enabledCompositionReturnsComponents() throws {
        let appSupport = try makeTempApplicationSupport()
        defer { try? FileManager.default.removeItem(at: appSupport) }

        let components = StemsComposition.make(
            isEnabled: true,
            applicationSupportDirectory: appSupport,
            fileManager: .default
        )

        #expect(components != nil)
        #expect(try contents(of: appSupport).isEmpty)
    }
}

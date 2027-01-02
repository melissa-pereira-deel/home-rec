//
//  InfoPlistTests.swift
//  HomeRecTests
//
//  BL-084: guards the bundle's Info.plist against silent drift.
//
//  These run against the *host app's built bundle*, not the repo — which is the
//  whole point. A checked-in Info.plist sat in this project for months looking
//  authoritative while contributing nothing to the product: `INFOPLIST_FILE` was
//  never set and `GENERATE_INFOPLIST_FILE` was on, so Xcode synthesised the real
//  plist and ignored the file. Two keys that appeared present in the repo
//  (`NSMicrophoneUsageDescription`, `NSAppleEventsUsageDescription`) were absent
//  from every shipped build. Asserting against the repo would have reproduced the
//  same blind spot, so every check here reads the product.
//

import Testing
import Foundation
import Security
@testable import HomeRec

@MainActor
struct InfoPlistTests {

    /// The host app's bundle. Unit tests are injected into the app via `TEST_HOST`,
    /// so `Bundle.main` is the app being shipped, not the test bundle.
    private var appBundle: Bundle { Bundle.main }

    private func string(_ key: String) -> String? {
        appBundle.object(forInfoDictionaryKey: key) as? String
    }

    /// Debug builds carry their own bundle ID (BL-188). macOS keys a privacy
    /// grant on the bundle ID plus the signature, so a Debug build that shared
    /// the shipped app's ID could replace the shipped app's Screen Recording
    /// entry with one the shipped app can never match. The test host is a Debug
    /// build; CI's Release job and `build-dmg.sh` produce the shipped ID.
    private var expectedBundleIdentifier: String {
        #if DEBUG
        "com.mdebritto.HomeRec.debug"
        #else
        "com.mdebritto.HomeRec"
        #endif
    }

    /// And their own name, for the same reason seen from the person's side: a
    /// Debug copy called "Home Rec" is indistinguishable from the shipped app in
    /// System Settings, the permission prompt, Spotlight and the Dock.
    private var expectedDisplayName: String {
        #if DEBUG
        "Home Rec Debug"
        #else
        "Home Rec"
        #endif
    }

    @Test("Bundle identity keys are present in the built product")
    func identityKeysPresent() throws {
        #expect(string("CFBundleIdentifier") == expectedBundleIdentifier)
        #expect(string("CFBundleDisplayName") == expectedDisplayName)
        #expect(try #require(string("CFBundleShortVersionString")).isEmpty == false)
        #expect(try #require(string("CFBundleVersion")).isEmpty == false)
    }

    /// `CFBundleVersion` must be derived from `CFBundleShortVersionString`.
    ///
    /// This is the update mechanism, not bookkeeping. Sparkle compares
    /// `CFBundleVersion` — not the marketing string — to decide whether a newer
    /// build exists (`SUAppcastItem.h`: "Sparkle uses this property to compare
    /// update items"). `CURRENT_PROJECT_VERSION` sat at **1** across v1.0,
    /// v1.0.1, v1.0.2 and the v1.1.0 merge, so every release would have
    /// advertised the same build number as the one already installed and no
    /// update would ever have been offered. The auto-updater would have shipped,
    /// passed its tests, verified its signatures, and done nothing.
    ///
    /// Deriving one from the other — rather than asserting some floor like
    /// `> 1` — is what makes the two impossible to ship out of step: bumping
    /// `MARKETING_VERSION` without `CURRENT_PROJECT_VERSION` fails right here.
    ///
    /// The encoding is `major * 10000 + minor * 100 + patch`, which stays
    /// monotonic for any component under 100 and is greater than the `1` every
    /// copy in the wild reports, so those installs are all offered an update.
    @Test("CFBundleVersion is derived from the marketing version, so they cannot drift")
    func bundleVersionTracksMarketingVersion() throws {
        let marketing = try #require(string("CFBundleShortVersionString"))
        // Two statements, not one: `#require` cannot expand inside `#require`.
        let buildString = try #require(string("CFBundleVersion"))
        let build = try #require(Int(buildString),
                                 "CFBundleVersion must be an integer; Sparkle compares it numerically")

        let parts = marketing.split(separator: ".").compactMap { Int($0) }
        #expect(parts.count == 3, "Expected a three-part marketing version, got \(marketing)")
        for part in parts {
            #expect(part < 100, "Component \(part) breaks the major*10000+minor*100+patch encoding")
        }

        let expected = parts[0] * 10_000 + parts[1] * 100 + parts[2]
        #expect(
            build == expected,
            "CFBundleVersion (\(build)) does not match \(marketing) (expected \(expected)). Set CURRENT_PROJECT_VERSION to \(expected) in all 6 configs — Sparkle will not offer an update otherwise."
        )

        // The historic stuck value, called out separately so the failure is
        // unmistakable if it ever returns.
        #expect(build != 1, "CFBundleVersion is still the never-incremented 1; Sparkle can offer no update.")
    }

    /// `LSMinimumSystemVersion` is synthesised from `MACOSX_DEPLOYMENT_TARGET`.
    /// The v1.1 capture work (BL-100/130) relies on macOS 15-only ScreenCaptureKit
    /// API, so a silent downgrade here would produce a bundle that launches on a
    /// system where those calls are unavailable.
    @Test("Deployment floor is macOS 15.0")
    func minimumSystemVersionIsFifteen() {
        #expect(string("LSMinimumSystemVersion") == "15.0")
    }

    /// Regression guard for the defect BL-084 fixed. The repo's `Info.plist` was
    /// not wired in as the bundle's plist, but it *was* picked up as a resource by
    /// the file-system-synchronized group — so every build, including shipped v1.0,
    /// carried a second `Info.plist` under `Contents/Resources/` that macOS never
    /// reads. Restoring any stray plist there would resurrect the same confusion.
    @Test("No stray Info.plist shipped under Contents/Resources")
    func noStrayResourceInfoPlist() {
        let stray = appBundle.url(forResource: "Info", withExtension: "plist")
        #expect(stray == nil, "Found an Info.plist in Resources — macOS ignores it; delete it.")
    }

    /// Usage-description strings must live in the *product*, not merely in the repo.
    /// macOS terminates a process that requests a protected resource without the
    /// matching key, so a key that is present in a file but absent from the bundle
    /// is a crash waiting on the feature that needs it.
    ///
    /// Home Rec requests one protected resource whose string it must declare: the
    /// microphone (BL-130). Screen Recording is gated by TCC without a required
    /// purpose string — and `INFOPLIST_KEY_NSScreenCaptureUsageDescription` is not
    /// on Xcode's allow-list at all, which is what closed BL-080 as impossible.
    @Test("Declared usage descriptions match what the app actually requests")
    func usageDescriptionsMatchCapabilities() {
        // ⚠️ Asserted against the **built product**, never the repo — that is the
        // whole point of this suite. Requesting mic access without this key in
        // the shipped bundle is an immediate TCC *termination*: the app is
        // killed, not denied. And the key looked present for months while living
        // in a file that was not part of the build at all (BL-084).
        let required = ["NSMicrophoneUsageDescription"]
        for key in required {
            #expect(string(key)?.isEmpty == false, "Missing usage description: \(key)")
        }

        // Must explain itself, not merely exist: a vague string is what users
        // read in the system prompt and what App Review rejects.
        #expect(string("NSMicrophoneUsageDescription")?.contains("microphone") == true)

        // The reverse guard: nothing the app cannot justify. NSAppleEventsUsageDescription
        // was carried in the dead file for months with no AppleEvents code anywhere.
        #expect(string("NSAppleEventsUsageDescription") == nil)
    }

    /// Whether the host bundle carries a *real* signature rather than the
    /// linker's ad-hoc one.
    ///
    /// CI builds with `CODE_SIGNING_ALLOWED=NO`, which produces
    /// `flags=0x20002(adhoc,linker-signed)` and no entitlements at all — there
    /// the entitlement check would fail for a reason that says nothing about
    /// the entitlement. Gating on ad-hoc rather than on "are there any
    /// entitlements" is deliberate: the case that actually matters is a
    /// Developer-ID build with the entitlement dropped, and that build is not
    /// ad-hoc, so it still fails loudly instead of quietly skipping.
    nonisolated private static var hostCarriesARealSignature: Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let flags = dict[kSecCodeInfoFlags as String] as? UInt32 else { return false }
        let adhoc: UInt32 = 0x0002
        return (flags & adhoc) == 0
    }

    /// BL-161. The usage string above and this entitlement are a **pair**, and
    /// only asserting one of them is what shipped a microphone feature that
    /// could never work.
    ///
    /// The release build is signed `--options runtime` for notarization
    /// (`scripts/build-dmg.sh`). Under the hardened runtime, TCC refuses
    /// `kTCCServiceMicrophone` outright when this entitlement is absent — it
    /// will not even show the prompt, so `AVCaptureDevice.requestAccess`
    /// returns false immediately and permanently. v1.1.0 shipped that way: the
    /// usage string was present and asserted, the entitlement was absent and
    /// unasserted, and the app was denied before the user saw anything.
    ///
    /// ⚠️ `ENABLE_APP_SANDBOX = NO` does not exempt this. The sandbox and the
    /// hardened runtime are separate mechanisms; this entitlement is read by
    /// both, and reasoning from the sandbox setting is what made two reviews
    /// dismiss the cause.
    ///
    /// Read from the **running task**, which is the host app, for the same
    /// reason every other check here reads the product: an entitlements file in
    /// the repo proves nothing about what got signed.
    @Test(
        "The microphone entitlement the hardened runtime requires is in the product",
        .enabled(if: hostCarriesARealSignature)
    )
    func microphoneEntitlementIsInTheProduct() {
        guard let task = SecTaskCreateFromSelf(nil) else {
            Issue.record("Could not read the running task's entitlements")
            return
        }
        let value = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.security.device.audio-input" as CFString,
            nil
        )
        #expect(
            (value as? Bool) == true,
            "com.apple.security.device.audio-input is missing from the built product; under the hardened runtime the microphone is denied without a prompt"
        )
    }

    /// BL-034 (Sparkle). `SUFeedURL` and `SUPublicEDKey` are third-party keys with
    /// no `INFOPLIST_KEY_` equivalent — the same allow-list that closed BL-080 as
    /// impossible. Reaching the product therefore required re-introducing a real
    /// `INFOPLIST_FILE`, the thing BL-084 deleted.
    ///
    /// Both halves are asserted, because the risk was never "does the file get
    /// read" — it was that setting `INFOPLIST_FILE` might *replace* the generated
    /// plist rather than merge under it, silently dropping the bundle identifier
    /// and the deployment floor while the build still succeeded. Measured on
    /// Xcode 16 / 2026-08-01: with `GENERATE_INFOPLIST_FILE` still YES, Xcode
    /// merges, and the generated keys survive intact.
    ///
    /// The file lives at `HomeRec/Info.plist` — one level *above* the source
    /// directory on purpose. `HomeRec/HomeRec/` is a file-system-synchronized
    /// group, so a plist placed there is also copied into `Contents/Resources/`,
    /// which is exactly the inert second plist BL-084 removed.
    @Test("Sparkle's feed keys reach the product without displacing generated keys")
    func sparkleFeedKeysMergeWithGeneratedKeys() throws {
        let feed = try #require(string("SUFeedURL"), "SUFeedURL absent — INFOPLIST_FILE is not wired in")
        // Sparkle will refuse a plaintext feed, and an appcast fetched over HTTP
        // is an update channel anyone on the path can rewrite.
        #expect(feed.hasPrefix("https://"), "the appcast must be fetched over TLS")
        #expect(string("SUPublicEDKey")?.isEmpty == false)

        // The merge half. These are generated, not present in `Info.plist`; if
        // the file had replaced rather than merged, they would be gone.
        #expect(string("CFBundleIdentifier") == expectedBundleIdentifier)
        #expect(string("LSMinimumSystemVersion") == "15.0")
    }

    /// Versions before 2.11.2 have known security problems in the installer
    /// (BL-193). Read from the framework inside the app, because the project can
    /// name one version and a stale build folder still embed another.
    @Test("The Sparkle in the app is 2.11.2 or newer, with every part an update needs")
    func sparkleInTheAppIsCurrentAndWhole() throws {
        let frameworks = try #require(appBundle.privateFrameworksURL)
        let sparkle = try #require(
            Bundle(url: frameworks.appendingPathComponent("Sparkle.framework", isDirectory: true)),
            "Sparkle is not in the app"
        )
        let version = try #require(sparkle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        #expect(
            version.compare("2.11.2", options: .numeric) != .orderedAscending,
            "The app carries Sparkle \(version)"
        )

        // The installer, and the small app that shows progress and reopens
        // Home Rec. Without one of them an update is found but never installed.
        for tool in ["Autoupdate", "Updater.app/Contents/MacOS/Updater"] {
            let path = sparkle.bundleURL.appendingPathComponent("Versions/Current/\(tool)").path
            #expect(FileManager.default.isExecutableFile(atPath: path), "\(tool) is missing from Sparkle")
        }
    }

    /// Home Rec ships as an app, never as an installer package. Saying so makes
    /// Sparkle refuse one, whatever the feed claims and however it is signed.
    @Test("Sparkle may not install a package")
    func noPackageUpdates() {
        #expect(appBundle.object(forInfoDictionaryKey: "SUAllowsPackageUpdates") as? Bool == false)
    }

    /// `SUPublicEDKey` must be a real Ed25519 public key in the shipped bundle.
    ///
    /// The two halves of the Sparkle keypair are set in different places at
    /// different times: the private half by `generate_keys` into the login
    /// Keychain, the public half by hand into `HomeRec/Info.plist`. Only the
    /// private half has any natural feedback — `sign_update` fails loudly
    /// without it. A wrong public half fails **silently and permanently**: the
    /// build succeeds, `sign_update` succeeds, the appcast is signed, the app
    /// launches, and every copy of that release then rejects every update it is
    /// ever offered. That is the cohort-stranding failure BL-034 exists to
    /// prevent, reintroduced by the mechanism meant to fix it.
    ///
    /// ⚠️ **What this cannot check:** whether the key is *ours*. A different but
    /// well-formed Ed25519 key passes everything below. Verifying identity means
    /// comparing against the private half, and CI has no Keychain and must not
    /// have one — so that check lives in `scripts/build-dmg.sh`, which runs
    /// `generate_keys -p` at release time. Structure is guarded here on every
    /// PR; identity is guarded there on every release. Neither is sufficient
    /// alone.
    @Test("The Sparkle public key is a real Ed25519 key, not a placeholder")
    func sparklePublicKeyIsWellFormed() throws {
        let key = try #require(string("SUPublicEDKey"), "SUPublicEDKey is missing from the built product")

        #expect(
            key.localizedCaseInsensitiveContains("placeholder") == false,
            "SUPublicEDKey is still the spike placeholder. Run Sparkle's generate_keys and paste the real public key into HomeRec/Info.plist — see docs/distribution/sparkle-setup.md."
        )

        // `Data(base64Encoded:)` rejects invalid characters outright, so a
        // hand-mangled or half-pasted key fails here rather than at a user's
        // machine months later.
        let decoded = try #require(
            Data(base64Encoded: key),
            "SUPublicEDKey is not valid base64 — Sparkle refuses to start the updater with an unparseable key."
        )
        #expect(decoded.count == 32, "An Ed25519 public key is 32 bytes; this decoded to \(decoded.count).")
    }
}

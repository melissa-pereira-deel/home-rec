//
//  MarketingShots.swift
//  HomeRecTests
//
//  Renders the real views, in presentable states, at a chosen pixel scale —
//  the raw material for marketing and social images.
//
//  Same mechanism as ReskinSnapshots (stubbed view model, offscreen window,
//  `cacheDisplay`), with two differences that matter for this purpose:
//
//  - The bitmap is allocated at `scale`× the point size. A screen grab can only
//    ever be as sharp as the display it was taken on, and a 1× monitor yields a
//    450-pixel-wide window; drawing into a larger rep is independent of that.
//  - The states are chosen to look like use rather than to probe edge cases: a
//    running timer and a waveform with the irregularity of real programme
//    material, not a test envelope.
//
//  Opt-in, because it writes files. Unset, every case skips:
//
//      TEST_RUNNER_HR_MARKETING=/tmp/shots xcodebuild test \
//        -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
//        -destination 'platform=macOS' \
//        -only-testing:HomeRecTests/MarketingShots
//
//  The `TEST_RUNNER_` prefix is required — see ReskinSnapshots for why.
//

import Testing
import SwiftUI
import AppKit
@testable import HomeRec

@MainActor
struct MarketingShots {

    /// 3× of a 450pt window is 1350px, enough to sit at full size in a 2540px
    /// canvas without being upsampled.
    private static let scale: CGFloat = ScaledWindow.factor

    private static var outputDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["HR_MARKETING"],
              !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Rendering

    private func write(
        _ name: String,
        size requested: CGSize,
        @ViewBuilder _ view: () -> some View
    ) {
        guard let directory = Self.outputDirectory else { return }

        // No ground is added, and the one some views carry is switched off
        // below. The app's ground is a behind-window `NSVisualEffectView`: the
        // blur is composited by the window server from whatever is behind the
        // window, which an in-process `cacheDisplay` never sees — offscreen it
        // paints a flat grey slab that looks nothing like the shipped glass.
        // So the render is content on transparency, and the material is put
        // back at composition time over a known backdrop.
        let root = view()
        .glassTheme(.homeRec)
        // SwiftUI rasterises text at the environment's display scale, which the
        // hosting view takes from the screen. Left alone on a 1× display, the
        // glyphs are drawn at 1× and then stretched — measured: shapes came out
        // sharp and every label soft.
        .environment(\.displayScale, Self.scale)

        let hosting = NSHostingView(rootView: root)
        var size = requested
        if size.width == 0 { size.width = hosting.fittingSize.width }
        if size.height == 0 { size.height = hosting.fittingSize.height }
        hosting.frame = CGRect(origin: .zero, size: size)
        let appearance = NSAppearance(named: .darkAqua)
        hosting.appearance = appearance

        let window = ScaledWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = hosting
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        Self.hideEffectViews(in: hosting)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        // Pixel dimensions are `scale`× the point size; setting `size` back to
        // points is what makes `cacheDisplay` scale its drawing to fill it.
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * Self.scale),
            pixelsHigh: Int(size.height * Self.scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)

        if let png = rep.representation(using: .png, properties: [:]) {
            let file = directory.appendingPathComponent("\(name).png")
            try? FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? png.write(to: file)
        }
        window.contentView = nil
    }

    /// Hides every `NSVisualEffectView` under `view`, leaving the SwiftUI tint
    /// that sits over it in place.
    private static func hideEffectViews(in view: NSView) {
        if view is NSVisualEffectView { view.isHidden = true }
        view.subviews.forEach(hideEffectViews(in:))
    }

    // MARK: - Stubbed state

    private static let windowSize = CGSize(width: 450, height: 450)

    private static let scratchDefaults: UserDefaults = {
        let suite = UserDefaults(suiteName: "com.mdebritto.HomeRec.marketing")!
        suite.removePersistentDomain(forName: "com.mdebritto.HomeRec.marketing")
        return suite
    }()

    private struct Rig {
        let viewModel: RecorderViewModel
        let clock: ManualClock
    }

    private func makeRig(
        source: AudioSource = .systemAll,
        format: AudioFormat = .wav,
        fileName: String = "recording_2026-12-04_10-42-18.wav"
    ) -> Rig {
        let controller = MockRecordingControlling()
        controller.fileURL = URL(fileURLWithPath: "/Users/me/Desktop/\(fileName)")

        let sources = MockAudioSourceProviding(selectedSource: source)
        sources.knownAppNamesResult = ["com.apple.Music": "Music", "com.apple.Safari": "Safari"]
        sources.availableInputDevicesResult = [
            InputDeviceInfo(uid: "builtin", name: "MacBook Pro Microphone")
        ]

        let clock = ManualClock()
        let viewModel = RecorderViewModel(
            controller: controller,
            permissions: MockPermissionProviding(.granted),
            clock: clock,
            saveLocation: MockSaveLocationProviding(
                directory: URL(fileURLWithPath: "/Users/me/Desktop")
            ),
            audioSource: sources,
            installLocation: MockInstallLocationProviding(.applications),
            defaults: Self.scratchDefaults
        )
        viewModel.setFormat(format)
        return Rig(viewModel: viewModel, clock: clock)
    }

    /// Driven through the real entry point, so the image shows a state the app
    /// can reach. The clock is advanced afterwards to give the timer a reading.
    private func recording(
        _ rig: Rig,
        elapsed: TimeInterval,
        seed: UInt64
    ) async -> RecorderViewModel {
        await rig.viewModel.startRecording()
        rig.clock.advance(by: elapsed)
        rig.viewModel.waveformSamples = Self.programmeSamples(seed: seed)
        return rig.viewModel
    }

    /// A level history with the shape of music: phrases that swell and fall,
    /// beats that hit and decay, and bar-to-bar jitter. Seeded, so a re-run
    /// reproduces the same picture.
    ///
    /// Designed as bar *heights* and then converted back to amplitude, because
    /// the renderer draws on a decibel scale (floor −60 dBFS). Shaping the
    /// amplitude directly was tried first and the log mapping flattened it into
    /// a near-uniform band.
    private static func programmeSamples(count: Int = 200, seed: UInt64) -> [Float] {
        var state = seed
        func random() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 33) / Double(1 << 31)
        }
        let phraseRate = 1.2 + random() * 1.2
        let offset = random() * .pi * 2
        let beatLength = 9 + Int(random() * 5)
        return (0..<count).map { index in
            let position = Double(index) / Double(count)
            let phrase = 0.62 + 0.26 * sin(position * .pi * 2 * phraseRate + offset)
                + 0.12 * sin(position * .pi * 2 * phraseRate * 3.1 + offset * 2)
            let sinceBeat = Double(index % beatLength) / Double(beatLength)
            let beat = 0.45 + 0.55 * exp(-sinceBeat * 2.6)
            let jitter = 0.55 + 0.45 * random()
            let height = min(1, max(0.08, phrase * beat * jitter * 1.25))
            let floorDB = -60.0
            return Float(pow(10, (height * -floorDB + floorDB) / 20))
        }
    }

    // MARK: - Cases

    @Test("Main window")
    func mainWindow() async {
        guard Self.outputDirectory != nil else { return }

        let ready = makeRig()
        write("window-ready", size: Self.windowSize) {
            RecorderView().environmentObject(ready.viewModel)
        }

        let live = await recording(makeRig(), elapsed: 167, seed: 7)
        write("window-recording", size: Self.windowSize) {
            RecorderView().environmentObject(live)
        }

        let flac = await recording(makeRig(format: .flac), elapsed: 1934, seed: 21)
        write("window-recording-flac", size: Self.windowSize) {
            RecorderView().environmentObject(flac)
        }

        let m4a = await recording(makeRig(format: .m4a), elapsed: 76, seed: 33)
        write("window-recording-m4a", size: Self.windowSize) {
            RecorderView().environmentObject(m4a)
        }

        let app = await recording(
            makeRig(source: .app(bundleID: "com.apple.Music")), elapsed: 204, seed: 11
        )
        write("window-recording-app", size: Self.windowSize) {
            RecorderView().environmentObject(app)
        }

        let mic = await recording(
            makeRig(source: .mic(deviceUID: "builtin")), elapsed: 48, seed: 5
        )
        write("window-recording-mic", size: Self.windowSize) {
            RecorderView().environmentObject(mic)
        }

        let readyApp = makeRig(source: .app(bundleID: "com.apple.Safari"))
        write("window-ready-app", size: Self.windowSize) {
            RecorderView().environmentObject(readyApp.viewModel)
        }
    }

    @Test("Menu-bar popover")
    func popover() async {
        guard Self.outputDirectory != nil else { return }

        let live = await recording(makeRig(), elapsed: 167, seed: 7)
        write("popover-recording", size: CGSize(width: 280, height: 0)) {
            MenuBarPopoverView().environmentObject(live)
        }

        // Stopped: the take just made is offered for reveal.
        let done = await recording(makeRig(), elapsed: 167, seed: 7)
        await done.stopRecording()
        write("popover-finished", size: CGSize(width: 280, height: 0)) {
            MenuBarPopoverView().environmentObject(done)
        }
    }

    /// The settings popover's content, reassembled.
    ///
    /// `SettingsPopover` keeps its sections private and presents them through
    /// `.popover`, which needs a live window to open — so there is nothing to
    /// host directly. This is the same primitives in the same arrangement,
    /// copied from that file; if the popover changes, this has to follow.
    @Test("Settings popover")
    func settings() {
        guard Self.outputDirectory != nil else { return }

        let rig = makeRig(format: .flac)
        write("settings-popover", size: CGSize(width: 0, height: 0)) {
            VStack(alignment: .leading, spacing: GlassSpacing.l) {
                VStack(alignment: .leading, spacing: GlassSpacing.s) {
                    GlassEyebrow("format")
                    HStack(spacing: GlassSpacing.sm) {
                        ForEach(AudioFormat.available, id: \.self) { format in
                            GlassChip(
                                format.shortName,
                                isSelected: format == rig.viewModel.selectedFormat,
                                help: ""
                            ) {}
                        }
                    }
                }
                VStack(alignment: .leading, spacing: GlassSpacing.s) {
                    GlassEyebrow("saving to")
                    HStack(spacing: GlassSpacing.m) {
                        Text(rig.viewModel.saveLocationName)
                            .glassText(.caption, color: .textSecondary)
                            .lineLimit(1)
                        GlassNavLink("Choose folder…") {}
                    }
                }
            }
            .padding(GlassSpacing.xl)
            .frame(minWidth: 250, alignment: .leading)
            .background(GlassWindowGround())
        }

        let ready = makeRig(format: .flac)
        write("window-ready-flac", size: Self.windowSize) {
            RecorderView().environmentObject(ready.viewModel)
        }
    }

    @Test("Recover Recordings")
    func recovery() {
        guard Self.outputDirectory != nil else { return }

        let scanner = StubScanner()
        let viewModel = RecoveryViewModel(scanner: scanner)
        viewModel.refresh()
        write("recovery", size: CGSize(width: 520, height: 280)) {
            RecoveryView(viewModel: viewModel)
        }
    }
}

/// Reports a backing scale the screen does not have.
///
/// AppKit sizes every layer's backing store from the window's scale, so on a
/// 1× display SwiftUI's text is rasterised at 1× no matter how large the bitmap
/// it is later copied into. Overriding the answer is what makes the glyphs
/// themselves render at the target scale.
private final class ScaledWindow: NSWindow {
    static let factor: CGFloat = 3
    override var backingScaleFactor: CGFloat { Self.factor }
}

@MainActor
private final class StubScanner: RecoveryScanning {
    private let recordings: [RecoverableRecording] = {
        let calendar = Calendar(identifier: .gregorian)
        func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            calendar.date(from: DateComponents(
                year: 2026, month: month, day: day, hour: hour, minute: minute
            )) ?? Date()
        }
        func make(_ name: String, _ format: AudioFormat, _ bytes: Int, _ when: Date) -> RecoverableRecording? {
            // `FileIdentity` has no memberwise initialiser — it is only ever
            // read off a real file — so a stand-in is decoded instead.
            guard let identity = try? JSONDecoder().decode(
                FileIdentity.self, from: Data("{\"fileNumber\":\(bytes)}".utf8)
            ) else { return nil }
            return RecoverableRecording(
                url: URL(fileURLWithPath: "/Users/me/Desktop/\(name)"),
                format: format,
                byteCount: bytes,
                modifiedAt: when,
                isRepairable: true,
                identity: identity
            )
        }
        let all: [RecoverableRecording?] = [
            make("recording_2026-12-03_21-14-07.wav", .wav, 412_000_000, date(12, 3, 21, 51)),
            make("recording_2026-12-02_09-30-44.flac", .flac, 96_000_000, date(12, 2, 9, 58)),
            make("recording_2026-11-28_16-02-19.m4a", .m4a, 19_000_000, date(11, 28, 16, 12)),
        ]
        return all.compactMap { $0 }
    }()

    func scan(excluding inProgress: URL?) -> [RecoverableRecording] { recordings }
    func candidate(at url: URL, excluding inProgress: URL?) -> RecoverableRecording? {
        recordings.first { $0.url == url }
    }
}

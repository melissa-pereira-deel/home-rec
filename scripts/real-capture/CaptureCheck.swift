//
//  CaptureCheck.swift
//
//  Makes real recordings with Home Rec's own recording code and checks what is
//  in the files: CaptureCheck <system|app> <recordings> <folder> <Tone.app> [<Other.app>]
//
//  Built by build.sh from the app's real `RecordingController` and everything
//  below it, with no fakes. The unit tests hand the capture code its buffers;
//  here macOS delivers them.
//
//  Recordings follow each other with no pause: Record is pressed as soon as Stop
//  has returned. Each has a tone of its own, out of three. The tone changes at
//  the moment Stop is pressed, so sound from the recording before is always the
//  wrong pitch in this one (BL-186c).
//
//  Exit code: 0 all good, 1 a recording is wrong, 2 the machine could not be
//  used for the check (no permission, no display, no tone).
//

import AppKit
import AVFoundation
import os

/// The tones a recording can have, and the one another app plays throughout.
/// Far enough apart that none leaks into another's measurement.
let tones: [Double] = [500, 1100, 1900]
let otherTone = 3100.0
let toneAppID = "com.example.homerec-tone"
let recordingLength = 2.0

@main
enum CaptureCheck {
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count >= 4, let count = Int(arguments[1]), count > 0 else {
            print("usage: CaptureCheck <system|app> <recordings> <folder> <Tone.app> [<Other.app>]")
            exit(64)
        }
        let isOneApp = arguments[0] == "app"
        // Nothing below may hang the job: capture calls have no time limit of their own.
        Watchdog.start(seconds: 30 + Double(count) * (recordingLength + 5))

        guard CGPreflightScreenCaptureAccess() else {
            giveUp("this process has no permission to record the screen")
        }

        let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            giveUp("cannot make \(folder.path): \(error)")
        }
        let tone = await TonePlayer.open(arguments[3], log: folder.appending(path: "tone.log"), tones: tones)
        var other: TonePlayer?
        if isOneApp {
            guard arguments.count >= 5 else { giveUp("recording one app needs another app that plays too") }
            other = await TonePlayer.open(arguments[4], log: folder.appending(path: "other.log"), tones: [otherTone])
        }
        // The app's own managers, on settings of their own.
        let suite = "com.example.homerec-capture-check"
        guard let defaults = UserDefaults(suiteName: suite) else { giveUp("no settings") }
        defaults.removePersistentDomain(forName: suite)
        let saveLocation = SaveLocationManager(defaults: defaults)
        saveLocation.setSaveDirectory(folder)
        let sources = AudioSourceManager(defaults: defaults)
        sources.setSelectedSource(isOneApp ? .app(bundleID: toneAppID) : .systemAll)
        let controller = RecordingController(saveLocation: saveLocation, audioSource: sources)
        var reports: [String] = []
        controller.onStreamError = { reports.append("the stream stopped: \($0)") }
        controller.onWriteError = { reports.append("a write failed: \($0)") }

        var takes: [Take] = []
        do {
            for index in 0..<count {
                Watchdog.stage = "starting recording \(index + 1)"
                let startPressed = now()
                let url = try await controller.startRecording(format: .wav)
                let startReturned = now()
                Watchdog.stage = "recording \(index + 1)"
                try await Task.sleep(for: .seconds(recordingLength))
                Watchdog.stage = "stopping recording \(index + 1)"
                let stopPressed = now()
                tone.playNext()
                try await controller.stopRecording()
                takes.append(Take(
                    url: url, tone: tones[index % tones.count], nextTone: tones[(index + 1) % tones.count],
                    previousTone: index == 0 ? nil : tones[(index - 1) % tones.count],
                    startPressed: startPressed, startReturned: startReturned,
                    stopPressed: stopPressed, stopReturned: now()))
            }
        } catch {
            print("FAILED while \(Watchdog.stage): \(error)")
            exit(1)
        }
        Watchdog.stage = "checking the files"
        // Before the players go: a player that died explains a silent file.
        let players = [tone, other].compactMap { $0 }
        let deadPlayers = players.filter { !$0.isRunning }
        let changes = tone.changes()
        players.forEach { $0.quit() }
        guard deadPlayers.isEmpty else { giveUp("a tone player ended early") }

        var isGood = reports.isEmpty
        reports.forEach { print("FAILED: \($0)") }
        for (index, take) in takes.enumerated() {
            let (facts, problems) = take.check()
            let lead = index < changes.count ? milliseconds(take.startPressed - changes[index]) : "?"
            print("recording \(index + 1), \(Int(take.tone)) Hz since \(lead) before Record: \(facts)")
            problems.forEach { print("  WRONG: \($0)") }
            if !problems.isEmpty { isGood = false }
        }
        print(isGood ? "PASSED: \(takes.count) recordings, \(arguments[0])" : "FAILED, \(arguments[0])")
        exit(isGood ? 0 : 1)
    }
}

/// Seconds on a clock shared by every process.
nonisolated func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

nonisolated func milliseconds(_ seconds: Double) -> String { "\(Int((seconds * 1000).rounded())) ms" }

nonisolated func giveUp(_ reason: String) -> Never {
    print("COULD NOT CHECK: \(reason)")
    exit(2)
}

/// Ends the process when the whole check takes too long, and says where it was.
enum Watchdog {
    /// Behind a lock because the main actor may be the thing that hangs.
    nonisolated private static let current = OSAllocatedUnfairLock(initialState: "starting")

    static var stage: String {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }

    static func start(seconds: Double) {
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: seconds)
            print("FAILED: still \(current.withLock { $0 }) after \(Int(seconds)) s")
            exit(1)
        }
    }
}

// MARK: - The app that plays

struct TonePlayer {
    private let app: NSRunningApplication
    private let log: URL

    static func open(_ path: String, log: URL, tones: [Double]) async -> TonePlayer {
        Watchdog.stage = "opening a tone player"
        try? FileManager.default.removeItem(at: log)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [log.path, "600"] + tones.map { String($0) }
        do {
            let app = try await NSWorkspace.shared.openApplication(
                at: URL(fileURLWithPath: path), configuration: configuration)
            let player = TonePlayer(app: app, log: log)
            for _ in 0..<100 where player.changes().isEmpty {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !player.changes().isEmpty else {
                giveUp("the tone never began: \((try? String(contentsOf: log, encoding: .utf8)) ?? "no log")")
            }
            // The first sample has been handed over; let it be heard.
            try await Task.sleep(for: .seconds(1))
            return player
        } catch {
            giveUp("cannot open the tone player: \(error)")
        }
    }

    var isRunning: Bool { kill(app.processIdentifier, 0) == 0 }

    func playNext() { kill(app.processIdentifier, SIGUSR1) }

    func quit() { kill(app.processIdentifier, SIGTERM) }

    /// When each tone began, in order.
    func changes() -> [Double] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            Double($0.prefix { $0 != " " }).map { $0 / 1e9 }
        }
    }
}

// MARK: - One recording

struct Take {
    let url: URL
    let tone: Double
    let nextTone: Double
    let previousTone: Double?
    let startPressed: Double
    let startReturned: Double
    let stopPressed: Double
    let stopReturned: Double
}

extension Take {
    /// How loud a tone may be, out of 0.25, before it counts as being there.
    private static let trace = 0.02

    /// What is in the file, and what is wrong with it.
    func check() -> (facts: String, problems: [String]) {
        let left: [Float], right: [Float]
        do {
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            guard format.sampleRate == 48000, format.channelCount == 2 else {
                return ("\(format)", ["not 48 kHz stereo"])
            }
            guard file.length > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
                return ("empty", ["there is no sound in it"])
            }
            try file.read(into: buffer)
            let frames = Int(buffer.frameLength)
            left = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: frames))
            right = Array(UnsafeBufferPointer(start: buffer.floatChannelData![1], count: frames))
        } catch {
            return ("unreadable", ["it does not open: \(error)"])
        }

        var problems: [String] = []
        let length = Double(left.count) / 48000
        let shortest = stopPressed - startReturned - 0.1
        let longest = stopReturned - startPressed + 0.1
        if length < shortest || length > longest {
            problems.append(String(format: "%.2f s long, not %.2f to %.2f s", length, shortest, longest))
        }
        guard let firstSound = left.firstIndex(where: { abs($0) > 0.02 }) else {
            return (String(format: "%.2f s", length), problems + ["it is silent"])
        }
        let silence = Double(firstSound) / 48000
        if silence > 0.1 { problems.append("the first \(milliseconds(silence)) are silent") }
        if zip(left, right).contains(where: { abs($0 - $1) > 0.01 }) {
            problems.append("the two channels are not the same")
        }

        // The next tone begins when Stop is pressed, so it may be in the end.
        let end = length - (stopReturned - stopPressed) - 0.1
        var gaps = 0
        var strongest: [Double: Double] = [:]
        for start in stride(from: firstSound, to: left.count - Tones.window, by: Tones.window / 4) {
            let time = Double(start) / 48000
            let isBeforeStop = time + Tones.windowLength < end
            if isBeforeStop, Tones.level(of: tone, in: left, at: start) < 0.2 { gaps += 1 }
            for foreign in (tones + [otherTone]) where foreign != tone {
                if foreign == nextTone, !isBeforeStop { continue }
                let level = Tones.level(of: foreign, in: left, at: start)
                if level > Self.trace, strongest[foreign, default: 0] <= Self.trace {
                    let origin = foreign == previousTone ? "the recording before"
                        : foreign == otherTone ? "another app" : "somewhere else"
                    problems.append("\(Int(foreign)) Hz from \(origin) at \(milliseconds(time))")
                }
                strongest[foreign] = max(level, strongest[foreign, default: 0])
            }
        }
        if gaps > 0 { problems.append("its own tone is missing or weak in \(gaps) places") }

        let steady = left[firstSound..<max(firstSound, Int(end * 48000))]
        let rises = zip(steady, steady.dropFirst()).count { $0 < 0 && $1 >= 0 }
        let pitch = steady.isEmpty ? 0 : Double(rises) * 48000 / Double(steady.count)
        if abs(pitch - tone) > tone * 0.01 { problems.append(String(format: "the pitch is %.0f Hz", pitch)) }

        return (String(
            format: "%.2f s, sound after %@, %.1f Hz, strongest other tone %.4f, start took %@, stop took %@",
            length, milliseconds(silence), pitch, strongest.values.max() ?? 0,
            milliseconds(startReturned - startPressed), milliseconds(stopReturned - stopPressed)), problems)
    }
}

/// How much of one tone is in a 20 ms piece of sound (the length of one buffer
/// from ScreenCaptureKit), as the amplitude it would have on its own.
nonisolated enum Tones {
    static let window = 960
    static let windowLength = Double(window) / 48000
    private static let shape = (0..<window).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(window)) }

    static func level(of hertz: Double, in samples: [Float], at start: Int) -> Double {
        var real = 0.0, imaginary = 0.0
        let step = 2 * Double.pi * hertz / 48000
        for offset in 0..<window {
            let sample = Double(samples[start + offset]) * shape[offset]
            real += sample * cos(step * Double(offset))
            imaginary += sample * sin(step * Double(offset))
        }
        return 4 * (real * real + imaginary * imaginary).squareRoot() / Double(window)
    }
}

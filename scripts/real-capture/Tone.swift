//
//  Tone.swift
//
//  A small app that plays one tone: Tone <log file> <seconds> <hertz>...
//  SIGUSR1 moves it on to the next tone in the list, and round again.
//
//  It has to be an app of its own, opened by the system: macOS counts a tool
//  started by the capture check as the check's own sound, and Home Rec leaves
//  its own sound out of a recording. It has a window because ScreenCaptureKit
//  lists only apps that have one.
//
//  Each tone is logged with the time its first sample was handed to the output,
//  on the clock the capture check uses.
//

import AppKit
import AVFoundation

let arguments = CommandLine.arguments
guard arguments.count >= 4, let seconds = Double(arguments[2]) else {
    FileHandle.standardError.write(Data("usage: Tone <log file> <seconds> <hertz>...\n".utf8))
    exit(64)
}
let tones = arguments.dropFirst(3).compactMap(Double.init)
FileManager.default.createFile(atPath: arguments[1], contents: nil)
let log = FileHandle(forWritingAtPath: arguments[1])

func report(_ line: String) {
    try? log?.write(contentsOf: Data((line + "\n").utf8))
}

// Never outlives the job step that opened it.
DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { exit(0) }

/// Which tone is wanted. An aligned word, written by the signal handler's queue
/// and read by the render callback; being one callback late changes nothing.
let wanted = UnsafeMutablePointer<Int>.allocate(capacity: 1)
wanted.initialize(to: 0)

let engine = AVAudioEngine()
let sampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
guard sampleRate > 0, let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
    report("no usable output device")
    exit(69)
}

nonisolated(unsafe) var phase = 0.0
nonisolated(unsafe) var playing = -1
let source = AVAudioSourceNode(format: format) { _, _, frameCount, buffers in
    let tone = wanted.pointee
    if tone != playing {
        playing = tone
        let now = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.global().async { report("\(now) \(tones[tone])") }
    }
    let step = 2 * Double.pi * tones[tone] / sampleRate
    let channels = UnsafeMutableAudioBufferListPointer(buffers)
    for frame in 0..<Int(frameCount) {
        let sample = Float(sin(phase) * 0.25)
        phase = (phase + step).truncatingRemainder(dividingBy: 2 * Double.pi)
        for channel in channels {
            channel.mData!.assumingMemoryBound(to: Float.self)[frame] = sample
        }
    }
    return noErr
}
engine.attach(source)
engine.connect(source, to: engine.mainMixerNode, format: format)
do {
    try engine.start()
} catch {
    report("could not play: \(error)")
    exit(69)
}

signal(SIGUSR1, SIG_IGN)
let next = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .global(qos: .userInteractive))
next.setEventHandler { wanted.pointee = (wanted.pointee + 1) % tones.count }
next.resume()

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(
    contentRect: NSRect(x: 100, y: 100, width: 200, height: 100),
    styleMask: [.titled], backing: .buffered, defer: false)
window.title = "Tone"
window.orderFrontRegardless()
app.run()

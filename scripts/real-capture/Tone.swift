//
//  Tone.swift
//
//  Plays one sine tone and nothing else: Tone <hertz> <seconds> [window].
//  With `window` it is an ordinary app with a small window, as a player is.
//
//  A process of its own, because Home Rec leaves its own sound out of a
//  recording (`excludesCurrentProcessAudio`). It prints one line when the
//  output has really asked for sound, so the caller knows the tone has begun.
//

import AppKit
import AVFoundation
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let arguments = CommandLine.arguments
guard arguments.count >= 3, let hertz = Double(arguments[1]), let seconds = Double(arguments[2]) else {
    print("usage: Tone <hertz> <seconds>")
    exit(64)
}

// A hung audio system must not keep the job alive.
DispatchQueue.global().asyncAfter(deadline: .now() + seconds + 10) {
    print("TONE gave up")
    exit(70)
}

let engine = AVAudioEngine()
let outputFormat = engine.outputNode.outputFormat(forBus: 0)
print("TONE output format: \(outputFormat.channelCount) ch, \(outputFormat.sampleRate) Hz")
guard outputFormat.channelCount > 0, outputFormat.sampleRate > 0,
      let format = AVAudioFormat(standardFormatWithSampleRate: outputFormat.sampleRate, channels: 2) else {
    print("TONE no usable output device")
    exit(69)
}

nonisolated(unsafe) var phase = 0.0
nonisolated(unsafe) var hasStarted = false
let step = 2 * Double.pi * hertz / format.sampleRate
let source = AVAudioSourceNode(format: format) { _, _, frameCount, buffers in
    let channels = UnsafeMutableAudioBufferListPointer(buffers)
    for frame in 0..<Int(frameCount) {
        let sample = Float(sin(phase) * 0.25)
        phase = (phase + step).truncatingRemainder(dividingBy: 2 * Double.pi)
        for channel in channels {
            channel.mData!.assumingMemoryBound(to: Float.self)[frame] = sample
        }
    }
    if !hasStarted {
        hasStarted = true
        DispatchQueue.global().async { print("TONE playing \(hertz) Hz") }
    }
    return noErr
}
engine.attach(source)
engine.connect(source, to: engine.mainMixerNode, format: format)
do {
    try engine.start()
} catch {
    print("TONE could not start: \(error)")
    exit(69)
}
DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { exit(0) }

if arguments.dropFirst(3).first == "window" {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = NSWindow(
        contentRect: NSRect(x: 100, y: 100, width: 200, height: 100), styleMask: [.titled],
        backing: .buffered, defer: false)
    window.title = "Tone"
    window.orderFrontRegardless()
    app.run()
} else {
    RunLoop.main.run()
}

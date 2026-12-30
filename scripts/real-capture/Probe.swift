//
//  Probe.swift
//
//  The smallest question: does macOS deliver sound to a process started here?
//  Prints facts, asks for nothing, and never waits without a limit.
//

import AVFoundation
import CoreAudio
import Foundation
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)

// Probe <hertz> [own] [bundle ID]: `own` also records this process's own sound,
// a bundle ID records that one app.
let expectedHertz = Double(CommandLine.arguments.dropFirst().first ?? "") ?? 440
let recordsOwnSound = CommandLine.arguments.contains("own")
let bundleID = CommandLine.arguments.dropFirst(2).first { $0.contains(".") }
nonisolated(unsafe) var stage = "starting"
DispatchQueue.global().asyncAfter(deadline: .now() + 40) {
    print("PROBE TIMEOUT while \(stage)")
    exit(75)
}

func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
    return status == noErr ? (value?.takeRetainedValue() as String? ?? "?") : "error \(status)"
}

func printOutputDevices() {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
    var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices)
    print("PROBE audio devices: \(devices.count)")
    for device in devices {
        var streams = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &bytes)
        print("PROBE   \(readString(device, kAudioObjectPropertyName)), output streams: \(bytes / 4)")
    }
    address.mSelector = kAudioHardwarePropertyDefaultOutputDevice
    var output = AudioObjectID(kAudioObjectUnknown)
    size = 4
    AudioObjectGetPropertyData(system, &address, 0, nil, &size, &output)
    print("PROBE default output: \(output == kAudioObjectUnknown ? "none" : readString(output, kAudioObjectPropertyName))")
}

final class Receiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "probe")
    var audioBuffers = 0
    var samples: [Float] = []

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        audioBuffers += 1
        try? buffer.withAudioBufferList { list, _ in
            guard let first = list.first, let data = first.mData else { return }
            samples.append(contentsOf: UnsafeBufferPointer(
                start: data.assumingMemoryBound(to: Float.self), count: Int(first.mDataByteSize) / 4))
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("PROBE stream stopped: \(error)")
    }
}

print("PROBE screen capture preflight: \(CGPreflightScreenCaptureAccess())")
printOutputDevices()

Task {
    do {
        stage = "asking for shareable content"
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        print("PROBE displays: \(content.displays.count), apps: \(content.applications.map(\.bundleIdentifier))")
        guard let display = content.displays.first else { exit(1) }

        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = !recordsOwnSound
        configuration.sampleRate = 48000
        configuration.channelCount = 2
        configuration.width = 100
        configuration.height = 100
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let receiver = Receiver()
        var filter = SCContentFilter(display: display, excludingWindows: [])
        if let bundleID {
            guard let app = content.applications.first(where: { $0.bundleIdentifier == bundleID }) else {
                print("PROBE ANSWER: no, \(bundleID) is not among the apps")
                exit(1)
            }
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        }
        let stream = SCStream(
            filter: filter,
            configuration: configuration, delegate: receiver)
        try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: DispatchQueue(label: "probe.screen"))
        try stream.addStreamOutput(receiver, type: .audio, sampleHandlerQueue: receiver.queue)
        stage = "starting the capture"
        try await stream.startCapture()
        stage = "capturing"
        try await Task.sleep(for: .seconds(4))
        stage = "stopping the capture"
        try await stream.stopCapture()

        let (count, samples) = receiver.queue.sync { (receiver.audioBuffers, receiver.samples) }
        let level = samples.isEmpty ? 0 : (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
        var crossings = 0
        for index in samples.indices.dropFirst() where samples[index - 1] < 0 && samples[index] >= 0 { crossings += 1 }
        let hertz = samples.isEmpty ? 0 : Double(crossings) / (Double(samples.count) / 48000)
        print("PROBE audio buffers: \(count), frames: \(samples.count), level: \(level), pitch: \(hertz) Hz")
        let heard = level > 0.01 && abs(hertz - expectedHertz) < 15
        print("PROBE ANSWER: \(heard ? "yes, the tone was captured" : "no")")
        exit(heard ? 0 : 1)
    } catch {
        print("PROBE ANSWER: no, failed while \(stage): \(error)")
        exit(1)
    }
}
RunLoop.main.run()

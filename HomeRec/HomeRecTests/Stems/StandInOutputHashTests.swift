//
//  StandInOutputHashTests.swift
//  HomeRecTests
//
//  The exact bits every stand-in gives on the CPU, as SHA-256 values printed
//  with `[standin-sha]` in front. A change to the engine that is meant to
//  change nothing prints the same lines before and after:
//
//      xcodebuild test … -only-testing:HomeRecTests/StandInOutputHashTests | grep standin-sha
//
//  On the Mac named in `StandInOutputHashValues` they must also be the values
//  kept there; elsewhere they are only printed. What must hold everywhere is
//  asserted everywhere: the same recording gives the same stems, bit for bit.
//

import CryptoKit
import Foundation
import Testing
@testable import HomeRec

@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct StandInOutputHashTests {

    private static let names = ["identity", "gains", "bands", "mixer", "nan"]

    /// The model's own outputs for one segment of seeded noise.
    @Test(arguments: names)
    func aPredictionIsTheSameBitForBit(name: String) async throws {
        func digest() async throws -> String {
            let runner = try await CoreMLSegmentRunner(compiledModelAt: StemFixtures.compiledStandIn(name),
                                                       computeUnits: .cpuOnly)
            try runner.withInputs { mix, spec in
                _ = mix.update(fromContentsOf: StemFixtures.noise(count: StemFixtures.mixCount, seed: 42, scale: 0.4, offset: 0.01))
                _ = spec.update(fromContentsOf: StemFixtures.noise(count: StemFixtures.specCount, seed: 43, scale: 3))
            }
            try await runner.predict(segment: 0)
            return try runner.withOutputs { specOut, waveOut in
                var hasher = SHA256()
                hasher.update(bufferPointer: UnsafeRawBufferPointer(specOut))
                hasher.update(bufferPointer: UnsafeRawBufferPointer(waveOut))
                return Self.hex(hasher.finalize())
            }
        }
        let first = try await digest()
        Self.report("prediction \(name)", first)
        #expect(try await digest() == first)
    }

    /// A whole recording through the engine: both passes, the STFT, the model,
    /// the overlap-add and the resamplers (none at 44.1 kHz).
    @Test(arguments: names, [44_100.0, 48_000.0])
    func aSplitIsTheSameBitForBit(name: String, sampleRate: Double) async throws {
        let directory = try StemFixtures.makeTemporaryDirectory("standin-sha")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await EngineFixtures.writeMix(.wav, sampleRate: sampleRate, frames: Int(sampleRate * 3.1), in: directory,
                                              signal: EngineFixtures.offsetAndSwelling(sampleRate: sampleRate))
        let request = try EngineFixtures.request(for: url, outputGain: 0.7)
        let engine = try await EngineFixtures.engine(name)

        func digest() async throws -> String {
            let stems = try await EngineFixtures.collect(engine.separate(request), engine: engine, request: request).stems
            var hasher = SHA256()
            for stem in engine.stems {
                for channel in try #require(stems[stem]) {
                    channel.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                }
            }
            return Self.hex(hasher.finalize())
        }
        let first = try await digest()
        Self.report("split \(name) \(Int(sampleRate))", first)
        #expect(try await digest() == first)
    }

    /// A Mac that isn't the one the values belong to has nothing to be held to.
    @Test func onlyTheMacTheValuesBelongToIsHeldToThem() {
        typealias Values = StandInOutputHashValues
        #expect(Values.values.count == 15)
        #expect(Values.values.values.allSatisfy { $0.count == 64 })
        #expect(Values.values.keys.allSatisfy { Values.expected($0, on: Values.machine) != nil })
        for change: WritableKeyPath<Values.Machine, String> in [\.mac, \.system, \.xcode] {
            var other = Values.machine
            other[keyPath: change] = "another"
            #expect(Values.values.keys.allSatisfy { Values.expected($0, on: other) == nil })
        }
    }

    private static func report(_ name: String, _ digest: String, sourceLocation: SourceLocation = #_sourceLocation) {
        print("[standin-sha] \(name) \(digest)")
        if let expected = StandInOutputHashValues.expected(name) {
            #expect(digest == expected, "\(name) changed", sourceLocation: sourceLocation)
        } else {
            print("[standin-machine] \(name) not compared: this is \(StandInOutputHashValues.Machine.current)")
        }
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

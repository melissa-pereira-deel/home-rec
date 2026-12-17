//
//  SeparationEngineContractTests.swift
//  HomeRecTests
//
//  The value types every engine, queue and writer item compiles against. These
//  pin the parts of the seam that are easy to loosen by accident: which stem
//  names are allowed into file names, how a malformed block is refused, and
//  how the queue is told to treat each failure.
//

import Testing
import Foundation
@testable import HomeRec

/// Compiles only if `T` is `Sendable`. The seam's whole point is that nothing
/// non-Sendable (`AVAudioPCMBuffer`, `MLMultiArray`) crosses it.
private func assertSendable<T: Sendable>(_: T.Type) {}

struct SeparationEngineContractTests {

    // MARK: StemKind

    @Test(arguments: ["vocals", "a", "piano-2", "lead_vox", "0", String(repeating: "x", count: 32)])
    func stemKindAcceptsFileNameSafeNames(_ name: String) throws {
        let stem = try #require(StemKind(rawValue: name))
        #expect(stem.rawValue == name)
        #expect(stem.description == name)
    }

    @Test(arguments: [
        "", "Vocals", "lead vox", "-drums", "_bass", "bass/", "a.b", "voc:als",
        "caf\u{E9}", "\u{0430}", String(repeating: "x", count: 33),
    ])
    func stemKindRejectsNamesUnsafeForFiles(_ name: String) {
        #expect(StemKind(rawValue: name) == nil)
    }

    @Test func standardSetIsTheFourV1StemsInPresentationOrder() {
        #expect(StemKind.standardSet.map(\.rawValue) == ["vocals", "drums", "bass", "other"])
        #expect(Set(StemKind.standardSet).count == StemKind.standardSet.count)
    }

    @Test func stemKindEqualityAndOrderingFollowTheName() throws {
        #expect(StemKind(rawValue: "vocals") == .vocals)
        #expect(StemKind(rawValue: "drums") != .vocals)
        #expect(StemKind.standardSet.sorted().map(\.rawValue) == ["bass", "drums", "other", "vocals"])
        let piano = try #require(StemKind(rawValue: "piano"))
        #expect(([piano] + StemKind.standardSet).sorted() == [.bass, .drums, .other, piano, .vocals])
    }

    @Test func stemKindCodesAsItsBareNameAndRefusesUnsafeOnes() throws {
        let data = try JSONEncoder().encode([StemKind.vocals, .other])
        #expect(String(decoding: data, as: UTF8.self) == #"["vocals","other"]"#)
        #expect(try JSONDecoder().decode([StemKind].self, from: data) == [.vocals, .other])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([StemKind].self, from: Data(#"["../vocals"]"#.utf8))
        }
    }

    // MARK: Model identity

    @Test func modelIDPrintsAsIdAtVersion() {
        #expect(SeparationModelID(id: "htdemucs", version: "4.1").description == "htdemucs@4.1")
    }

    // MARK: StemBlock

    @Test func blockDerivesItsShapeFromTheSamples() throws {
        let block = try #require(StemBlock(
            startFrame: 100,
            sampleRate: 44_100,
            samples: [.vocals: [[1, 2, 3], [4, 5, 6]], .bass: [[0, 0, 0], [0, 0, 0]]]
        ))
        #expect(block.frameCount == 3)
        #expect(block.channelCount == 2)
        #expect(block.endFrame == 103)
        #expect(block.stems == [.vocals, .bass])
        #expect(block.samples[.vocals]?[1][2] == 6)
    }

    @Test func blockRefusesShapesAConsumerCouldMisindex() {
        let ok: [[Float]] = [[0, 0], [0, 0]]
        // Each case breaks exactly one rule.
        #expect(StemBlock(startFrame: 0, sampleRate: 48_000, samples: [:]) == nil)
        #expect(StemBlock(startFrame: 0, sampleRate: 48_000, samples: [.vocals: []]) == nil)
        #expect(StemBlock(startFrame: 0, sampleRate: 48_000, samples: [.vocals: [[], []]]) == nil)
        #expect(StemBlock(startFrame: 0, sampleRate: 48_000, samples: [.vocals: [[0, 0], [0]]]) == nil)
        #expect(StemBlock(startFrame: 0, sampleRate: 48_000, samples: [.vocals: ok, .bass: [[0, 0]]]) == nil)
        #expect(StemBlock(startFrame: 0, sampleRate: 48_000, samples: [.vocals: ok, .bass: [[0], [0]]]) == nil)
        #expect(StemBlock(startFrame: -1, sampleRate: 48_000, samples: [.vocals: ok]) == nil)
        #expect(StemBlock(startFrame: 0, sampleRate: 0, samples: [.vocals: ok]) == nil)
        #expect(StemBlock(startFrame: 0, sampleRate: 48_000, samples: [.vocals: ok, .bass: ok]) != nil)
    }

    // MARK: Errors

    @Test func everyErrorHasTheDispositionTheQueueActsOn() {
        let expected: [(SeparationError, SeparationError.Disposition)] = [
            (.inputUnreadable, .skip),
            (.inputChanged, .retryable),
            (.unsupportedInput("mono"), .skip),
            (.silentInput, .skip),
            (.modelUnavailable, .fatal),
            (.modelContractMismatch, .fatal),
            (.inferenceFailed(segment: 3), .retryable),
            (.nonFiniteOutput(segment: 3), .retryable),
            (.resamplingFailed, .skip),
            (.busy, .retryable),
        ]
        for (error, disposition) in expected {
            #expect(error.disposition == disposition, "\(error)")
        }
    }

    @Test func errorsCompareByCaseAndPayload() {
        #expect(SeparationError.inferenceFailed(segment: 1) == .inferenceFailed(segment: 1))
        #expect(SeparationError.inferenceFailed(segment: 1) != .inferenceFailed(segment: 2))
        #expect(SeparationError.inferenceFailed(segment: 1) != .nonFiniteOutput(segment: 1))
    }

    // MARK: Sendable

    @Test func everyTypeCrossingTheSeamIsSendable() {
        assertSendable(StemKind.self)
        assertSendable(SeparationModelID.self)
        assertSendable(SeparationRequest.self)
        assertSendable(StemBlock.self)
        assertSendable(SeparationPhase.self)
        assertSendable(SeparationEvent.self)
        assertSendable(SeparationError.self)
        assertSendable(SeparationRun.self)
        assertSendable(SeparationRun.Termination.self)
        assertSendable((any SeparationEngine).self)
    }
}

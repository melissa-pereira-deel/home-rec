//
//  StemRenderPerformerTests.swift
//  HomeRecTests
//
//  The seam between the runner and the render job, with the fake engine: the
//  writer's errors reach the runner's classifier with the disposition the
//  writer meant, the engine's errors and cancellation pass through unwrapped,
//  the chosen gain and the progress are reported as they happen, a known gain
//  skips the measuring pass, and the job's id seeds the dither.
//
//  The real engine, the real runner and the commit are in
//  `StemPipelineIntegrationTests`.
//

import Testing
import Foundation
import os
@testable import HomeRec

struct StemRenderPerformerTests {

    // MARK: Fixtures

    /// Drums at 3.2 × a 0.5 sine: the measuring pass peaks at 1.6.
    private static var clippingScript: FakeSeparationEngine.Script {
        var script = FakeSeparationEngine.Script()
        script.gains = [.vocals: 0.4, .drums: 3.2, .bass: 0.2, .other: 0.1]
        script.blockFrames = 2_000
        return script
    }

    /// A work item as the runner builds one: request from the mix, the layout's
    /// folder created and empty, `outputGain = knownGain ?? 1`.
    private static func work(
        in directory: URL,
        engine: any SeparationEngine,
        frames: Int64 = 10_000,
        format: AudioFormat = .wav,
        jobID: UUID = UUID(),
        knownGain: Float? = nil
    ) throws -> StemAttemptWork {
        var request = StemRenderFixtures.request(mixIn: directory, frames: frames)
        request.outputGain = knownGain ?? 1
        let layout = try StemRenderFixtures.layout(for: request, format: format, stems: engine.stems)
        return StemAttemptWork(jobID: jobID, engine: engine, request: request, layout: layout, knownGain: knownGain)
    }

    /// Collects reports in order, each with the number of engine runs started
    /// when it arrived.
    private final class Reports: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: [(report: StemAttemptReport, runs: Int)]())
        let engine: FakeSeparationEngine

        init(_ engine: FakeSeparationEngine) { self.engine = engine }

        var sink: @Sendable (StemAttemptReport) -> Void {
            { [self] report in
                let runs = engine.runsStarted
                state.withLock { $0.append((report, runs)) }
            }
        }

        var all: [(report: StemAttemptReport, runs: Int)] { state.withLock { $0 } }
        var gains: [(gain: Float, runs: Int)] {
            all.compactMap { if case .gainChosen(let gain) = $0.report { (gain, $0.runs) } else { nil } }
        }
        var progress: [Double] {
            all.compactMap { if case .progress(let value) = $0.report { value } else { nil } }
        }
    }

    // MARK: Error mapping

    struct WriterErrorCase: Sendable, CustomTestStringConvertible {
        let error: StemWriterError
        let result: StemAttemptResult
        let reason: String
        var testDescription: String { "\(error)" }
    }

    /// Exhaustive over `StemWriterError`: a new case fails to compile in
    /// `attemptError(for:)` before it can reach this table unclassified.
    static let writerErrors: [WriterErrorCase] = [
        .init(error: .writeFailed, result: .failed(.writeFailed), reason: "write"),
        .init(error: .verificationFailed, result: .failed(.writeFailed), reason: "write"),
        .init(error: .insufficientSpace(requiredBytes: 123_456), result: .failed(.insufficientSpace(requiredBytes: 123_456)), reason: "space"),
        .init(error: .malformedOutput, result: .failed(.engine), reason: "engine"),
        .init(error: .exceedsWAVSizeLimit, result: .skipped(.ineligible), reason: "ineligible"),
    ]

    @Test(arguments: writerErrors)
    func eachWriterErrorReachesTheRunnerWithTheWritersOwnDisposition(_ row: WriterErrorCase) {
        let mapped = StemRenderPerformer.attemptError(for: row.error)
        #expect(mapped is StemAttemptError)
        let (result, reason) = StemAttemptEnding.classify(mapped)
        #expect(result == row.result)
        #expect(reason == row.reason)
        // The same disposition the writer itself declares.
        let declared: StemAttemptResult = row.error.failure.map { .failed($0) } ?? .skipped(.ineligible)
        #expect(result == declared)
    }

    @Test func cancellationAndEngineErrorsPassThroughUnwrappedAndAnythingElseIsAWriteFailure() {
        #expect(StemRenderPerformer.attemptError(for: CancellationError()) is CancellationError)
        let engineErrors: [SeparationError] = [.silentInput, .inputChanged, .nonFiniteOutput(segment: 3), .busy]
        for error in engineErrors {
            #expect(StemRenderPerformer.attemptError(for: error) as? SeparationError == error)
        }
        struct Unexpected: Error {}
        #expect(StemRenderPerformer.attemptError(for: Unexpected()) as? StemAttemptError == .writeFailed)
    }

    // MARK: Errors through a real perform

    @Test func anEngineFailureMidRunIsThrownUnwrappedAndLeavesTheFolderEmpty() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-engine")
        defer { StemLayoutFixtures.remove(directory) }
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 1_000
        script.failure = .init(block: 4, error: .nonFiniteOutput(segment: 4))
        let engine = FakeSeparationEngine(script: script)
        let work = try Self.work(in: directory, engine: engine)

        await #expect(throws: SeparationError.nonFiniteOutput(segment: 4)) {
            _ = try await StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace).perform(work) { _ in }
        }
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
        #expect(await StemRenderFixtures.engineAcceptsNewRun(engine))
    }

    @Test func theDiskGuardIsInsufficientSpaceWithTheJobsEstimate() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-space")
        defer { StemLayoutFixtures.remove(directory) }
        let engine = FakeSeparationEngine()
        let work = try Self.work(in: directory, engine: engine, format: .flac)
        let estimate = work.layout.estimatedBytes(frames: work.request.frameCount, channelCount: 2)

        await #expect(throws: StemAttemptError.insufficientSpace(requiredBytes: estimate)) {
            _ = try await StemRenderPerformer(availableBytes: { _ in 0 }).perform(work) { _ in }
        }
        #expect(engine.runsStarted == 0)
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
    }

    @Test func anEncoderFailureIsAWriteFailure() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-write")
        defer { StemLayoutFixtures.remove(directory) }
        let engine = FakeSeparationEngine()
        let work = try Self.work(in: directory, engine: engine)
        let performer = StemRenderPerformer(
            availableBytes: StemRenderFixtures.plentyOfSpace,
            encoderFactory: ScriptedStemEncoder.factory(firstEncoder: .init(failWrite: 1))
        )

        await #expect(throws: StemAttemptError.writeFailed) {
            _ = try await performer.perform(work) { _ in }
        }
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
    }

    @Test func malformedEngineOutputIsTheEnginesFailure() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-malformed")
        defer { StemLayoutFixtures.remove(directory) }
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 1_000
        let engine = FakeSeparationEngine(script: script) { request, start, frames in
            let mix = FakeSeparationEngine.syntheticMix(request, startFrame: start, frameCount: frames)
            return start >= 3_000 ? mix.map { $0.map { _ in Float.infinity } } : mix
        }
        let work = try Self.work(in: directory, engine: engine)

        do {
            _ = try await StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace).perform(work) { _ in }
            Issue.record("expected a failure")
        } catch {
            #expect(error as? StemAttemptError == .malformedOutput)
            #expect(StemAttemptEnding.classify(error).result == .failed(.engine))
        }
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
    }

    @MainActor
    @Test func cancellationIsThrownAsCancellationAndFreesTheEngine() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-cancel")
        defer { StemLayoutFixtures.remove(directory) }
        var script = FakeSeparationEngine.Script()
        script.blockFrames = 1_000
        let engine = FakeSeparationEngine(script: script)
        engine.park(beforeBlock: 3)
        let work = try Self.work(in: directory, engine: engine)

        let task = Task {
            try await StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace).perform(work) { _ in }
        }
        await waitUntil("the run to park") { engine.isParked }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(engine.ended == [.cancelled])
        #expect(StemRenderFixtures.leavesOnlyAnEmptyTemporaryFolder(in: directory))
    }

    // MARK: Reports and gains

    /// The gain is reported once, between the measuring pass and the re-run,
    /// so a pause during the re-run still leaves it with the queue.
    @Test func theChosenGainIsReportedBeforeTheReRunAndProgressNeverGoesDown() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-gain")
        defer { StemLayoutFixtures.remove(directory) }
        let engine = FakeSeparationEngine(script: Self.clippingScript)
        let reports = Reports(engine)
        let work = try Self.work(in: directory, engine: engine)

        let output = try await StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace)
            .perform(work, report: reports.sink)

        #expect(engine.runsStarted == 2)
        let gains = reports.gains
        #expect(gains.count == 1)
        #expect(gains.first?.gain == output.outputGain)
        #expect(gains.first?.runs == 1, "reported before the re-run started")
        #expect(output.outputGain < 1)

        let progress = reports.progress
        #expect(progress.first == 0)
        #expect(progress.last == 1)
        #expect(progress == progress.sorted())
        #expect(progress.filter { $0 == 1 }.count == 1)
        #expect(output.prepared.layout == work.layout)
    }

    @Test func aKnownGainSkipsTheMeasuringPassAndIsNotReportedAgain() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-known")
        defer { StemLayoutFixtures.remove(directory) }
        let engine = FakeSeparationEngine(script: Self.clippingScript)
        let reports = Reports(engine)
        let work = try Self.work(in: directory, engine: engine, knownGain: 0.5)

        let output = try await StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace)
            .perform(work, report: reports.sink)

        #expect(engine.runsStarted == 1)
        #expect(output.outputGain == 0.5)
        #expect(output.clampedSamples == 0)
        #expect(reports.gains.isEmpty)
    }

    /// A known gain that still clips is clamped, and the count reaches the
    /// runner for the `stems.done clamped=` field.
    @Test func clampedSamplesReachTheOutput() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-clamp")
        defer { StemLayoutFixtures.remove(directory) }
        let engine = FakeSeparationEngine(script: Self.clippingScript)
        let work = try Self.work(in: directory, engine: engine, knownGain: 0.9)

        let output = try await StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace).perform(work) { _ in }

        #expect(engine.runsStarted == 1)
        #expect(output.clampedSamples > 0)
    }

    /// For the `stems.done runs=` field.
    @Test("The runner learns how often the engine went through the recording", arguments: [(false, 1), (true, 2)])
    func engineRunsReachTheOutput(clips: Bool, runs: Int) async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-runs")
        defer { StemLayoutFixtures.remove(directory) }
        let engine = clips ? FakeSeparationEngine(script: Self.clippingScript) : FakeSeparationEngine()
        let work = try Self.work(in: directory, engine: engine)
        let output = try await StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace).perform(work) { _ in }
        #expect(engine.runsStarted == runs)
        #expect(output.engineRuns == runs)
    }

    // MARK: Dither seed

    /// The dither is seeded by the job: the same job writes the same bytes on
    /// every attempt (and the same as the job seeded by hand), another job
    /// writes different noise.
    @Test func theJobsIDSeedsTheDither() async throws {
        let directory = try StemLayoutFixtures.makeDirectory("perform-seed")
        defer { StemLayoutFixtures.remove(directory) }
        let job = UUID()
        let performer = StemRenderPerformer(availableBytes: StemRenderFixtures.plentyOfSpace)

        func bytes(jobID: UUID, in label: String) async throws -> [StemKind: Data] {
            let folder = directory.appendingPathComponent(label, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let work = try Self.work(in: folder, engine: FakeSeparationEngine(), jobID: jobID)
            let output = try await performer.perform(work) { _ in }
            var result: [StemKind: Data] = [:]
            for stem in work.layout.stems {
                result[stem] = try Data(contentsOf: output.prepared.layout.temporaryFileURL(for: stem))
            }
            return result
        }

        let first = try await bytes(jobID: job, in: "first")
        let again = try await bytes(jobID: job, in: "again")
        let other = try await bytes(jobID: UUID(), in: "other")
        #expect(first == again)
        for stem in StemKind.standardSet {
            #expect(first[stem] != other[stem], "\(stem)")
        }

        // Exactly the seed the render job documents.
        let folder = directory.appendingPathComponent("by-hand", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let request = StemRenderFixtures.request(mixIn: folder, frames: 10_000)
        let layout = try StemRenderFixtures.layout(for: request, format: .wav)
        _ = try await StemRenderJob(engine: FakeSeparationEngine(), availableBytes: StemRenderFixtures.plentyOfSpace)
            .run(request, layout: layout, ditherSeed: TPDFDither.seed(forJob: job))
        for stem in layout.stems {
            #expect(try Data(contentsOf: layout.temporaryFileURL(for: stem)) == first[stem], "\(stem)")
        }
    }
}

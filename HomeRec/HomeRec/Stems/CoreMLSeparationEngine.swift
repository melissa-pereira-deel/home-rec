//
//  CoreMLSeparationEngine.swift
//  HomeRec
//
//  The Core ML backend of `SeparationEngine` (BL-189f4): two passes over the
//  mix, streamed, with memory that does not depend on the take's length.
//
//  Pass 1 reads the mix once for whole-track statistics (Demucs normalises the
//  whole track by its mono mean and standard deviation before cutting it into
//  segments; another family may want it at a set loudness). Pass 2 reads it
//  again and runs the model one segment per pull, overlap-adding the segments
//  into a ring that is emptied as fast as segments finalise it. The work itself
//  lives in `CoreMLSeparationJob`; this actor owns one job at a time and the
//  busy rule around it.
//
//  Why an actor on its own serial queue (review ruling #7): a segment is
//  seconds of STFT, Core ML and overlap-add work. On the cooperative pool that
//  would hold one of its few threads for the whole segment, which the take's
//  own async work (and everything else in the app) would then queue behind.
//  The actor runs on a dispatch queue at `.utility` instead, and awaits Core
//  ML's async prediction, so the pool is never blocked and the engine never
//  raises its own priority.
//
//  Why the model is loaded only after pass 1 (R-PAUSE, ruling #16): a silent
//  take, a changed file or a cancellation found during pass 1 must cost no
//  model load, and loading is itself a unit that must not start after a pause.
//  The loaded model, the reader and every buffer belong to the run and are
//  released in its `onTermination`, so a paused job holds no memory.
//

import CoreML
import Foundation

/// Separates a mix with a Core ML model that meets a `StemModelContract`.
///
/// Construct it with the model's parsed contract and a way to load the model;
/// loading happens once per run, after the statistics pass. The engine never
/// compiles or downloads anything and never writes to disk: it only reads the
/// mix, with `AVAudioFile(forReading:)`.
actor CoreMLSeparationEngine: SeparationEngine {

    /// Produces a loaded model for one run. `sending` because the run's
    /// segment runner keeps it, confined to this actor, until the run ends.
    /// Errors other than `SeparationError` and cancellation are reported as
    /// `SeparationError.modelUnavailable`.
    typealias ModelLoader = @Sendable () async throws -> sending MLModel

    /// The prediction call, for tests that must hold a prediction open or
    /// observe where it runs. Production passes nil and Core ML is called
    /// directly. It runs on the engine's executor, like the call it replaces.
    typealias PredictionCall = @Sendable (_ input: any MLFeatureProvider, _ options: MLPredictionOptions)
        async throws -> any MLFeatureProvider

    /// The label of the queue every engine runs on, so a test can tell it
    /// apart from the cooperative pool.
    nonisolated static let executorLabel = "com.mdebritto.HomeRec.stems.engine"

    nonisolated let model: SeparationModelID
    nonisolated let stems: [StemKind]
    /// The contract the model was checked against at install; a loaded model
    /// that declares anything else is refused.
    nonisolated let contract: StemModelContract
    /// The DSP geometry, built from the contract's geometry and validated.
    nonisolated let spectrogramConfig: SpectrogramConfig

    private nonisolated let executorQueue: DispatchSerialQueue

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    private let loadModel: ModelLoader
    private let predictionCall: PredictionCall?
    /// The run that is busy, from its first pull until its `onTermination`.
    private var active: (id: UUID, job: CoreMLSeparationJob)?
    /// What the last run that started did, kept after its cleanup. For tests
    /// and diagnostics; it holds no audio and no model.
    private(set) var lastRunReport: RunReport?

    /// - Throws: `SeparationError.modelContractMismatch` if the contract's
    ///   geometry can't be run by the DSP (see `SpectrogramConfig.validate()`)
    ///   or the model's rate isn't one the resampler supports.
    init(
        model: SeparationModelID,
        contract: StemModelContract,
        loadModel: @escaping ModelLoader,
        predictionCall: PredictionCall? = nil
    ) throws {
        let config = Self.spectrogramConfig(for: contract.geometry)
        do {
            try config.validate()
        } catch {
            throw SeparationError.modelContractMismatch
        }
        let rate = contract.geometry.sampleRate
        guard rate == rate.rounded(),
              StreamingResampler.supportedSampleRates.contains(Int(rate)),
              contract.geometry.audioChannels == 2,
              !contract.sources.isEmpty
        else { throw SeparationError.modelContractMismatch }

        self.model = model
        self.contract = contract
        spectrogramConfig = config
        stems = Self.presentationOrder(contract.sources)
        self.loadModel = loadModel
        self.predictionCall = predictionCall
        executorQueue = DispatchSerialQueue(
            label: Self.executorLabel,
            qos: .utility,
            // Core ML and AVFoundation autorelease; drain per job so a
            // released model or reader really goes when the run ends.
            autoreleaseFrequency: .workItem
        )
    }

    /// Loads a compiled model with the production configuration, for the
    /// installer and for tests. The installer may substitute its own loader
    /// (with a recompile-once policy); the engine doesn't care which.
    nonisolated static func loader(compiledModelAt url: URL, computeUnits: StemComputeUnits) -> ModelLoader {
        {
            do {
                return try await MLModel.load(contentsOf: url,
                                              configuration: CoreMLSegmentRunner.configuration(computeUnits))
            } catch {
                throw SeparationError.modelUnavailable
            }
        }
    }

    /// The DSP configuration for a model's geometry, field by field. The two
    /// types are kept separate (the contract describes a model, the
    /// configuration drives the DSP), and a test ties their fields together.
    nonisolated static func spectrogramConfig(for geometry: StemModelGeometry) -> SpectrogramConfig {
        SpectrogramConfig(
            sampleRate: geometry.sampleRate,
            segmentFrames: geometry.segmentFrames,
            overlap: geometry.overlap,
            transitionPower: geometry.transitionPower,
            nfft: geometry.nfft,
            hop: geometry.hop,
            framing: geometry.framing,
            sourceCount: geometry.sourceCount,
            audioChannels: geometry.audioChannels
        )
    }

    /// The app's presentation order for the stems it knows, then any others
    /// in the model's order. Stems are always mapped to model outputs by name.
    nonisolated static func presentationOrder(_ sources: [StemKind]) -> [StemKind] {
        let known = StemKind.standardSet.filter(sources.contains)
        return known + sources.filter { !known.contains($0) }
    }

    // MARK: - SeparationEngine

    nonisolated func separate(_ request: SeparationRequest) -> SeparationRun {
        let id = UUID()
        return SeparationRun(
            produce: { try await self.produce(run: id, request: request) },
            onTermination: { termination in await self.end(run: id, termination) }
        )
    }

    // MARK: - Runs

    /// True when no run is busy.
    var isIdle: Bool { active == nil }

    private func produce(run id: UUID, request: SeparationRequest) async throws -> SeparationEvent? {
        if active == nil {
            // The first pull of a run claims the engine. A later pull of the
            // same run finds its own job; any other run is refused below
            // without touching the active one.
            active = (id, CoreMLSeparationJob(
                request: request,
                contract: contract,
                config: spectrogramConfig,
                stems: stems,
                loadModel: loadModel,
                predictionCall: predictionCall
            ))
        }
        guard let current = active, current.id == id else { throw SeparationError.busy }
        let event = try await current.job.next()
        // The actor was free during the awaits inside `next`. Only this run's
        // own termination can clear `active`, and it can't run while this
        // pull is in flight, so this only guards against a future change.
        guard active?.id == id else { throw CancellationError() }
        return event
    }

    private func end(run id: UUID, _ termination: SeparationRun.Termination) {
        // A run refused with `.busy`, or never pulled, owns nothing here.
        guard let current = active, current.id == id else { return }
        active = nil
        lastRunReport = current.job.close(termination)
    }
}

// MARK: - Report

extension CoreMLSeparationEngine {

    /// What one run did, recorded when its cleanup ran.
    struct RunReport: Sendable, Equatable {
        enum Ending: Sendable, Equatable { case finished, failed, cancelled, abandoned }

        var ending: Ending
        /// Model loads (0 or 1): none for a silent, changed or early-cancelled take.
        var modelLoads = 0
        /// Predictions started, retries included.
        var predictions = 0
        /// Outputs that Core ML returned in arrays of its own, so that they had
        /// to be copied in: every one for a staged model, none otherwise.
        var outputCopies = 0
        var segmentsCompleted = 0
        var segmentCount = 0
        /// Frames of every stem delivered in blocks.
        var framesDelivered: Int64 = 0
        /// Nil until pass 1 built its resampler.
        var inputResamplerIsIdentity: Bool?
        /// Fixed capacities, in frames per channel, of the input window and
        /// the per-stem output ring; 0 if pass 2 never started.
        var inputRingCapacity = 0
        var outputRingCapacity = 0
        /// Floats of STFT scratch held, and how often it had to grow after
        /// it was reserved for the segment length (must stay 0).
        var spectrogramScratchCapacity = 0
        var spectrogramScratchGrowth = 0
    }
}

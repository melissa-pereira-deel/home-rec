//
//  ModelInstaller.swift
//  HomeRec
//
//  Turns a model archive into an installed, warmed model, and loads installed
//  models for the engine. `ModelManager` decides when; this does the work.
//
//  One path for every source, in order:
//
//      verify    size and SHA-256 of `staging/archive.aar`
//      extract   into a folder of its own, then `staging/model.mlpackage`
//      compile   `staging/model.mlmodelc`
//      validate  the compiled model's declared contract, without loading it
//      commit    the receipt, then one atomic rename to `<id>/<version>`
//      warm      load at the installed path and run one prediction
//
//  A download was already verified while it streamed. It is verified again
//  because it may then have waited hours on disk for a take to end, and
//  because a source that could skip a step would be a second path to test.
//
//  Why warm after the commit: Core ML keeps its specialised copy of a model
//  under the path it was loaded from. A model warmed in staging is cold again
//  once renamed, and the first job would pay for it. So nothing is loaded in
//  staging at all: the contract is read from the compiled model's own
//  description, and the first load happens where the model will live.
//
//  Beside a take. Every step that costs anything waits for `ModelInstallGate`.
//  Reading, hashing and unpacking also ask between megabytes and stop when a
//  take starts; the partial result is dropped, the archive kept, and the step
//  starts over after the take. A Core ML call (compile, load, predict) can't
//  be interrupted: one that had begun runs to its end at utility priority, and
//  nothing after it starts until the take is over. A model that finished
//  loading as a take began is let go, not held in memory until the take ends.
//
//  A model that won't load is never deleted: the reason may be a busy Mac or a
//  full disk, and the files are a download of 100 MB or more. It is set aside
//  until the next launch. Only proof that the files are wrong deletes them.
//  NaN is that proof the first time a model runs, and not after: files that
//  were verified and have worked since don't go bad, so a model that returns
//  it after an OS update is set aside too.
//
//  Threading. An actor on its own serial dispatch queue, like the engine: the
//  file work here blocks for up to a second at a time, which must happen
//  neither on the main actor nor on one of the concurrency pool's few threads.
//  Callers run it from a utility-priority task, so Core ML inherits that.
//

import CoreML
import CryptoKit
import Foundation

// MARK: - What is installed, from where, and why not

/// An installed model and the contract it was validated against: everything
/// needed to build an engine for it without loading it.
nonisolated struct ReadyStemModel: Equatable, Sendable {
    let installed: InstalledModel
    let contract: StemModelContract

    /// Nil when the receipt doesn't carry a contract of one of `families`.
    init?(_ installed: InstalledModel, families: [StemModelFamily] = StemModelFamily.shipped) {
        guard let metadata = installed.receipt.contractMetadata,
              let contract = try? StemModelContract(metadata: metadata, families: families),
              contract.id == installed.contract else { return nil }
        self.installed = installed
        self.contract = contract
    }

    var modelID: SeparationModelID { SeparationModelID(id: installed.id, version: installed.version) }
    /// `"<id>@<version>"`, for logs and support reports.
    var reference: String { installed.reference }
    var compiledURL: URL { installed.compiledURL }
}

/// A converted model archive a developer already has on this Mac.
///
/// It has no catalog entry, so nothing here comes from one: the developer
/// supplies the file and its SHA-256 (`shasum -a 256 model.aar`), the size caps
/// are fixed, the contract and version are read from the model itself, and it
/// installs under an id of its own, so it can never be taken for a catalog
/// model and replaces only the local model before it.
nonisolated struct LocalModelArchive: Equatable, Sendable {
    /// The id every local model is installed under.
    static let modelID = "local"
    static let maxArchiveBytes: Int64 = 1 << 30
    static let maxInstalledBytes: Int64 = 2 << 30

    let url: URL
    /// Lowercase hex.
    let expectedSHA256: String

    init(url: URL, expectedSHA256: String) {
        self.url = url
        self.expectedSHA256 = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The model's own version string when it can name a folder and fits in a
    /// log value beside the id, otherwise the start of the archive's digest.
    func version(embedded: String?) -> String {
        if let embedded, ModelStore.isSafePathComponent(embedded),
           StemsLogEvent.isValidValue("\(Self.modelID)@\(embedded)") { return embedded }
        return "sha-\(expectedSHA256.prefix(12))"
    }
}

extension InstalledModel {
    /// Whether this model's warm-up has been begun before, on any macOS.
    /// False between a commit and its first warm-up, also when the app quit in
    /// between: such a model has never shown that it works.
    nonisolated var hasBeenWarmed: Bool { receipt.warmedOnOSBuild != nil }
}

/// Where a staged archive came from, and so what it must turn out to be.
nonisolated enum ModelArchiveOrigin: Equatable, Sendable {
    case catalog(ModelEntry)
    case local(LocalModelArchive)

    var expectedSHA256: String {
        switch self {
        case .catalog(let entry): entry.archiveSHA256
        case .local(let archive): archive.expectedSHA256
        }
    }

    /// The archive's exact size, where one is pinned.
    var exactArchiveBytes: Int64? {
        switch self {
        case .catalog(let entry):
            #if DEBUG
            // The example's size is for show: another file stands in for it.
            if entry.id == StemsExampleModel.id { return nil }
            #endif
            return entry.archiveBytes
        case .local: return nil
        }
    }

    var maxArchiveBytes: Int64 { exactArchiveBytes ?? LocalModelArchive.maxArchiveBytes }

    /// The cap on everything extraction writes.
    var maxInstalledBytes: Int64 {
        switch self {
        case .catalog(let entry): entry.installedBytes
        case .local: LocalModelArchive.maxInstalledBytes
        }
    }

    /// Space the install needs, given the archive's size. A local archive
    /// declares nothing, so four times its size stands in: a package and its
    /// compiled copy of the converted models come to at most 3.5.
    func requiredBytes(archiveBytes: Int64) -> Int64 {
        switch self {
        case .catalog(let entry): entry.archiveBytes + entry.installedBytes
        case .local: archiveBytes * 5
        }
    }

    var receiptSource: ModelReceipt.Source {
        switch self {
        case .catalog: .catalog
        case .local: .localArchive
        }
    }
}

/// Why an install, a warm-up or a load ended without a usable model.
nonisolated enum ModelInstallError: Error, Equatable, Sendable {
    case cancelled
    /// The archive can't be trusted, or doesn't hold a model package.
    case integrity(Integrity)
    case noSpace(requiredBytes: Int64)
    /// Core ML or the contract refused the model.
    case unusable(Unusable)
    /// The entry is not offered, or its terms are not acknowledged.
    case terms
    /// A file could not be read, written or moved.
    case file
    /// The installed model's folder is gone, deleted outside the app.
    case missing

    nonisolated enum Integrity: String, Equatable, Sendable {
        case hash, size
        /// Refused by the extractor: a hostile or damaged archive.
        case archive
        /// Unpacked, but not a model package.
        case layout
    }

    nonisolated enum Unusable: String, Equatable, Sendable {
        case compile, contract, load, predict
        case nonFinite = "nonfinite"
    }

    /// What the install state shows; nil for a cancellation and for a model
    /// that is simply gone, which are not failures.
    var installFailure: ModelInstallFailure? {
        switch self {
        case .cancelled, .missing: nil
        case .integrity: .integrity
        case .noSpace(let bytes): .noSpace(requiredBytes: bytes)
        case .unusable, .terms, .file: .other
        }
    }

    /// The `reason=` value of `model.install fail`.
    var logReason: String {
        switch self {
        case .cancelled: "cancelled"
        case .integrity(let integrity): integrity.rawValue
        case .noSpace: "space"
        case .unusable(let unusable): unusable.rawValue
        case .terms: "terms"
        case .file: "file"
        case .missing: "missing"
        }
    }

    /// Whether this proves `model`'s files themselves wrong, so that keeping
    /// them can only fail again. The only reason to delete them.
    ///
    /// Breaking the contract always does: the files say what they declare. NaN
    /// does only from a model that was never warmed before, whose conversion
    /// may be broken. From one that was, it points at the OS that changed
    /// under it rather than at files whose hash was checked when they came in.
    func condemns(_ model: InstalledModel) -> Bool {
        switch self {
        case .unusable(.contract): true
        case .unusable(.nonFinite): !model.hasBeenWarmed
        default: false
        }
    }

    /// Whether `model` is kept but not tried again until the next launch.
    ///
    /// Core ML would not load it, or rebuild it so that it would, or its
    /// output turned to NaN after it had worked. None of that proves anything
    /// about the files (memory pressure or a fault in the OS look the same).
    func setsAside(_ model: InstalledModel) -> Bool {
        switch self {
        case .unusable(.compile), .unusable(.load): true
        case .unusable(.nonFinite): model.hasBeenWarmed
        default: false
        }
    }
}

// MARK: - Seams

/// Everything the installer depends on besides the store, replaceable by tests.
nonisolated struct ModelInstallEnvironment: Sendable {
    var computeUnits: StemComputeUnits
    /// Compiles a package to a `.mlmodelc` at the given place.
    var compile: @Sendable (_ package: URL, _ destination: URL) async throws -> Void
    var load: @Sendable (_ compiled: URL, _ units: StemComputeUnits) async throws -> sending MLModel
    /// The warm-up's prediction. Nil calls Core ML directly, as the app does.
    var predictionCall: CoreMLSeparationEngine.PredictionCall?
    /// The kinds of model that may be installed and used.
    var families = StemModelFamily.shipped
    /// Free bytes on the volume holding `url`'s parent, as `DiskSpace.availableBytes(at:)`.
    var availableBytes: @Sendable (URL) -> Int64?
    /// Space every check leaves untouched for the next recording.
    var reserveBytes: Int64
    /// The macOS build, which changes with every OS update.
    var osBuild: @Sendable () -> String
    var now: @Sendable () -> Date

    static var live: ModelInstallEnvironment {
        ModelInstallEnvironment(
            computeUnits: .production,
            compile: compileWithCoreML,
            load: loadWithCoreML,
            availableBytes: { DiskSpace.availableBytes(at: $0) },
            reserveBytes: DiskSpace.stemsReserveBytes,
            osBuild: { currentOSBuild },
            now: { Date() }
        )
    }

    // Functions rather than closure literals, which would be inferred to run
    // on the concurrency pool: these run on the installer's queue, and with
    // them the file moves around the compile.
    static func compileWithCoreML(_ package: URL, to destination: URL) async throws {
        _ = try await CoreMLSegmentRunner.compileModel(packageAt: package, to: destination)
    }

    static func loadWithCoreML(_ compiled: URL, units: StemComputeUnits) async throws -> sending MLModel {
        try await MLModel.load(contentsOf: compiled, configuration: CoreMLSegmentRunner.configuration(units))
    }

    /// `kern.osversion`, e.g. `25G83`.
    static let currentOSBuild: String = {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return "unknown" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }()
}

// MARK: - Installer

actor ModelInstaller {

    /// The label of the queue the installer runs on, so a test can tell it
    /// from the main thread and the concurrency pool.
    nonisolated static let executorLabel = "com.mdebritto.HomeRec.stems.installer"

    /// The warm-up's input: loud, with an offset, and the same everywhere.
    /// Silence would be the one input on which a model broken by the
    /// conversion can still return finite numbers.
    nonisolated static let warmUpMixValue: Float = 0.75
    nonisolated static let warmUpSpecValue: Float = 0.5

    private nonisolated static let extractionName = "extracted"
    private nonisolated static let chunkBytes = 1 << 20
    /// Recompiles allowed per macOS build. More than one, so that a quit in
    /// the middle of the first doesn't use up the model's only chance; few, so
    /// that a package which takes the app down with it stops being tried.
    nonisolated static let maximumRecompiles = 2

    private let store: ModelStore
    private let gate: ModelInstallGate
    private let environment: ModelInstallEnvironment
    private nonisolated let executorQueue: DispatchSerialQueue

    /// Models, by reference, that would not load in this process, or stopped
    /// returning numbers. Kept on disk and left alone until the next launch.
    private var setAside: Set<String> = []

    /// A recompile that finished while a take was open and whose run was then
    /// cancelled, by the model's reference. Swapping it in deletes the old
    /// copy, which is disk work; the next load does it. What is never used is
    /// in a staging directory, and swept at the next launch.
    private struct FinishedRecompile {
        let staging: URL
        let receipt: ModelReceipt
    }
    private var finishedRecompiles: [String: FinishedRecompile] = [:]

    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    /// Stores its arguments. Reads and creates nothing.
    init(store: ModelStore, gate: ModelInstallGate, environment: ModelInstallEnvironment = .live) {
        self.store = store
        self.gate = gate
        self.environment = environment
        // Core ML and Foundation autorelease; drain per job so a released
        // model really goes.
        executorQueue = DispatchSerialQueue(label: Self.executorLabel, qos: .utility, autoreleaseFrequency: .workItem)
    }

    // MARK: Reading the store

    /// Launch upkeep (sweeping leftovers and revoked models, the backup
    /// exclusion), then the model to use. With no store on disk this reads one
    /// path and creates nothing.
    ///
    /// - Throws: `.file`, as `current` does.
    func launch(catalog: ModelCatalog, supported: Set<String>) throws(ModelInstallError) -> ReadyStemModel? {
        do {
            try store.performLaunchMaintenance(revoked: catalog.revokedModelIDs)
        } catch {
            // Upkeep only: what could not be swept is never listed as a model.
            StemsLogEvent.modelInstall.log(token: "fail", ["reason": "file"])
        }
        return try current(catalog: catalog, supported: supported)
    }

    /// The installed model to use, or nil if there is none. Passes over the
    /// ones set aside.
    ///
    /// - Throws: `.file` when the store could not be read, which must never be
    ///   taken for "there is none".
    func current(catalog: ModelCatalog, supported: Set<String>) throws(ModelInstallError) -> ReadyStemModel? {
        let installed: [InstalledModel]
        do {
            installed = try store.installedModels(in: catalog, supported: supported)
        } catch {
            log(.file)
            throw .file
        }
        return installed.lazy
            .filter { [setAside] in !setAside.contains($0.reference) }
            .compactMap { [families = environment.families] in ReadyStemModel($0, families: families) }.first
    }

    /// Whether `model` has not been warmed since the last OS update.
    nonisolated func needsWarmUp(_ model: ReadyStemModel) -> Bool {
        model.installed.receipt.warmedOnOSBuild != environment.osBuild()
    }

    // MARK: Before the archive

    /// Records the user's acknowledgment of `entry`'s terms, then asks the
    /// store for the permit a download needs.
    func permit(for entry: ModelEntry, in catalog: ModelCatalog,
                supported: Set<String>) throws(ModelInstallError) -> ModelDownloadPermit {
        do {
            try store.recordAcknowledgment(of: entry)
            return try store.downloadPermit(for: entry, in: catalog, supported: supported)
        } catch {
            let failure = classify(error, requiredBytes: entry.archiveBytes + entry.installedBytes)
            log(failure)
            throw failure
        }
    }

    /// Copies a local archive into a staging directory of its own, so that
    /// what is verified is what is extracted, whatever happens to the original
    /// meanwhile.
    func stage(_ archive: LocalModelArchive) async throws(ModelInstallError) -> URL {
        var staging: URL?
        var required: Int64 = 0
        do {
            let directory = try await whileOpen { proceed in
                let source = try FileHandle(forReadingFrom: archive.url)
                defer { try? source.close() }
                let size = Int64(try source.seekToEnd())
                try source.seek(toOffset: 0)
                guard size <= LocalModelArchive.maxArchiveBytes else { throw ModelInstallError.integrity(.size) }
                required = ModelArchiveOrigin.local(archive).requiredBytes(archiveBytes: size)
                // The probe URL's parent is the root, the volume asked about.
                try requireSpace(required, at: store.root.appending(path: ModelStore.stagingPrefix), reporting: required)

                let directory = try staging ?? store.makeStaging()
                staging = directory
                try Self.copyArchive(from: source, into: directory, while: proceed)
                return directory
            }
            return directory
        } catch {
            if let staging { discard(staging: staging) }
            let failure = classify(error, requiredBytes: required)
            log(failure)
            throw failure
        }
    }

    // MARK: Installing

    /// Runs the whole path on `staging/archive.aar` and returns the installed,
    /// warmed model. Takes over `staging`: it is gone when this returns or
    /// throws.
    ///
    /// A model that its warm-up proves wrong is not installed: the committed
    /// version is deleted again and the install fails. One whose warm-up fails
    /// in a way that says nothing about the files stays on disk although this
    /// throws, and the caller reads the store to see what it has. Older
    /// versions are deleted only after the new one has passed.
    func install(stagedIn staging: URL, from origin: ModelArchiveOrigin) async throws(ModelInstallError) -> ReadyStemModel {
        let started = ContinuousClock.now
        var committed: InstalledModel?
        var required = origin.requiredBytes(archiveBytes: origin.exactArchiveBytes ?? 0)
        do {
            let archive = staging.appending(path: ModelDownloader.archiveName)
            let archiveBytes = try await verify(archive, against: origin)
            required = origin.requiredBytes(archiveBytes: archiveBytes)
            let packageBytes = try await extract(archive, in: staging, origin: origin, required: required)
            try await compile(in: staging, packageBytes: packageBytes, required: required)
            let description = try await describeCompiledModel(in: staging, origin: origin)
            let model = try await commit(staging, archive: archive, description: description, origin: origin)
            committed = model.installed
            // New files, whatever the ones they replaced were like.
            setAside.remove(model.reference)
            let warmed = try await warm(model, mayRecompile: false)
            // Deleting the old versions is disk work like any other. Also
            // where a cancel that raced the last step still wins.
            try await gate.waitUntilOpen()
            try? store.removeOtherVersions(keeping: warmed.installed)
            StemsLogEvent.modelInstall.log(token: "done", ["secs": Self.seconds(since: started)])
            return warmed
        } catch {
            let failure = classify(error, requiredBytes: required)
            if let committed {
                if failure.condemns(committed) || failure == .cancelled { try? store.delete(committed) }
                setAsideIfNeeded(committed, because: failure)
            }
            discard(staging: staging)
            log(failure)
            throw failure
        }
    }

    private func verify(_ archive: URL, against origin: ModelArchiveOrigin) async throws -> Int64 {
        let (digest, size) = try await whileOpen { proceed in
            let handle = try FileHandle(forReadingFrom: archive)
            defer { try? handle.close() }
            var hasher = SHA256()
            var size: Int64 = 0
            try Self.readChunks(of: handle, while: proceed) { chunk in
                size += Int64(chunk.count)
                guard size <= origin.maxArchiveBytes else { throw ModelInstallError.integrity(.size) }
                hasher.update(data: chunk)
            }
            return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), size)
        }
        if let exact = origin.exactArchiveBytes, size != exact { throw ModelInstallError.integrity(.size) }
        guard digest == origin.expectedSHA256 else { throw ModelInstallError.integrity(.hash) }
        return size
    }

    /// Unpacks to `staging/model.mlpackage` and returns its size.
    private func extract(_ archive: URL, in staging: URL, origin: ModelArchiveOrigin,
                         required: Int64) async throws -> Int64 {
        let cap = UInt64(max(0, origin.maxInstalledBytes))
        let limits = StemArchiveExtractor.Limits(maxEntryBytes: cap, maxTotalBytes: cap)
        let scratch = staging.appending(path: Self.extractionName, directoryHint: .isDirectory)
        let extraction = try await whileOpen { proceed in
            // The archive is already on disk and counted.
            try requireSpace(required - Self.fileSize(archive), at: archive, reporting: required)
            let started = ContinuousClock.now
            let extraction = try StemArchiveExtractor.extract(archive, into: scratch, limits: limits,
                                                              shouldContinue: proceed)
            StemsLogEvent.modelInstall.log(token: "extract", ["secs": Self.seconds(since: started)])
            return extraction
        }
        let package = staging.appending(path: ModelStore.packageName, directoryHint: .isDirectory)
        guard Self.isModelPackage(extraction.package) else { throw ModelInstallError.integrity(.layout) }
        try FileManager.default.moveItem(at: extraction.package, to: package)
        // Whatever else the archive carried goes with the folder: only the
        // package ever reaches the installed model.
        try FileManager.default.removeItem(at: scratch)
        return extraction.bytes
    }

    private static func isModelPackage(_ package: URL) -> Bool {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: package.appending(path: "Manifest.json").path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return false }
        let data = package.appending(path: "Data/com.apple.CoreML", directoryHint: .isDirectory)
        let contents = (try? fileManager.contentsOfDirectory(atPath: data.path)) ?? []
        return contents.contains { $0.hasSuffix(".mlmodel") }
    }

    private func compile(in staging: URL, packageBytes: Int64, required: Int64) async throws {
        let package = staging.appending(path: ModelStore.packageName, directoryHint: .isDirectory)
        let compiled = staging.appending(path: ModelStore.compiledName, directoryHint: .isDirectory)
        try requireSpace(packageBytes, at: package, reporting: required)
        // The last thing before the call that can't be taken back.
        try await gate.waitUntilOpen()
        let started = ContinuousClock.now
        do {
            try await environment.compile(package, compiled)
        } catch {
            try Task.checkCancellation()
            // Core ML doesn't say why it failed. A disk that filled up under it
            // is worth telling apart, because the user can do something about it.
            try requireSpace(packageBytes, at: package, reporting: required)
            throw ModelInstallError.unusable(.compile)
        }
        StemsLogEvent.modelCompile.log(["secs": Self.seconds(since: started)])
    }

    private struct CompiledDescription {
        let contract: StemModelContract
        let metadata: [String: String]
        let version: String?
    }

    /// Reads the compiled model's declared inputs, outputs and metadata, and
    /// checks them against the contract. Loads nothing: a load here would
    /// specialise the model for a path it is about to leave. A read of well
    /// under a millisecond, so it alone doesn't ask the gate.
    private func describeCompiledModel(in staging: URL, origin: ModelArchiveOrigin) async throws -> CompiledDescription {
        let started = ContinuousClock.now
        let description: MLModelDescription
        do {
            let compiled = staging.appending(path: ModelStore.compiledName, directoryHint: .isDirectory)
            description = try await MLModelAsset(url: compiled).modelDescription
        } catch {
            try Task.checkCancellation()
            throw ModelInstallError.unusable(.load)
        }
        guard let contract = try? StemModelContract(validating: description, families: environment.families) else {
            throw ModelInstallError.unusable(.contract)
        }
        if case .catalog(let entry) = origin, entry.contract != contract.id { throw ModelInstallError.unusable(.contract) }
        let declared = description.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        let keys = Set(StemModelContract.MetadataKey.allCases.map(\.rawValue))
        StemsLogEvent.modelInstall.log(token: "probe", ["secs": Self.seconds(since: started)])
        return CompiledDescription(contract: contract, metadata: declared.filter { keys.contains($0.key) },
                                   version: description.metadata[.versionString] as? String)
    }

    private func commit(_ staging: URL, archive: URL, description: CompiledDescription,
                        origin: ModelArchiveOrigin) async throws -> ReadyStemModel {
        try await gate.waitUntilOpen()
        // Staging becomes the version folder, so nothing else may be left in it.
        try FileManager.default.removeItem(at: archive)
        let id: String
        let version: String
        var entry: ModelEntry?
        switch origin {
        case .catalog(let offered): (id, version, entry) = (offered.id, offered.version, offered)
        case .local(let archive): (id, version) = (LocalModelArchive.modelID, archive.version(embedded: description.version))
        }
        let installed = try store.commit(staging: staging, receipt: ModelReceipt(
            id: id, version: version, contract: description.contract.id,
            archiveSHA256: origin.expectedSHA256, source: origin.receiptSource,
            compiledOnOSBuild: environment.osBuild(), installedAt: environment.now(),
            contractMetadata: description.metadata,
            displayName: entry?.displayName, publisher: entry?.publisher, trainingData: entry?.trainingData,
            termsURL: entry?.licence.url, termsHash: entry?.licence.termsHash))
        guard let ready = ReadyStemModel(installed, families: environment.families) else {
            try? store.delete(installed)
            throw ModelInstallError.unusable(.contract)
        }
        return ready
    }

    // MARK: Warming

    /// Warms a model that is already installed, after an OS update or when an
    /// earlier warm-up never began. Recompiles it first if it no longer loads.
    ///
    /// The model is kept on any failure; whether it can stay is the caller's
    /// decision, from `condemns(_:)`, asked about `model` as it was passed in.
    ///
    /// One that returned NaN is recorded as not yet warmed on this macOS, so
    /// that the next launch finds out here again, with one prediction, and not
    /// inside the next job.
    func rewarm(_ model: ReadyStemModel) async throws(ModelInstallError) -> ReadyStemModel {
        do {
            return try await warm(model, mayRecompile: true)
        } catch {
            let failure = classify(error, requiredBytes: 0)
            setAsideIfNeeded(model.installed, because: failure)
            if failure == .unusable(.nonFinite) {
                let earlier = model.installed.receipt.warmedOnOSBuild
                _ = try? store.updateReceipt(of: model.installed) { $0.warmedOnOSBuild = earlier }
            }
            log(failure)
            throw failure
        }
    }

    /// Loads the model at its installed path and runs one prediction, which
    /// makes Core ML specialise it now rather than inside the first job.
    private func warm(_ model: ReadyStemModel, mayRecompile: Bool) async throws -> ReadyStemModel {
        try await gate.waitUntilOpen()
        let build = environment.osBuild()
        // Best effort, and first: see `ModelReceipt.warmedOnOSBuild`.
        let marked = (try? store.updateReceipt(of: model.installed) { $0.warmedOnOSBuild = build }) ?? model.installed
        while !(try await predictOnce(with: marked, contract: model.contract, mayRecompile: mayRecompile)) {}
        return ReadyStemModel(marked, families: environment.families) ?? model
    }

    /// Loads the model and runs the warm-up's prediction on it.
    ///
    /// Returns false, having predicted nothing, when the gate closed
    /// meanwhile. A function of its own so that the model and its buffers are
    /// gone by the time it returns: waiting here for the gate would keep
    /// hundreds of megabytes resident beside a whole take.
    private func predictOnce(with model: InstalledModel, contract: StemModelContract,
                             mayRecompile: Bool) async throws -> Bool {
        try await gate.waitUntilOpen()
        let started = ContinuousClock.now
        let loaded = mayRecompile ? try await loadRecompiling(model) : try await load(at: model)
        do {
            let runner = try CoreMLSegmentRunner(
                model: loaded, families: [contract.family],
                predictionCall: environment.predictionCall.map { PredictionForwarder(call: $0).forward })
            guard runner.contract == contract else { throw SeparationError.modelContractMismatch }
            try runner.withInputs { mix, spec in
                mix.update(repeating: Self.warmUpMixValue)
                spec.update(repeating: Self.warmUpSpecValue)
            }
            // The last thing before the call that can't be taken back.
            guard gate.isOpen else { return false }
            try await runner.predict(segment: 0)
        } catch is CancellationError {
            throw CancellationError()
        } catch SeparationError.nonFiniteOutput {
            throw ModelInstallError.unusable(.nonFinite)
        } catch SeparationError.modelContractMismatch {
            throw ModelInstallError.unusable(.contract)
        } catch {
            throw ModelInstallError.unusable(.predict)
        }
        StemsLogEvent.modelInstall.log(token: "warmup", ["secs": Self.seconds(since: started)])
        return true
    }

    // MARK: Loading

    /// Loads an installed model for one separation run. If it won't load, it
    /// is recompiled from its package, at most `maximumRecompiles` times per
    /// macOS build, and loaded again.
    ///
    /// One that still won't is set aside: later calls fail at once, until the
    /// next launch.
    ///
    /// - Throws: `ModelInstallError`; `.cancelled` when the run was paused.
    func load(_ model: ReadyStemModel) async throws(ModelInstallError) -> sending MLModel {
        do {
            guard !setAside.contains(model.reference) else { throw ModelInstallError.unusable(.load) }
            return try await loadRecompiling(model.installed)
        } catch {
            let failure = classify(error, requiredBytes: 0)
            setAsideIfNeeded(model.installed, because: failure)
            // A pause is the runner's event, and it logs it.
            if failure != .cancelled { log(failure) }
            throw failure
        }
    }

    private func setAsideIfNeeded(_ model: InstalledModel, because failure: ModelInstallError) {
        if failure.setsAside(model) { setAside.insert(model.reference) }
    }

    private func load(at model: InstalledModel) async throws -> sending MLModel {
        try await gate.waitUntilOpen()
        do {
            return try await environment.load(model.compiledURL, environment.computeUnits)
        } catch {
            try Task.checkCancellation()
            // Asked only now, so that nothing comes between the gate's answer
            // and the load.
            guard !store.isGone(model) else { throw ModelInstallError.missing }
            throw ModelInstallError.unusable(.load)
        }
    }

    private func loadRecompiling(_ model: InstalledModel) async throws -> sending MLModel {
        do {
            return try await load(at: model)
        } catch ModelInstallError.unusable(.load) {
            return try await load(at: try await recompile(model))
        }
    }

    /// Compiles the installed package again and swaps the result in.
    ///
    /// The receipt counts it before the compile begins, so a package that takes
    /// the app down is tried `maximumRecompiles` times, not at every launch. A
    /// compile that failed for a reason that isn't the model's (no space, a
    /// pause) is not counted. One that finished is kept even if its run was
    /// paused meanwhile, and swapped in once no take is open.
    private func recompile(_ model: InstalledModel) async throws -> InstalledModel {
        try await gate.waitUntilOpen()
        let build = environment.osBuild()
        if let finished = finishedRecompiles.removeValue(forKey: model.reference) {
            // The model may have been installed again since.
            if let receipt = ModelStore.readReceipt(in: model.directory),
               receipt.archiveSHA256 == finished.receipt.archiveSHA256,
               receipt.installedAt == finished.receipt.installedAt {
                return try await swapIn(finished)
            }
            discard(staging: finished.staging)
        }
        // Space first: a full disk must not read as a model that can't load.
        let packageBytes = Self.directorySize(model.packageURL)
        try requireSpace(packageBytes * 2, at: model.directory, reporting: packageBytes * 2)
        guard let receipt = ModelStore.readReceipt(in: model.directory) else { throw ModelInstallError.unusable(.load) }
        let earlier = receipt.recompiles(on: build)
        guard earlier < Self.maximumRecompiles else { throw ModelInstallError.unusable(.load) }
        try store.updateReceipt(of: model) { $0.countRecompile(on: build) }

        let started = ContinuousClock.now
        var staging: URL?
        do {
            let directory = try store.makeStaging()
            staging = directory
            let package = directory.appending(path: ModelStore.packageName, directoryHint: .isDirectory)
            try FileManager.default.copyItem(at: model.packageURL, to: package)
            try await compile(in: directory, packageBytes: packageBytes, required: packageBytes * 2)
            StemsLogEvent.modelLoad.log(token: "recompile", ["secs": Self.seconds(since: started)])
            // From here on `swapIn` owns the directory.
            staging = nil
            // A copy, so that nothing the receipt holds can be left behind.
            var recompiled = receipt
            recompiled.compiledOnOSBuild = build
            recompiled.recompiledOnOSBuild = build
            recompiled.recompileCount = earlier + 1
            return try await swapIn(FinishedRecompile(staging: directory, receipt: recompiled))
        } catch {
            if let staging { discard(staging: staging) }
            let failure = classify(error, requiredBytes: packageBytes * 2)
            if !failure.setsAside(model) {
                _ = try? store.updateReceipt(of: model) {
                    $0.recompiledOnOSBuild = receipt.recompiledOnOSBuild
                    $0.recompileCount = receipt.recompileCount
                }
            }
            throw failure
        }
    }

    /// Puts a recompiled model in the old one's place, which deletes the old
    /// one, once no take is open. Cancelled before that, it keeps the result
    /// for the next load.
    private func swapIn(_ finished: FinishedRecompile) async throws -> InstalledModel {
        // Only a closed gate is waited for: the work is done, so a run that was
        // cancelled while the gate is open still leaves it behind.
        if !gate.isOpen {
            do {
                try await gate.waitUntilOpen()
            } catch {
                finishedRecompiles["\(finished.receipt.id)@\(finished.receipt.version)"] = finished
                throw error
            }
        }
        do {
            return try store.commit(staging: finished.staging, receipt: finished.receipt)
        } catch {
            discard(staging: finished.staging)
            throw error
        }
    }

    // MARK: Deleting

    /// Deletes a staging directory nothing will use.
    func discard(staging: URL) {
        try? FileManager.default.removeItem(at: staging)
    }

    /// Deletes an installed model that was proved wrong, or that was cancelled
    /// as it finished installing.
    func discard(_ model: ReadyStemModel) {
        try? store.delete(model.installed)
    }

    // MARK: Helpers

    /// Runs interruptible file work while no take is open, from the start
    /// again after each take that interrupts it.
    private func whileOpen<T>(_ work: (_ proceed: () -> Bool) throws -> T) async throws -> T {
        while true {
            try await gate.waitUntilOpen()
            do {
                return try work { gate.isOpen && !Task.isCancelled }
            } catch StemArchiveExtractor.Failure.interrupted {
                continue
            }
        }
    }

    /// The source may grow after its size was checked. Bound the copy as well.
    static func copyArchive(from source: FileHandle, into directory: URL, while proceed: () -> Bool) throws {
        let copy = directory.appending(path: ModelDownloader.archiveName)
        guard FileManager.default.createFile(atPath: copy.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let sink = try FileHandle(forWritingTo: copy)
        defer { try? sink.close() }
        var copied: Int64 = 0
        try Self.readChunks(of: source, while: proceed) { chunk in
            copied += Int64(chunk.count)
            guard copied <= LocalModelArchive.maxArchiveBytes else { throw ModelInstallError.integrity(.size) }
            try sink.write(contentsOf: chunk)
        }
    }

    private static func readChunks(of handle: FileHandle, while proceed: () -> Bool,
                                   _ body: (Data) throws -> Void) throws {
        var isAtEnd = false
        while !isAtEnd {
            guard proceed() else { throw StemArchiveExtractor.Failure.interrupted }
            // Each chunk is autoreleased; without a pool the whole archive
            // would stay in memory until the loop ended.
            try autoreleasepool {
                guard let chunk = try handle.read(upToCount: chunkBytes), !chunk.isEmpty else {
                    isAtEnd = true
                    return
                }
                try body(chunk)
            }
        }
    }

    /// Throws `.noSpace(requiredBytes: reporting)` unless `bytes` fit beside
    /// the reserve. An unanswered question is not a refusal: a write that
    /// doesn't fit still fails on its own.
    private func requireSpace(_ bytes: Int64, at url: URL, reporting: Int64) throws {
        guard let available = environment.availableBytes(url) else { return }
        guard available - bytes >= environment.reserveBytes else {
            throw ModelInstallError.noSpace(requiredBytes: reporting)
        }
    }

    private static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let file = files?.nextObject() as? URL {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    private func classify(_ error: any Error, requiredBytes: Int64) -> ModelInstallError {
        // A cancelled task makes other calls fail in their own ways.
        if error is CancellationError || Task.isCancelled { return .cancelled }
        switch error {
        case let failure as ModelInstallError: return failure
        case is StemArchiveExtractor.Failure: return .integrity(.archive)
        case is ModelDownloadRefusal: return .terms
        default: return Self.isOutOfSpace(error) ? .noSpace(requiredBytes: requiredBytes) : .file
        }
    }

    private static func isOutOfSpace(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) || error.code == Int(EDQUOT) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isOutOfSpace(underlying) }
        return false
    }

    private func log(_ failure: ModelInstallError) {
        if failure == .cancelled {
            StemsLogEvent.modelInstall.log(token: "cancel")
        } else {
            StemsLogEvent.modelInstall.log(token: "fail", ["reason": failure.logReason])
        }
    }

    private static func seconds(since start: ContinuousClock.Instant) -> String {
        let elapsed = (ContinuousClock.now - start).components
        return String(format: "%.2f", Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
    }
}

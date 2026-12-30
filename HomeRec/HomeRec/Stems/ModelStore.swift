//
//  ModelStore.swift
//  HomeRec
//
//  Where installed separation models live on disk, what makes one usable, and
//  the record of which model terms the user has acknowledged.
//
//  Layout, under an injected root (normally
//  `~/Library/Application Support/Home Rec/Models/`):
//
//      <id>/<version>/model.mlpackage
//      <id>/<version>/model.mlmodelc
//      <id>/<version>/receipt.json     written last, inside staging
//      .staging-<uuid>/                download, extraction and compile
//      .trash-<uuid>/                  a replaced version, deleted after commit
//      .acknowledgments.json           terms the user acknowledged, per id
//
//  Nothing is created on disk until an install begins (`makeStaging`, or the
//  acknowledgment that immediately precedes a download). Constructing a store,
//  listing installed models and launch maintenance on a missing root create
//  nothing, so the feature leaves no trace while it is dark or unused.
//
//  The store holds no state in memory, so it is a `Sendable` value that any
//  isolation domain can use. Its file work is synchronous and small (a
//  directory listing, a few JSON files); callers on the main actor should
//  still keep `commit` and `sweep` off it, as they move whole model folders.
//

import Foundation

// MARK: - Receipt and installed model

/// What an install wrote beside the model, read back to decide whether that
/// model is usable.
nonisolated struct ModelReceipt: Codable, Equatable, Sendable {
    /// The receipt format this build writes and reads.
    ///
    /// Added fields do not change it: unknown keys are ignored when decoding,
    /// so an older build still reads a newer receipt. It changes only when a
    /// field changes meaning, and a receipt with any other value is treated
    /// as unreadable (the model is not used) rather than misread.
    static let currentSchema = 1

    /// Where the installed archive came from.
    nonisolated enum Source: String, Codable, Sendable {
        case catalog
        case localArchive

        /// An unknown future source reads as local: usable if its contract is
        /// supported, but never taken for a catalog entry.
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Source(rawValue: raw) ?? .localArchive
        }
    }

    let schema: Int
    let id: String
    let version: String
    let contract: String
    /// The SHA-256 of the archive the model was installed from. For a catalog
    /// download it equals the entry's pinned digest.
    let archiveSHA256: String
    let source: Source
    /// The macOS build the model was compiled on.
    var compiledOnOSBuild: String
    /// The macOS build on which a load failure last triggered a recompile.
    var recompiledOnOSBuild: String?
    /// How many recompiles were begun on that build, so that there is a limit
    /// to them (`ModelInstaller.maximumRecompiles`). Absent in a receipt
    /// written before it was counted, which means one.
    var recompileCount: Int?
    let installedAt: Date
    /// The model's own `homerec.*` metadata, as read when it was validated.
    ///
    /// Kept so the engine can be built from the installed model's contract at
    /// launch without loading the model. Parsed with
    /// `StemModelContract(metadata:)`; a receipt without it, or with metadata
    /// that no longer parses, names a model this build can't run.
    var contractMetadata: [String: String]?
    /// The macOS build on which the installed model's warm-up was last begun.
    ///
    /// An OS update throws away Core ML's specialised copy of the model, so a
    /// different build means it must be warmed again, outside any job. Written
    /// before the warm-up rather than after, so a warm-up that takes the app
    /// down with it is never repeated at every launch.
    var warmedOnOSBuild: String?
    /// The facts of the catalog entry the model was downloaded from, kept so
    /// they can be shown after an update changes or drops that entry. Absent
    /// for a local archive, and in a receipt written before they were kept:
    /// the model is as usable without them.
    var displayName: String?
    var publisher: String?
    var trainingData: String?
    /// Where the terms that were agreed to can be read.
    var termsURL: URL?
    /// `ModelLicence.termsHash` of those terms.
    var termsHash: String?

    init(id: String, version: String, contract: String, archiveSHA256: String, source: Source,
         compiledOnOSBuild: String, recompiledOnOSBuild: String? = nil, recompileCount: Int? = nil, installedAt: Date,
         contractMetadata: [String: String]? = nil, warmedOnOSBuild: String? = nil,
         displayName: String? = nil, publisher: String? = nil, trainingData: String? = nil,
         termsURL: URL? = nil, termsHash: String? = nil,
         schema: Int = ModelReceipt.currentSchema) {
        self.schema = schema
        self.id = id
        self.version = version
        self.contract = contract
        self.archiveSHA256 = archiveSHA256
        self.source = source
        self.compiledOnOSBuild = compiledOnOSBuild
        self.recompiledOnOSBuild = recompiledOnOSBuild
        self.recompileCount = recompileCount
        self.installedAt = installedAt
        self.contractMetadata = contractMetadata
        self.warmedOnOSBuild = warmedOnOSBuild
        self.displayName = displayName
        self.publisher = publisher
        self.trainingData = trainingData
        self.termsURL = termsURL
        self.termsHash = termsHash
    }

    /// How many recompiles were begun on macOS build `build`.
    func recompiles(on build: String) -> Int {
        recompiledOnOSBuild == build ? recompileCount ?? 1 : 0
    }

    mutating func countRecompile(on build: String) {
        recompileCount = recompiles(on: build) + 1
        recompiledOnOSBuild = build
    }
}

/// A model found valid in the store.
nonisolated struct InstalledModel: Equatable, Sendable {
    let receipt: ModelReceipt
    /// `<root>/<id>/<version>`.
    let directory: URL

    /// Only the store makes these, from a directory it listed or committed:
    /// its delete operations trust `directory`, so it must never be a path
    /// a caller assembled.
    fileprivate init(receipt: ModelReceipt, directory: URL) {
        self.receipt = receipt
        self.directory = directory
    }

    var id: String { receipt.id }
    var version: String { receipt.version }
    var contract: String { receipt.contract }
    var packageURL: URL { directory.appending(path: ModelStore.packageName, directoryHint: .isDirectory) }
    var compiledURL: URL { directory.appending(path: ModelStore.compiledName, directoryHint: .isDirectory) }

    /// `"<id>@<version>"`, the form logs and support reports use.
    var reference: String { "\(id)@\(version)" }
}

// MARK: - Terms acknowledgment

/// The user's acknowledgment of one model's terms, as they were shown.
nonisolated struct ModelTermsAcknowledgment: Codable, Equatable, Sendable {
    let modelID: String
    /// The version on offer when the terms were acknowledged. Informational:
    /// a new version under the same terms is not asked again.
    let version: String
    /// `ModelLicence.termsHash` of the terms shown.
    let termsHash: String
    let acknowledgedAt: Date
}

/// Why the store refused to issue a download permit.
nonisolated enum ModelDownloadRefusal: Error, Equatable, Sendable {
    /// The entry is not one the catalog offers (unknown, changed, or its
    /// contract is not supported by this build).
    case notOffered
    /// The entry's id has been revoked.
    case revoked
    /// The user has not acknowledged these terms: never, or an earlier
    /// wording with a different terms hash.
    case termsNotAcknowledged
}

/// Proof that a catalog entry may be downloaded: it is offered, and the user
/// acknowledged its current terms.
///
/// Only `ModelStore.downloadPermit(for:in:supported:)` can make one, and the
/// downloader takes a permit rather than an entry, so "no download without
/// consent to the current terms" holds by construction instead of by each
/// caller remembering to check.
nonisolated struct ModelDownloadPermit: Equatable, Sendable {
    let entry: ModelEntry
    let acknowledgment: ModelTermsAcknowledgment

    fileprivate init(entry: ModelEntry, acknowledgment: ModelTermsAcknowledgment) {
        self.entry = entry
        self.acknowledgment = acknowledgment
    }
}

/// Failures of the store's own operations.
nonisolated enum ModelStoreError: Error, Equatable, Sendable {
    /// An id or version that is not a safe single directory name.
    case unsafeName(String)
    /// `commit` was given something other than one of this store's staging
    /// directories.
    case notAStagingDirectory
    /// `commit` was given a staging directory without a compiled model.
    case missingCompiledModel
    /// A model directory that is not exactly `<root>/<id>/<version>` inside
    /// this store, or that reaches outside it through a symbolic link.
    case notInStore
}

/// The file operations a commit is built from.
///
/// Replaceable so a test can make the volume refuse the atomic rename flags,
/// or stop a commit dead after any step, as a crash or a power cut would.
nonisolated struct ModelStoreFileOperations: Sendable {
    /// `renamex_np(2)` with the given flags.
    var renamex: @Sendable (URL, URL, UInt32) throws -> Void
    /// A plain move, for volumes that refuse those flags.
    var move: @Sendable (URL, URL) throws -> Void
    /// Called after each step of a commit. A throw here returns from the
    /// commit at once, with no cleanup, standing in for a crash at that point.
    var checkpoint: @Sendable (ModelStore.CommitStep) throws -> Void

    static let system = ModelStoreFileOperations(
        renamex: { from, to, flags in
            let result = from.withUnsafeFileSystemRepresentation { source in
                to.withUnsafeFileSystemRepresentation { destination in
                    renamex_np(source, destination, flags)
                }
            }
            if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        },
        move: { try FileManager.default.moveItem(at: $0, to: $1) },
        checkpoint: { _ in }
    )
}

// MARK: - Store

nonisolated struct ModelStore: Sendable {
    static let packageName = "model.mlpackage"
    static let compiledName = "model.mlmodelc"
    static let receiptName = "receipt.json"
    static let acknowledgmentsName = ".acknowledgments.json"
    static let stagingPrefix = ".staging-"
    static let trashPrefix = ".trash-"
    static let partialSuffix = ".partial"

    /// The models directory. Nothing is created here until an install begins.
    let root: URL

    private let fileOperations: ModelStoreFileOperations
    private let now: @Sendable () -> Date

    /// The points a commit passes, in order, for `ModelStoreFileOperations.checkpoint`.
    nonisolated enum CommitStep: Equatable, Sendable {
        /// The receipt is in staging; nothing has moved.
        case receiptWritten
        /// The new version was swapped into place; the old one sits in staging.
        case swapped
        /// Fallback only: the old version was renamed aside to trash.
        case oldVersionMovedAside
        /// The new version is in place; trash or staging is not yet deleted.
        case committed
    }

    /// - Parameters:
    ///   - root: the models directory; tests pass a temporary one.
    ///   - fileOperations: the renames a commit uses, replaceable by tests.
    ///   - now: the clock stamped on acknowledgments.
    init(root: URL,
         fileOperations: ModelStoreFileOperations = .system,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root
        self.fileOperations = fileOperations
        self.now = now
    }

    /// `<app data folder>/Models`, where the app data folder is the per-build
    /// folder from `StemsComposition.defaultApplicationSupportDirectory()`
    /// (`Home Rec`, or `Home Rec Debug` for a development build, so the two
    /// never share or sweep each other's models). Computes a path; creates nothing.
    static func root(inAppDataFolder appDataFolder: URL) -> URL {
        appDataFolder.appending(path: "Models", directoryHint: .isDirectory)
    }

    /// The user's models directory for this build. Computes a path; creates nothing.
    static var defaultRoot: URL { root(inAppDataFolder: StemsComposition.defaultApplicationSupportDirectory()) }

    /// Whether `name` can be used as one directory level: lowercase letters,
    /// digits, `.`, `_` and `-`, starting with a letter or digit, at most 64
    /// characters.
    ///
    /// Ids and versions become paths, and a locally installed model's come
    /// from its own metadata, so anything that could climb out of the store
    /// (`..`, `/`), hide from the sweep (a leading dot) or collide on a
    /// case-insensitive volume is refused.
    static func isSafePathComponent(_ name: String) -> Bool {
        guard let first = name.utf8.first, name.utf8.count <= 64 else { return false }
        let isLowerAlnum: (UInt8) -> Bool = { (97...122).contains($0) || (48...57).contains($0) }
        guard isLowerAlnum(first) else { return false }
        return name.utf8.allSatisfy { isLowerAlnum($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-") }
    }

    // MARK: Root

    /// Creates the root if needed and excludes it from backups.
    ///
    /// Models are a re-downloadable cache of 100 MB or more; backing them up
    /// would cost the user space and Time Machine time for nothing.
    func prepareRoot() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try applyBackupExclusion()
    }

    /// Launch-time upkeep: re-applies the backup exclusion and sweeps.
    ///
    /// The exclusion is re-applied every launch because a restore or a
    /// migration to a new Mac can drop it. With no root, this does nothing
    /// and creates nothing.
    func performLaunchMaintenance(revoked: Set<String> = ModelCatalog.revokedModelIDs) throws {
        guard rootExists else { return }
        try applyBackupExclusion()
        try sweep(revoked: revoked)
    }

    /// Deletes leftovers of interrupted work (staging, trash, partial
    /// downloads) and every model whose id is revoked. Valid version
    /// directories and the acknowledgments are never touched.
    ///
    /// A trash directory is first put back if its version is missing: on a
    /// volume without atomic swap, a commit that dies between renaming the
    /// old version aside and renaming the new one in leaves the only copy of
    /// the model in trash, and deleting it would lose a working model.
    func sweep(revoked: Set<String>) throws {
        guard rootExists else { return }
        let fileManager = FileManager.default
        for name in try fileManager.contentsOfDirectory(atPath: root.path) where name.hasPrefix(Self.trashPrefix) {
            restoreIfOrphaned(trash: root.appending(path: name, directoryHint: .isDirectory))
        }
        for name in try fileManager.contentsOfDirectory(atPath: root.path) {
            let isLeftover = name.hasPrefix(Self.stagingPrefix) || name.hasPrefix(Self.trashPrefix)
                || name.hasSuffix(Self.partialSuffix)
            if isLeftover || revoked.contains(name) {
                try fileManager.removeItem(at: root.appending(path: name))
            }
        }
    }

    /// Moves `trash` back to `<id>/<version>` (named by its own receipt) when
    /// nothing is there.
    private func restoreIfOrphaned(trash: URL) {
        guard let receipt = Self.readReceipt(in: trash),
              Self.isSafePathComponent(receipt.id), Self.isSafePathComponent(receipt.version) else { return }
        let fileManager = FileManager.default
        let idDirectory = root.appending(path: receipt.id, directoryHint: .isDirectory)
        guard !Self.isSymbolicLink(idDirectory) else { return }
        let target = idDirectory.appending(path: receipt.version, directoryHint: .isDirectory)
        guard !Self.itemExists(target) else { return }
        try? fileManager.createDirectory(at: idDirectory, withIntermediateDirectories: true)
        try? fileManager.moveItem(at: trash, to: target)
    }

    /// Whether anything, a dangling link included, is at `url`.
    private static func itemExists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private var rootExists: Bool { (try? Self.isDirectory(root)) == true }

    /// Whether a folder (or a link to one) is at `url`; false when nothing is.
    ///
    /// Throws when the disk gave no answer, which `fileExists` reports as
    /// "nothing there". The difference decides whether jobs are dropped.
    private static func isDirectory(_ url: URL) throws -> Bool {
        var info = stat()
        guard stat(url.path, &info) != 0 else { return info.st_mode & S_IFMT == S_IFDIR }
        guard errno == ENOENT || errno == ENOTDIR else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return false
    }

    /// What `read` found, or nil if what it looks for does not exist.
    private static func unlessAbsent<T>(_ read: () throws -> T) throws -> T? {
        do {
            return try read()
        } catch {
            guard isAbsence(error) else { throw error }
            return nil
        }
    }

    /// Whether a read failed because there is nothing there, rather than because
    /// it could not be read now.
    static func isAbsence(_ error: any Error) -> Bool {
        let error = error as NSError
        switch error.domain {
        case NSCocoaErrorDomain where error.code == CocoaError.fileReadNoSuchFile.rawValue
            || error.code == CocoaError.fileNoSuchFile.rawValue: return true
        case NSPOSIXErrorDomain: return error.code == Int(ENOENT) || error.code == Int(ENOTDIR)
        default: return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isAbsence) ?? false
        }
    }

    /// Only ever sets the flag, never clears it. The system writes it once
    /// at once and again a moment later on a background queue, and the late
    /// writes of two opposite settings land in either order, so a clear made
    /// anywhere in this process could later undo an exclusion made after it.
    private func applyBackupExclusion() throws {
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    // MARK: Installed models

    /// Every usable installed model, the one to use first.
    ///
    /// A model is usable when its receipt reads, names the directory it sits
    /// in, has a contract this build supports and an id that is not revoked,
    /// and its compiled model exists. That includes an older version whose
    /// contract is still supported, so an app update pinning a newer model
    /// never forces a silent re-download.
    ///
    /// Order: the catalog's recommended model if installed exactly as pinned
    /// (same id, version and archive digest), then other exact catalog
    /// matches in catalog order, then everything else, newest install first.
    ///
    /// - Throws: when nothing usable was found but something could not be
    ///   read. An empty list therefore means that there is no model, and the
    ///   queue may drop its jobs on it. A model that was found is returned
    ///   whatever else is unreadable, or one damaged folder would hide it for
    ///   good.
    func installedModels(in catalog: ModelCatalog,
                         supported: Set<String> = ModelContract.supported) throws -> [InstalledModel] {
        let fileManager = FileManager.default
        var found: [InstalledModel] = []
        var unread: (any Error)?
        /// The names in `directory`: none if it isn't there or isn't a folder.
        func names(in directory: URL) -> [String] {
            do {
                return try Self.unlessAbsent { try fileManager.contentsOfDirectory(atPath: directory.path) } ?? []
            } catch {
                unread = error
                return []
            }
        }
        for id in names(in: root) where Self.isSafePathComponent(id) && !catalog.revokedModelIDs.contains(id) {
            let idDirectory = root.appending(path: id, directoryHint: .isDirectory)
            guard !Self.isSymbolicLink(idDirectory) else { continue }
            for version in names(in: idDirectory) where Self.isSafePathComponent(version) {
                let directory = idDirectory.appending(path: version, directoryHint: .isDirectory)
                guard !Self.isSymbolicLink(directory) else { continue }
                do {
                    if let model = try validModel(at: directory, id: id, version: version, supported: supported) {
                        found.append(model)
                    }
                } catch {
                    unread = error
                }
            }
        }
        if found.isEmpty, let unread { throw unread }
        return found.sorted { lhs, rhs in
            let l = catalogRank(lhs, in: catalog, supported: supported)
            let r = catalogRank(rhs, in: catalog, supported: supported)
            if l != r { return l < r }
            if lhs.receipt.installedAt != rhs.receipt.installedAt {
                return lhs.receipt.installedAt > rhs.receipt.installedAt
            }
            return lhs.reference < rhs.reference
        }
    }

    /// Whether `model` is the catalog's entry installed exactly as pinned.
    func isExactCatalogMatch(_ model: InstalledModel, in catalog: ModelCatalog,
                             supported: Set<String> = ModelContract.supported) -> Bool {
        guard model.receipt.source == .catalog,
              let entry = catalog.entry(id: model.id, version: model.version, supported: supported) else { return false }
        return entry.archiveSHA256 == model.receipt.archiveSHA256
    }

    private func catalogRank(_ model: InstalledModel, in catalog: ModelCatalog, supported: Set<String>) -> Int {
        guard isExactCatalogMatch(model, in: catalog, supported: supported) else { return Int.max }
        if catalog.recommended(supported: supported)?.id == model.id { return -1 }
        return catalog.offerable(supported: supported).firstIndex { $0.id == model.id && $0.version == model.version } ?? Int.max - 1
    }

    private func validModel(at directory: URL, id: String, version: String,
                            supported: Set<String>) throws -> InstalledModel? {
        guard let receipt = try Self.receipt(in: directory),
              receipt.id == id, receipt.version == version,
              supported.contains(receipt.contract) else { return nil }
        let model = InstalledModel(receipt: receipt, directory: directory)
        return try Self.isDirectory(model.compiledURL) ? model : nil
    }

    /// Whether `model`'s folder is certainly gone, rather than merely
    /// unreadable at this moment.
    func isGone(_ model: InstalledModel) -> Bool { (try? Self.isDirectory(model.directory)) == false }

    /// The receipt in `directory`, or `nil` if it is missing, unreadable or
    /// of a schema this build does not know.
    static func readReceipt(in directory: URL) -> ModelReceipt? { try? receipt(in: directory) }

    /// The same, but throwing when the file is there and could not be read.
    private static func receipt(in directory: URL) throws -> ModelReceipt? {
        guard let data = try unlessAbsent({ try Data(contentsOf: directory.appending(path: receiptName)) }),
              let receipt = try? makeDecoder().decode(ModelReceipt.self, from: data),
              receipt.schema == ModelReceipt.currentSchema else { return nil }
        return receipt
    }

    // MARK: Installing

    /// A new, empty staging directory on the store's volume, so the final
    /// rename into place is atomic. Creates the root on first use.
    func makeStaging() throws -> URL {
        try prepareRoot()
        let staging = root.appending(path: Self.stagingPrefix + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        return staging
    }

    /// Moves a complete staging directory into `<id>/<version>`.
    ///
    /// The receipt is written into staging last, so a version directory
    /// either does not exist or is complete. The move itself is one atomic
    /// step at every instant a crash could land:
    /// - no version yet: `renamex_np(RENAME_EXCL)`;
    /// - replacing one (a re-download, or a recompile after an OS upgrade):
    ///   `renamex_np(RENAME_SWAP)`, after which staging holds the old version
    ///   and is deleted. There is never a moment with neither in place.
    ///
    /// A volume that refuses those flags gets two plain renames through
    /// trash. A crash between them leaves the old version in trash, and the
    /// sweep puts it back, so a model is never lost, only possibly not yet
    /// replaced.
    @discardableResult
    func commit(staging: URL, receipt: ModelReceipt) throws -> InstalledModel {
        guard Self.isSafePathComponent(receipt.id) else { throw ModelStoreError.unsafeName(receipt.id) }
        guard Self.isSafePathComponent(receipt.version) else { throw ModelStoreError.unsafeName(receipt.version) }
        guard staging.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              staging.lastPathComponent.hasPrefix(Self.stagingPrefix) else { throw ModelStoreError.notAStagingDirectory }

        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: staging.appending(path: Self.compiledName).path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw ModelStoreError.missingCompiledModel }

        try Self.makeEncoder().encode(receipt).write(to: staging.appending(path: Self.receiptName), options: .atomic)
        try fileOperations.checkpoint(.receiptWritten)

        let idDirectory = root.appending(path: receipt.id, directoryHint: .isDirectory)
        guard !Self.isSymbolicLink(idDirectory) else { throw ModelStoreError.notInStore }
        try fileManager.createDirectory(at: idDirectory, withIntermediateDirectories: true)
        let target = idDirectory.appending(path: receipt.version, directoryHint: .isDirectory)
        let committed = InstalledModel(receipt: receipt, directory: target)

        if !Self.itemExists(target) {
            do {
                try fileOperations.renamex(staging, target, UInt32(RENAME_EXCL))
            } catch let error as POSIXError where Self.isUnsupportedFlag(error) {
                try fileOperations.move(staging, target)
            }
            try fileOperations.checkpoint(.committed)
            return committed
        }

        do {
            try fileOperations.renamex(staging, target, UInt32(RENAME_SWAP))
            try fileOperations.checkpoint(.swapped)
            try fileOperations.checkpoint(.committed)
            try? fileManager.removeItem(at: staging)   // now the old version
            return committed
        } catch let error as POSIXError where Self.isUnsupportedFlag(error) {
            // Fall through to the two-rename path below.
        }

        let trash = root.appending(path: Self.trashPrefix + UUID().uuidString, directoryHint: .isDirectory)
        try fileOperations.move(target, trash)
        try fileOperations.checkpoint(.oldVersionMovedAside)
        do {
            try fileOperations.move(staging, target)
        } catch {
            try? fileOperations.move(trash, target)
            throw error
        }
        try fileOperations.checkpoint(.committed)
        try? fileManager.removeItem(at: trash)
        return committed
    }

    /// Rewrites an installed model's receipt in place, atomically, and returns
    /// the model as it now stands. For the two facts learned after a commit:
    /// that a recompile, or a warm-up, was begun on this macOS build.
    ///
    /// Reads the receipt from disk rather than trusting `model`'s copy, which
    /// may be older than the last change.
    @discardableResult
    func updateReceipt(of model: InstalledModel, _ change: (inout ModelReceipt) -> Void) throws -> InstalledModel {
        let directory = try checkedDirectory(of: model)
        guard var receipt = Self.readReceipt(in: directory) else { throw ModelStoreError.notInStore }
        change(&receipt)
        guard receipt.id == model.id, receipt.version == model.version else { throw ModelStoreError.notInStore }
        try Self.makeEncoder().encode(receipt).write(to: directory.appending(path: Self.receiptName), options: .atomic)
        return InstalledModel(receipt: receipt, directory: directory)
    }

    /// The volume does not implement the requested `renamex_np` flag.
    private static func isUnsupportedFlag(_ error: POSIXError) -> Bool {
        error.code == .ENOTSUP || error.code == .EINVAL
    }

    /// `model.directory`, once checked to be exactly `<root>/<id>/<version>`
    /// for its own receipt, with no symbolic link on the way: the only kind
    /// of directory the store will delete.
    private func checkedDirectory(of model: InstalledModel) throws -> URL {
        guard Self.isSafePathComponent(model.id), Self.isSafePathComponent(model.version) else {
            throw ModelStoreError.notInStore
        }
        let idDirectory = root.appending(path: model.id, directoryHint: .isDirectory)
        let expected = idDirectory.appending(path: model.version, directoryHint: .isDirectory)
        guard model.directory.standardizedFileURL.path == expected.standardizedFileURL.path,
              !Self.isSymbolicLink(root), !Self.isSymbolicLink(idDirectory), !Self.isSymbolicLink(expected),
              expected.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath()
                .appending(path: model.id).appending(path: model.version).path else {
            throw ModelStoreError.notInStore
        }
        return expected
    }

    /// Garbage collection after a successful install: deletes every other
    /// version of the same id.
    ///
    /// The caller must not run this while a separation job holds a model.
    func removeOtherVersions(keeping model: InstalledModel) throws {
        let idDirectory = try checkedDirectory(of: model).deletingLastPathComponent()
        let fileManager = FileManager.default
        for version in try fileManager.contentsOfDirectory(atPath: idDirectory.path) where version != model.version {
            try fileManager.removeItem(at: idDirectory.appending(path: version))
        }
    }

    /// Deletes one installed version, for a model proved wrong or cancelled.
    func delete(_ model: InstalledModel) throws {
        let fileManager = FileManager.default
        let directory = try checkedDirectory(of: model)
        try fileManager.removeItem(at: directory)
        let idDirectory = directory.deletingLastPathComponent()
        if (try? fileManager.contentsOfDirectory(atPath: idDirectory.path).isEmpty) == true {
            try? fileManager.removeItem(at: idDirectory)
        }
    }

    // MARK: Terms acknowledgment

    /// The acknowledgment recorded for `modelID`, if any.
    func acknowledgment(for modelID: String) -> ModelTermsAcknowledgment? {
        loadAcknowledgments()[modelID]
    }

    /// Whether the consent row must ask about `entry`'s terms (again): never
    /// acknowledged, or acknowledged under a different terms hash.
    func mustAskForAcknowledgment(of entry: ModelEntry) -> Bool {
        acknowledgment(for: entry.id)?.termsHash != entry.licence.termsHash
    }

    /// Records that the user acknowledged `entry`'s terms, now.
    ///
    /// Called when the user presses Download, so it is the first write of an
    /// install and may create the root.
    @discardableResult
    func recordAcknowledgment(of entry: ModelEntry) throws -> ModelTermsAcknowledgment {
        let acknowledgment = ModelTermsAcknowledgment(
            modelID: entry.id, version: entry.version,
            termsHash: entry.licence.termsHash, acknowledgedAt: now()
        )
        var all = loadAcknowledgments()
        all[entry.id] = acknowledgment
        try prepareRoot()
        let file = AcknowledgmentFile(schema: AcknowledgmentFile.currentSchema, acknowledgments: all)
        try Self.makeEncoder().encode(file).write(to: acknowledgmentsURL, options: .atomic)
        return acknowledgment
    }

    /// The precondition for any download: `entry` is offered by `catalog`
    /// exactly as given, and its current terms are acknowledged.
    func downloadPermit(for entry: ModelEntry, in catalog: ModelCatalog,
                        supported: Set<String> = ModelContract.supported) throws -> ModelDownloadPermit {
        if catalog.revokedModelIDs.contains(entry.id) { throw ModelDownloadRefusal.revoked }
        guard catalog.entry(id: entry.id, version: entry.version, supported: supported) == entry else {
            throw ModelDownloadRefusal.notOffered
        }
        guard let acknowledgment = acknowledgment(for: entry.id),
              acknowledgment.termsHash == entry.licence.termsHash else {
            throw ModelDownloadRefusal.termsNotAcknowledged
        }
        return ModelDownloadPermit(entry: entry, acknowledgment: acknowledgment)
    }

    private var acknowledgmentsURL: URL { root.appending(path: Self.acknowledgmentsName) }

    /// Every readable acknowledgment, keyed by model id.
    ///
    /// A missing, corrupt or future-schema file reads as empty: the cost is
    /// asking the user once more, never a crash, and never treating terms as
    /// acknowledged on a guess. A single unreadable record is dropped alone.
    private func loadAcknowledgments() -> [String: ModelTermsAcknowledgment] {
        guard let data = try? Data(contentsOf: acknowledgmentsURL),
              let file = try? Self.makeDecoder().decode(AcknowledgmentFile.self, from: data),
              file.schema == AcknowledgmentFile.currentSchema else { return [:] }
        var result: [String: ModelTermsAcknowledgment] = [:]
        for (id, record) in file.acknowledgments {
            if let value = record.value, value.modelID == id { result[id] = value }
        }
        return result
    }

    // MARK: Coding

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - Acknowledgments file

/// `.acknowledgments.json`: `{"schema": 1, "acknowledgments": {"<id>": {...}}}`.
///
/// Same schema rule as the receipt: added fields keep the number, unknown
/// keys are ignored, any other number reads as empty.
private nonisolated struct AcknowledgmentFile: Codable {
    static let currentSchema = 1

    let schema: Int
    let acknowledgments: [String: Lossy<ModelTermsAcknowledgment>]

    init(schema: Int, acknowledgments: [String: ModelTermsAcknowledgment]) {
        self.schema = schema
        self.acknowledgments = acknowledgments.mapValues { Lossy(value: $0) }
    }

    /// Reads `schema` first, so a future format whose records no longer
    /// decode is still recognised as future rather than as corrupt.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(Int.self, forKey: .schema)
        guard schema == Self.currentSchema else {
            acknowledgments = [:]
            return
        }
        acknowledgments = try container.decodeIfPresent([String: Lossy<ModelTermsAcknowledgment>].self,
                                                        forKey: .acknowledgments) ?? [:]
    }
}

/// A value that decodes to `nil` instead of failing its container.
private nonisolated struct Lossy<Value: Codable>: Codable {
    let value: Value?

    init(value: Value?) { self.value = value }

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }
}

//
//  ModelFixtures.swift
//  HomeRecTests
//
//  Catalog entries and on-disk model stores for the model delivery tests.
//  Every store lives in its own temporary directory; nothing touches the
//  user's Application Support.
//

import Foundation
@testable import HomeRec

nonisolated enum ModelFixtures {
    static let contract = ModelContract.cacSTFTHTDemucsV1
    static let supported: Set<String> = [contract]
    static let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    static func sha(_ seed: Character) -> String { String(repeating: seed, count: 64) }

    static func entry(id: String = "htdemucs-4s", version: String = "1.0.0", contract: String = contract,
                      archiveBytes: Int64 = 84_123_456, sha256: String = sha("a"),
                      termsHash: String = "terms-1", url: String? = nil) -> ModelEntry {
        ModelEntry(
            id: id, version: version, contract: contract, displayName: "Model \(id)",
            url: URL(string: url ?? "https://example.com/\(id)-\(version).aar")!,
            archiveBytes: archiveBytes, archiveSHA256: sha256, installedBytes: 176_000_000,
            licence: ModelLicence(statement: "Terms for \(id).", url: URL(string: "https://example.com/terms")!,
                                  termsHash: termsHash),
            publisher: "Publisher of \(id)", credit: "Model \(id) by Publisher of \(id)",
            trainingData: "songs for \(id)"
        )
    }

    static func receipt(for entry: ModelEntry, source: ModelReceipt.Source = .catalog,
                        installedAt: Date = fixedDate) -> ModelReceipt {
        ModelReceipt(id: entry.id, version: entry.version, contract: entry.contract,
                     archiveSHA256: entry.archiveSHA256, source: source,
                     compiledOnOSBuild: "25A100", installedAt: installedAt)
    }
}

/// A model store in a fresh temporary directory that does not exist yet.
nonisolated struct TemporaryModelStore {
    /// The temporary parent, removed by `cleanup()`.
    let base: URL
    let store: ModelStore

    init(fileOperations: ModelStoreFileOperations = .system,
         now: @escaping @Sendable () -> Date = { ModelFixtures.fixedDate }) {
        base = FileManager.default.temporaryDirectory
            .appending(path: "ModelStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        store = ModelStore(root: ModelStore.root(inAppDataFolder: base.appending(path: "Home Rec", directoryHint: .isDirectory)), fileOperations: fileOperations, now: now)
    }

    /// The same directory as a store with the real file operations, as the
    /// next launch would build it.
    var relaunched: ModelStore { ModelStore(root: root) }

    var root: URL { store.root }

    func cleanup() { try? FileManager.default.removeItem(at: base) }

    /// Installs through the real staging and commit path, with a stand-in
    /// compiled model.
    @discardableResult
    func install(_ receipt: ModelReceipt, compiled: Bool = true, using store: ModelStore? = nil) throws -> InstalledModel {
        let store = store ?? self.store
        let staging = try store.makeStaging()
        let package = staging.appending(path: ModelStore.packageName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        try Data("package \(receipt.id)@\(receipt.version)".utf8).write(to: package.appending(path: "Manifest.json"))
        let compiledURL = staging.appending(path: ModelStore.compiledName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: compiledURL, withIntermediateDirectories: false)
        try Data("compiled \(receipt.id)@\(receipt.version)".utf8).write(to: compiledURL.appending(path: "coremldata.bin"))
        let model = try store.commit(staging: staging, receipt: receipt)
        if !compiled { try FileManager.default.removeItem(at: model.compiledURL) }
        return model
    }

    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appending(path: relativePath).path)
    }

    func contents() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
    }

    /// Every regular file under the root, relative path to bytes.
    func snapshot(of directory: URL? = nil) throws -> [String: Data] {
        let start = directory ?? root
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: start, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                let relative = String(url.standardizedFileURL.path.dropFirst(start.standardizedFileURL.path.count))
                result[relative] = try Data(contentsOf: url)
            }
        }
        return result
    }
}

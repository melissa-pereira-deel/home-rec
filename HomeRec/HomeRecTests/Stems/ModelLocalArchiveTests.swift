//
//  ModelLocalArchiveTests.swift
//  HomeRecTests
//
//  The developer's way in: a converted model from a file, with an empty
//  catalog and no network. Same path, same checks, its own id.
//

import CoreML
import Foundation
import Testing
@testable import HomeRec

#if DEBUG
@MainActor
@Suite(.serialized, .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
struct ModelLocalArchiveTests {

    private func archive(_ standIn: String, sha256: String? = nil) throws -> LocalModelArchive {
        let url = try StemFixtures.url(of: "standin-\(standIn).aar")
        return LocalModelArchive(url: url, expectedSHA256: try sha256 ?? EngineFixtures.sha256(url))
    }

    private func rig() async throws -> ModelInstallRig {
        let rig = try ModelInstallRig()
        await rig.relaunch(catalog: ModelCatalog(entries: []))
        return rig
    }

    @Test func aLocalArchiveInstallsWithAnEmptyCatalogAndNoRequest() async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        #expect(rig.manager.state == .unavailable)
        let local = try archive("identity")
        let log = StateLog(rig.manager)

        #expect(rig.manager.installLocalArchive(local))
        await rig.settled()

        let version = "sha-\(local.expectedSHA256.prefix(12))"
        #expect(log.phases == ["unavailable", "preparing", "installed"])
        #expect(rig.manager.state == .installed(version: version))
        #expect(rig.harness.server.requests.isEmpty)
        let ready = try #require(rig.manager.readyModel)
        #expect(ready.reference == "local@\(version)")
        #expect(ready.installed.receipt.source == .localArchive)
        #expect(ready.installed.receipt.archiveSHA256 == local.expectedSHA256)
        // No catalog entry, so no facts to show.
        #expect(ready.installed.receipt.publisher == nil && ready.installed.receipt.termsURL == nil)
        #expect(rig.names("local/\(version)") == ["model.mlpackage", "model.mlmodelc", "receipt.json"])
        #expect(FileManager.default.fileExists(atPath: local.url.path), "the developer's file was moved")

        await rig.relaunch(catalog: ModelCatalog(entries: []))
        #expect(rig.manager.state == .installed(version: version))
    }

    @Test(arguments: [("corrupt", ModelInstallFailure.other), ("shapeMismatch", .other), ("nan", .other),
                      ("traversal", .integrity)])
    func aBadLocalArchiveIsRefusedLikeADownloadedOne(standIn: String, failure: ModelInstallFailure) async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        rig.manager.installLocalArchive(try archive(standIn))
        await rig.settled()
        #expect(rig.manager.state == .failed(failure))
        #expect(rig.names() == [])
    }

    @Test func aLocalArchiveMustMatchItsHash() async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        rig.manager.installLocalArchive(try archive("identity", sha256: ModelFixtures.sha("a")))
        await rig.settled()
        #expect(rig.manager.state == .failed(.integrity))
        #expect(rig.spy.compileCount == 0)
        #expect(rig.names() == [])
    }

    @Test func aMissingOrOversizedFileIsRefusedBeforeItIsCopied() async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        let missing = LocalModelArchive(url: rig.harness.temp.base.appending(path: "none.aar"),
                                        expectedSHA256: ModelFixtures.sha("a"))
        rig.manager.installLocalArchive(missing)
        await rig.settled()
        #expect(rig.manager.state == .failed(.other))

        // Sparse: a gigabyte and a byte, taking no space.
        let huge = rig.harness.temp.base.appending(path: "huge.aar")
        try FileManager.default.createDirectory(at: rig.harness.temp.base, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: huge.path, contents: nil)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(LocalModelArchive.maxArchiveBytes) + 1)
        try handle.close()
        rig.manager.installLocalArchive(LocalModelArchive(url: huge, expectedSHA256: ModelFixtures.sha("a")))
        await waitUntil("the refusal") { rig.manager.state == .failed(.integrity) }
        #expect(rig.names() == nil, "something was written for it")
    }

    /// The caller passes the same launch argument every time.
    @Test func askingForTheInstalledArchiveAgainDoesNothing() async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        let local = try archive("identity")
        rig.manager.installLocalArchive(local)
        await rig.settled()
        rig.manager.installLocalArchive(local)
        await settle()
        #expect(rig.spy.compileCount == 1)

        // Also before the store has been read.
        let next = rig.makeManager(catalog: ModelCatalog(entries: []))
        #expect(next.installLocalArchive(local))
        await rig.launch(next)
        await settle()
        #expect(next.isModelReady)
        #expect(rig.spy.compileCount == 1)
    }

    @Test func oneAskedForBeforeLaunchRunsOnceTheStoreIsRead() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        let manager = rig.makeManager(catalog: ModelCatalog(entries: []))
        #expect(manager.installLocalArchive(try archive("gains")))
        await settle()
        #expect(rig.spy.compileCount == 0)
        await rig.launch(manager)
        await waitUntil("the install", timeout: .seconds(30)) { manager.isModelReady }
    }

    @Test func replacingTheLocalModelRemovesTheOldOneOnlyOnceTheNewOneWorks() async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        rig.manager.installLocalArchive(try archive("identity"))
        await rig.settled()
        let first = try #require(rig.manager.readyModel)

        // The new one gets as far as its first prediction, and fails.
        rig.manager.installLocalArchive(try archive("nan"))
        await rig.settled()
        #expect(rig.manager.readyModel == first)
        #expect(rig.manager.state == .installed(version: first.modelID.version))
        #expect(rig.manager.lastInstallFailure == .other)
        #expect(rig.names("local") == [first.modelID.version])

        rig.manager.installLocalArchive(try archive("gains"))
        await rig.settled()
        let second = try #require(rig.manager.readyModel)
        #expect(second != first)
        #expect(rig.names("local") == [second.modelID.version])
    }

    @Test func cancellingAReplacementKeepsTheModelThatWasThere() async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        rig.manager.installLocalArchive(try archive("identity"))
        await rig.settled()
        let first = try #require(rig.manager.readyModel)
        let compile = HoldPoint()
        rig.spy.set { $0.beforeCompile = { await compile.pass() } }
        rig.manager.installLocalArchive(try archive("gains"))
        await waitUntil("the compile") { compile.arrivals == 1 }
        #expect(!rig.manager.isModelReady)

        rig.manager.cancel()

        // The old model is still there, but not to be loaded beside whatever
        // Core ML is still doing.
        #expect(rig.manager.isModelInstalled)
        await settle()
        #expect(!rig.manager.isModelReady)
        compile.open()
        await waitUntil("the old model to be ready", timeout: ModelInstallRig.coreMLTimeout) { rig.manager.isModelReady }
        #expect(rig.manager.readyModel == first)
        #expect(rig.names() == ["local"])
        #expect(rig.names("local") == [first.modelID.version])
    }

    /// Set aside is not gone: another installed model is used meanwhile.
    @Test func aModelThatWillNotLoadGivesWayToAnotherThatIsInstalled() async throws {
        let rig = try ModelInstallRig()
        defer { rig.cleanup() }
        await rig.install()
        rig.manager.installLocalArchive(try archive("gains"))
        await rig.settled()
        let local = try #require(rig.manager.readyModel)
        await rig.relaunch()
        let catalog = try #require(rig.manager.readyModel)
        #expect(catalog.reference == rig.entry.reference)
        try rig.damageCompiledModel()
        rig.spy.set { $0.beforeCompile = { throw SeparationError.modelUnavailable } }

        await #expect(throws: SeparationError.modelUnavailable) { _ = try await rig.manager.loader(for: catalog)() }

        #expect(rig.manager.readyModel?.reference == local.reference)
        #expect(rig.receipt() != nil)
    }

    @Test func itIsRefusedWhileASeparationMayBeUsingTheModel() async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        rig.isModelInUse = true
        #expect(!rig.manager.installLocalArchive(try archive("identity")))
        await settle()
        #expect(rig.manager.state == .unavailable)
    }

    /// Only the package is taken from an archive: a receipt or a compiled
    /// model smuggled in beside it never reaches the store.
    @Test func whateverElseAnArchiveCarriesIsLeftBehind() async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        let work = try StemFixtures.makeTemporaryDirectory("strays")
        defer { try? FileManager.default.removeItem(at: work) }
        let package = try StemFixtures.extract(StemFixtures.url(of: "standin-identity.aar"), into: work.appending(path: "x"))
        var entries = ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel"].map { name in
            StemFixtures.TestArchive.Entry(path: "any.mlpackage/\(name)", type: "F",
                                           data: try? Data(contentsOf: package.appending(path: name)))
        }
        entries.append(.init(path: "any.mlpackage/Data/com.apple.CoreML/weights", type: "D"))
        entries += ["receipt.json", "model.mlmodelc/evil", ".staging-x/evil"].map {
            StemFixtures.TestArchive.Entry(path: $0, type: "F", data: Data("stray".utf8))
        }
        let url = work.appending(path: "strays.aar")
        try StemFixtures.TestArchive.write(entries, to: url)

        rig.manager.installLocalArchive(LocalModelArchive(url: url, expectedSHA256: try EngineFixtures.sha256(url)))
        await rig.settled()

        let version = try #require(rig.manager.readyModel).modelID.version
        #expect(rig.names("local/\(version)") == ["model.mlpackage", "model.mlmodelc", "receipt.json"])
        #expect(rig.names("local/\(version)/model.mlmodelc")?.contains("evil") == false)
    }

    @Test func aPackageWithoutItsPartsIsAnIntegrityFailure() async throws {
        let rig = try await rig()
        defer { rig.cleanup() }
        let work = try StemFixtures.makeTemporaryDirectory("layout")
        defer { try? FileManager.default.removeItem(at: work) }
        for (index, path) in ["model.mlpackage/Manifest.json", "model.mlpackage/Data/com.apple.CoreML/model.mlmodel"].enumerated() {
            let url = work.appending(path: "\(index).aar")
            try StemFixtures.TestArchive.write([.init(path: path, type: "F", data: Data("{}".utf8))], to: url)
            rig.manager.installLocalArchive(LocalModelArchive(url: url, expectedSHA256: try EngineFixtures.sha256(url)))
            await rig.settled()
            #expect(rig.manager.state == .failed(.integrity))
            #expect(rig.spy.compileCount == 0)
        }
    }
}

@MainActor
struct LocalModelArchiveVersionTests {

    @Test func theVersionIsTheModelsOwnWhenItIsSafeAndTheDigestOtherwise() {
        let archive = LocalModelArchive(url: URL(filePath: "/x.aar"), expectedSHA256: " \(ModelFixtures.sha("A"))\n")
        #expect(archive.expectedSHA256 == ModelFixtures.sha("a"), "as `shasum` prints it, trimmed and lowercased")
        #expect(archive.version(embedded: "htdemucs-955717e8-v1") == "htdemucs-955717e8-v1")
        let tooLongToLog = String(repeating: "a", count: 60)
        #expect(ModelStore.isSafePathComponent(tooLongToLog))
        for unsafe in [nil, "", "../x", "V 1", ".hidden", tooLongToLog] {
            #expect(archive.version(embedded: unsafe) == "sha-aaaaaaaaaaaa")
        }
    }
}
#endif

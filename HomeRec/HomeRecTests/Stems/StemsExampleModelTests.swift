//
//  StemsExampleModelTests.swift
//  HomeRecTests
//
//  The example model: what each mode's pretend download does, and that the
//  app's own wiring, launched with the developer's arguments, takes it from the
//  terms to the named end without a request. Time is scripted throughout.
//

#if DEBUG
import Foundation
import Testing
@testable import HomeRec

@MainActor
@Suite(.serialized)
struct StemsExampleModelTests {

    private nonisolated static let sha = String(repeating: "ab", count: 32)
    private nonisolated static let archive = LocalModelArchive(
        url: URL(fileURLWithPath: "/models/a.aar", isDirectory: false), expectedSHA256: sha)

    // MARK: The arguments

    struct Row: Sendable, CustomTestStringConvertible {
        var path: String?
        var sha256: String?
        let mode: String
        let expected: StemsDevSession.Request
        var testDescription: String { "\(mode) \(path ?? "-") \(sha256?.prefix(6) ?? "-")" }
    }

    nonisolated static let rows: [Row] = [
        Row(path: "/models/a.aar", sha256: sha, mode: "slow", expected: .example(.slow, archive)),
        Row(path: "/models/a.aar", sha256: sha, mode: "fail", expected: .example(.fail, archive)),
        Row(mode: "fail", expected: .example(.fail, nil)),
        Row(mode: "missing", expected: .example(.missing, nil)),
        Row(mode: "slow", expected: .refused("the slow example needs the archive and its SHA-256")),
        Row(path: "/models/a.aar", mode: "missing", expected: .refused("the archive's SHA-256 is missing")),
        // A typo must not fall back to installing the archive and turning Stems on.
        Row(path: "/models/a.aar", sha256: sha, mode: "slwo",
            expected: .refused("the example mode must be slow, fail or missing")),
    ]

    @Test("The mode decides what the arguments ask for", arguments: rows)
    func request(_ row: Row) {
        #expect(StemsDevSession.Request(path: row.path, sha256: row.sha256, exampleMode: row.mode) == row.expected)
    }

    @Test("The entry says it is an example of 48 MB, and is well formed")
    func entry() throws {
        let catalog = StemsExampleModel.catalog(archiveSHA256: Self.sha)
        #expect(catalog.problems().isEmpty)
        let entry = try #require(catalog.recommended())
        #expect(entry.displayName == "Example model")
        #expect(entry.licence.statement == "Example license")
        #expect(!entry.publisher.isEmpty && !entry.trainingData.isEmpty)
        #expect(StemsCopy.size(entry.archiveBytes) == "48 MB")
        #expect(!ModelCatalog.shipped.entries.contains { $0.id == entry.id })
    }

    @Test("Only the example entry is excused from its pinned size")
    func sizeExemption() throws {
        let example = try #require(StemsExampleModel.catalog(archiveSHA256: Self.sha).recommended())
        #expect(ModelArchiveOrigin.catalog(example).exactArchiveBytes == nil)
        let other = ModelFixtures.entry()
        #expect(ModelArchiveOrigin.catalog(other).exactArchiveBytes == other.archiveBytes)
    }

    // MARK: The pretend download

    private struct Rig {
        let temporary = TemporaryModelStore()
        let clock = ManualPollClock()
        let named: URL
        let permit: ModelDownloadPermit
        let downloader: StemsExampleDownloader

        init(_ mode: StemsExampleModel.Mode, hasArchive: Bool = true) throws {
            named = temporary.base.appending(path: "named.aar")
            try FileManager.default.createDirectory(at: temporary.base, withIntermediateDirectories: true)
            try Data("the named archive".utf8).write(to: named)
            let catalog = StemsExampleModel.catalog(archiveSHA256: StemsExampleModelTests.sha)
            let entry = try #require(catalog.recommended())
            try temporary.store.recordAcknowledgment(of: entry)
            permit = try temporary.store.downloadPermit(for: entry, in: catalog)
            downloader = StemsExampleDownloader(store: temporary.store, mode: mode,
                                                archive: hasArchive ? named : nil, clock: clock)
        }

        var stagingDirectories: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: temporary.root.path)) ?? [])
                .filter { $0.hasPrefix(ModelStore.stagingPrefix) }
        }
    }

    private final class Reports {
        var received: [Int64] = []
        var error: ModelDownloadError?
        var archive: DownloadedModelArchive?
        var isOver = false
    }

    private func start(_ rig: Rig, _ reports: Reports) -> Task<Void, Never> {
        Task {
            do throws(ModelDownloadError) {
                reports.archive = try await rig.downloader.download(rig.permit) { reports.received.append($0.received) }
            } catch {
                reports.error = error
            }
            reports.isOver = true
        }
    }

    /// Lets `steps` waits of the downloader's pass, or fewer if it ends first.
    private func pass(_ steps: Int, _ rig: Rig, _ reports: Reports) async {
        for _ in 0..<steps {
            await waitUntil("the next wait") { rig.clock.sleeperCount == 1 || reports.isOver }
            rig.clock.advance(by: StemsExampleModel.stepInterval)
        }
    }

    @Test("A slow download advances only with the clock, then delivers a copy of the named file")
    func slow() async throws {
        let rig = try Rig(.slow)
        defer { rig.temporary.cleanup() }
        let reports = Reports()
        let task = start(rig, reports)
        await waitUntil("the first wait") { rig.clock.sleeperCount == 1 }
        #expect(reports.received.isEmpty)
        await pass(StemsExampleModel.slowSteps - 1, rig, reports)
        await waitUntil("the last wait") { rig.clock.sleeperCount == 1 }
        #expect(!reports.isOver)
        rig.clock.advance(by: StemsExampleModel.stepInterval)
        await task.value

        let total = rig.permit.entry.archiveBytes
        #expect(reports.received.count == StemsExampleModel.slowSteps)
        #expect(reports.received == reports.received.sorted())
        #expect(reports.received.last == total)
        let archive = try #require(reports.archive)
        #expect(try Data(contentsOf: archive.archive) == Data(contentsOf: rig.named))
        #expect(rig.stagingDirectories == [archive.staging.lastPathComponent])
    }

    @Test("An oversized example archive is refused before copying it")
    func oversized() async throws {
        let rig = try Rig(.slow)
        defer { rig.temporary.cleanup() }
        let file = try FileHandle(forWritingTo: rig.named)
        try file.truncate(atOffset: UInt64(LocalModelArchive.maxArchiveBytes) + 1)
        try file.close()

        let reports = Reports()
        let task = start(rig, reports)
        await pass(StemsExampleModel.slowSteps, rig, reports)
        await task.value
        #expect(reports.error == .other(.file))
        #expect(reports.archive == nil)
        #expect(rig.stagingDirectories.isEmpty)
    }

    @Test("A slow download ends at once when its task or the downloader is cancelled", arguments: [false, true])
    func cancelled(byDownloader: Bool) async throws {
        let rig = try Rig(.slow)
        defer { rig.temporary.cleanup() }
        let reports = Reports()
        let task = start(rig, reports)
        await pass(3, rig, reports)
        await waitUntil("a wait") { rig.clock.sleeperCount == 1 }
        let reported = reports.received
        if byDownloader { rig.downloader.cancel() } else { task.cancel() }
        await waitUntil("the end") { reports.isOver }
        #expect(reports.error == .cancelled)
        #expect(reports.received == reported, "the download went on after it was cancelled")
        #expect(rig.clock.sleeperCount == 0)
        #expect(rig.stagingDirectories.isEmpty)
    }

    @Test("A failing download gets part of the way and loses the connection")
    func failing() async throws {
        let rig = try Rig(.fail)
        defer { rig.temporary.cleanup() }
        let reports = Reports()
        let task = start(rig, reports)
        await pass(StemsExampleModel.failingSteps, rig, reports)
        await task.value
        #expect(reports.error == .other(.network))
        #expect(reports.received.count == StemsExampleModel.failingSteps)
        #expect((reports.received.last ?? 0) < rig.permit.entry.archiveBytes)
        #expect(rig.stagingDirectories.isEmpty)
    }

    @Test("A missing file is refused at once, as a 404 is")
    func missing() async throws {
        let rig = try Rig(.missing, hasArchive: false)
        defer { rig.temporary.cleanup() }
        let reports = Reports()
        await start(rig, reports).value
        #expect(reports.error == .withdrawn)
        #expect(reports.received.isEmpty)
        #expect(rig.clock.sleepsBegun == 0)
        #expect(rig.stagingDirectories.isEmpty)
    }

    // MARK: Through the app

    /// The app launched in `mode`, with a server standing by that must hear
    /// nothing, and the panel at "Off, no model".
    private func launched(_ mode: StemsExampleModel.Mode,
                          sha256: String? = nil) async throws -> (StemsAppRig, DownloadHarness) {
        let rig = try StemsAppRig()
        let server = DownloadHarness(payload: Data("unused".utf8))
        rig.offer = server
        try rig.nameArchive("gains", sha256: sha256)
        rig.defaults.set(mode.rawValue, forKey: StemsFeature.devExampleModeDefaultsKey)
        await rig.launch()
        await waitUntil("the panel") { rig.components.status.settings == .off }
        return (rig, server)
    }

    private func exampleFolder(_ rig: StemsAppRig, _ mode: StemsExampleModel.Mode) -> URL {
        StemsExampleModel.dataFolder(inAppDataFolder: rig.appDataFolder, mode: mode)
    }

    /// Moves time on until the download is over.
    private func passDownload(_ rig: StemsAppRig) async {
        // The permit and the copy run on other queues. Advance only real
        // waits so a busy Mac cannot use up the ticks before the first step.
        await waitUntil("the example download to finish") {
            guard case .downloading = rig.models.state else { return true }
            if rig.clock.sleeperCount > 0 { rig.clock.advance(by: StemsExampleModel.stepInterval) }
            return false
        }
    }

    private func pressDownload(_ rig: StemsAppRig) {
        rig.components.status.chooseOn(in: .settings)
        guard let entry = rig.components.status.entryAskedAbout(in: .settings) else {
            Issue.record("no terms")
            return
        }
        #expect(StemsConsent(entry).downloadTitle == StemsCopy.download(bytes: StemsExampleModel.archiveBytes))
        rig.components.status.confirmDownload()
    }

    @Test("The session offers the example, and neither installs it nor turns Stems on", arguments: StemsExampleModel.Mode.allCases)
    func offersOnly(mode: StemsExampleModel.Mode) async throws {
        let (rig, server) = try await launched(mode)
        defer { Task { await rig.tearDown() }; server.cleanup() }
        await settle()
        #expect(rig.models.state == .notInstalled)
        #expect(rig.models.offeredEntry?.id == StemsExampleModel.id)
        #expect(!rig.queue.isEnabled)
        #expect(rig.defaults.object(forKey: StemsFeature.enabledPreferenceKey) == nil)
        #expect(rig.names(in: rig.appDataFolder) == nil)
        #expect(server.server.requests.isEmpty)
        #expect(rig.devLines.first?.contains("example model") == true)
    }

    @Test("Slow: downloading, then a model installed from the named archive, apart from the developer's own",
          .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
    func slowThroughTheApp() async throws {
        let (rig, server) = try await launched(.slow)
        defer { Task { await rig.tearDown() }; server.cleanup() }
        pressDownload(rig)
        guard case .downloading = rig.models.state else {
            Issue.record("not downloading: \(rig.models.state)")
            return
        }
        #expect(rig.defaults.bool(forKey: StemsExampleModel.preferenceKey(for: .slow)))
        await passDownload(rig)
        await waitUntil("the model", timeout: ModelInstallRig.coreMLTimeout) { rig.models.isModelReady }
        #expect(rig.models.lastInstallFailure == nil)
        #expect(rig.models.modelReference?.hasPrefix(StemsExampleModel.id + "@") == true)
        #expect(rig.queue.isEnabled)
        let folder = exampleFolder(rig, .slow)
        #expect(rig.names(in: ModelStore.root(inAppDataFolder: folder))?.contains(StemsExampleModel.id) == true)
        #expect(rig.names(in: rig.modelsFolder) == nil)
        #expect(server.server.requests.isEmpty)
    }

    @Test("Fail and missing: the download's own error reaches the manager, and Stems stays wanted until the next launch",
          arguments: [StemsExampleModel.Mode.fail, .missing])
    func failuresThroughTheApp(mode: StemsExampleModel.Mode) async throws {
        let (rig, server) = try await launched(mode)
        defer { Task { await rig.tearDown() }; server.cleanup() }
        let error: ModelDownloadError = mode == .fail ? .other(.network) : .withdrawn
        let failure: ModelInstallFailure = mode == .fail ? .other : .downloadNotAvailable
        #expect(error.installFailure == failure)
        pressDownload(rig)
        await waitUntil("the download to start") { rig.models.state != .notInstalled }
        await passDownload(rig)
        await waitUntil("the failure") { rig.models.state == .failed(failure) }
        #expect(rig.models.lastInstallFailure == failure)
        let shown: StemsModelProblem = mode == .fail ? .download : .downloadNotAvailable
        await waitUntil("the panel to say so") { rig.components.status.settings == .on(.failed(shown)) }
        #expect(rig.defaults.bool(forKey: StemsExampleModel.preferenceKey(for: mode)))
        #expect(rig.defaults.object(forKey: StemsFeature.enabledPreferenceKey) == nil)
        #expect(server.server.requests.isEmpty)

        // scripts/stems/try-example.sh counts on this: it stores no choice, and
        // removes nothing for these two.
        await rig.startNextLaunch()
        await rig.launch()
        await waitUntil("Off again") { rig.components.status.settings == .off }
        #expect(!rig.defaults.bool(forKey: StemsExampleModel.preferenceKey(for: mode)))
        #expect(!rig.components.status.isModelHere)
    }

    @Test("A wrong SHA-256 fails the example as a damaged download",
          .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"))
    func wrongHash() async throws {
        let (rig, server) = try await launched(.slow, sha256: Self.sha)
        defer { Task { await rig.tearDown() }; server.cleanup() }
        pressDownload(rig)
        await passDownload(rig)
        await waitUntil("the refusal", timeout: ModelInstallRig.coreMLTimeout) { rig.models.state == .failed(.integrity) }
        #expect(!rig.models.isModelInstalled)
    }

    // MARK: The developer's own Stems

    /// Every file under `folder`, with its bytes.
    private func files(in folder: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        while let file = enumerator?.nextObject() as? URL {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            found[String(file.path.dropFirst(folder.path.count))] = try Data(contentsOf: file)
        }
        return found
    }

    /// A developer's session that leaves a model and a queued take behind, then
    /// an example one: found with no model (which turns its own Stems off), and
    /// taken through Download to a recording of its own.
    @Test("An example run leaves the developer's choice, model and queue as they were",
          .enabled(if: StemsCoreMLGate.isEnabled, "HR_COREML=0: Core ML tests are run on the dev Mac"),
          arguments: [false, true])
    func leavesTheDevelopersStemsAlone(downloads: Bool) async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        try await rig.launch(installing: "gains")
        _ = try await rig.recordTake()
        await rig.queue.waitUntilSettled()
        // Downloading would turn On a choice that is unmade; finding no model
        // would turn Off one that is On.
        let choice: Bool? = downloads ? nil : true
        if let choice { rig.defaults.set(choice, forKey: StemsFeature.enabledPreferenceKey) }
        await rig.startNextLaunch()

        let queueBefore = try Data(contentsOf: rig.queueFile)
        let modelsBefore = try files(in: rig.modelsFolder)
        #expect(try rig.readQueueFile().jobs.count == 1)
        #expect(!modelsBefore.isEmpty)

        // The mode's choice is On from an earlier run, with no model left.
        rig.defaults.set(true, forKey: StemsExampleModel.preferenceKey(for: .slow))
        rig.defaults.set("slow", forKey: StemsFeature.devExampleModeDefaultsKey)
        await rig.launch()
        await waitUntil("the panel") { rig.components.status.settings == .off }
        await rig.queue.waitUntilSettled()
        if downloads {
            pressDownload(rig)
            await passDownload(rig)
            await waitUntil("the model", timeout: ModelInstallRig.coreMLTimeout) { rig.models.isModelReady }
            _ = try await rig.recordTake()
            await rig.queue.waitUntilSettled()
            #expect(rig.queue.jobs.count == 1)
        }
        await rig.startNextLaunch()

        #expect(rig.defaults.object(forKey: StemsFeature.enabledPreferenceKey) as? Bool == choice)
        #expect(try Data(contentsOf: rig.queueFile) == queueBefore)
        #expect(try files(in: rig.modelsFolder) == modelsBefore)
        let example = StemJobStore.directory(inAppDataFolder: exampleFolder(rig, .slow))
            .appendingPathComponent(StemJobStore.fileName)
        #expect(FileManager.default.fileExists(atPath: example.path) == downloads)
    }

    @Test("Without the mode nothing is offered, as before")
    func noModeNoExample() async throws {
        let rig = try StemsAppRig()
        defer { Task { await rig.tearDown() } }
        await rig.launch()
        #expect(rig.models.offeredEntry == nil)
        #expect(rig.models.state == .unavailable)
    }
}
#endif

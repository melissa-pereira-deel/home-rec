//
//  StemLayout.swift
//  HomeRec
//
//  Where a take's stems live on disk, and how they get there.
//
//  The promise: stems appear beside the mix all at once, in one correctly
//  named folder, or not at all. Nothing partial is ever visible to the user or
//  to `RecoveryScanner`, and nothing the app did not create is ever
//  overwritten or deleted.
//
//  How:
//  · Every stem file is written inside a hidden folder,
//    `.homerec-stems-<UUID>`, created directly inside the mix's own parent
//    directory. The files already carry their final names, so the only step
//    that makes them visible is one rename of that folder (`commit`).
//  · Same volume, by construction: the temporary folder is a child of the very
//    directory the final folder is renamed into, so both names resolve through
//    the same parent and the rename can never cross a file system (`EXDEV`).
//    `createTemporaryDirectory()` still compares the two device numbers, and
//    refuses, rather than trusting that.
//  · The rename is `renamex_np(…, RENAME_EXCL)`: atomic, and it refuses an
//    existing destination instead of replacing it. A volume that does not
//    support the flag (`ENOTSUP`, some network and FAT volumes) falls back to
//    `FileManager.moveItem`, which also refuses an existing destination but
//    checks before it renames, so on those volumes only, an empty folder
//    created in the microseconds between its check and its rename could be
//    replaced. A volume that refuses the rename outright (read-only, no
//    permission) fails the commit with its `errno` and leaves the temporary
//    folder in place for the caller to discard.
//
//  Why `RecoveryScanner` can never offer partial stems (it lists only the top
//  level of the save folder, `RecoveryScanner.swift:48-51`):
//  · `.skipsHiddenFiles` hides the temporary folder;
//  · `.skipsSubdirectoryDescendants` hides everything inside the stems folder;
//  · the stems folder's *own* entry is listed, and is rejected only because its
//    name has no audio extension (`:67-68`). Every folder name ends in
//    `" stems"` or `" stems (n)"`, so whatever follows its last dot contains a
//    space and can never be an `AudioFormat` raw value.
//  `StemRecoveryIsolationTests` pins all three against the real scanner.
//
//  Threading: a value type with no stored state beyond names, so it is
//  `nonisolated` and `Sendable`. Planning does no I/O; every method that
//  touches the disk says so, and is synchronous, so the caller chooses where
//  it runs (the job queue renames on the main actor, after its re-checks).
//

import AVFoundation
import Darwin

// MARK: - Stem file format

/// The file format a take's stems are written in. It follows the mix.
nonisolated enum StemFileFormat: String, CaseIterable, Sendable {
    /// 16-bit PCM WAV at the mix's rate: for WAV takes, and for M4A takes,
    /// whose stems stay lossless rather than being re-encoded to AAC.
    case wav16
    /// 24-bit FLAC at the mix's rate. Apple's FLAC encoder always writes
    /// 24-bit (`FLACEncoder.createFile`), so there is no 16-bit FLAC to choose.
    case flac24

    /// Exhaustive, like `AudioFormat.recovery`, so a new take format has to
    /// decide what its stems are. Nil means the take is not eligible.
    static func `for`(mix: AudioFormat) -> StemFileFormat? {
        switch mix {
        case .wav:  return .wav16
        case .m4a:  return .wav16
        case .flac: return .flac24
        case .mp3:  return nil   // no encoder, so no take of ours to split
        }
    }

    /// The take format whose encoder writes these stems.
    var encoderFormat: AudioFormat {
        switch self {
        case .wav16:  return .wav
        case .flac24: return .flac
        }
    }

    var fileExtension: String { encoderFormat.fileExtension }

    var bitsPerSample: Int {
        switch self {
        case .wav16:  return 16
        case .flac24: return 24
        }
    }
}

// MARK: - Errors

nonisolated enum StemLayoutError: Error, Equatable, Sendable {
    /// The take's format has no stem format (MP3).
    case ineligibleFormat
    /// The engine reported no stems.
    case noStems
    /// The same stem appears twice, which would give two files one name.
    case duplicateStems
    /// The mix URL is not a file URL, or no name fits within the limits.
    case invalidMixName
    /// A stem's full path would exceed `PATH_MAX`.
    case pathTooLong
    /// The hidden folder could not be created beside the mix (read-only or
    /// full volume, no permission, missing parent, or the name already exists).
    case temporaryDirectoryUnavailable
    /// The hidden folder did not land on the mix's volume, so the commit
    /// could not be one atomic rename. Never expected; refused rather than
    /// assumed.
    case notSameVolume
    /// `"<base> stems"` and every suffix up to ` (99)` already exist.
    case noFreeFolderName
    /// The rename failed for a reason other than a taken name.
    case commitFailed(errno: Int32)
}

// MARK: - Layout

/// The names and places of one mix's stems: the hidden temporary folder they
/// are written in, and the folder they are committed to.
///
/// ```
/// <mix parent>/
///   recording_X.wav
///   .homerec-stems-<UUID>/           while the job runs (hidden)
///     recording_X - vocals.wav
///     …
///   recording_X stems/               after `commit`, all at once
///     recording_X - vocals.wav
///     …
/// ```
///
/// File names are `"<base> - <stem>.<ext>"` so a stem dragged out of its
/// folder still says which take it came from. Stem names are the engine's
/// `StemKind` raw values, in English on purpose: DAWs and other people's
/// machines see these names.
nonisolated struct StemLayout: Sendable, Equatable {

    /// A file or folder name's limit in bytes, as the file system stores it
    /// (APFS: 255 UTF-8 bytes).
    static let maximumNameBytes = 255
    /// A name's limit in UTF-16 units (HFS+ and SMB).
    static let maximumNameUTF16Units = 255
    /// `PATH_MAX`, which counts the terminating NUL.
    static let maximumPathBytes = Int(PATH_MAX)
    /// The highest collision suffix: `"<base> stems (99)"`. Names are budgeted
    /// for it, so every suffix up to it fits.
    static let maximumCollisionSuffix = 99
    /// The temporary folder's name is this prefix plus an upper-case UUID.
    static let temporaryDirectoryPrefix = ".homerec-stems-"

    /// The mix as it was named when the layout was planned.
    let mixURL: URL
    let fileFormat: StemFileFormat
    /// In the engine's presentation order.
    let stems: [StemKind]
    /// The mix's name without its extension, cut short at a grapheme-cluster
    /// boundary if needed so every name below fits.
    let baseName: String
    /// Where both folders live: the mix's own directory, not the save
    /// location, which may have changed since the take.
    let parentDirectory: URL
    /// The hidden folder the stems are written in. Known before it exists, so
    /// the job queue can record it before creating it.
    let temporaryDirectory: URL

    /// Private so every layout comes from `plan`, which enforces the name and
    /// path limits.
    private init(
        mixURL: URL, fileFormat: StemFileFormat, stems: [StemKind],
        baseName: String, parentDirectory: URL, temporaryDirectory: URL
    ) {
        self.mixURL = mixURL
        self.fileFormat = fileFormat
        self.stems = stems
        self.baseName = baseName
        self.parentDirectory = parentDirectory
        self.temporaryDirectory = temporaryDirectory
    }

    /// Plans the layout for one mix. Pure: reads nothing from disk and creates
    /// nothing.
    ///
    /// - Parameters:
    ///   - mixURL: the mix's *current* location. The user may have renamed it
    ///     since the take, so the name is read from here, never regenerated.
    ///   - stems: the engine's `stems`, in its order.
    ///   - format: the mix's format.
    ///   - temporaryID: names the temporary folder. A fresh one per attempt, so
    ///     a retry never meets an earlier attempt's leftovers.
    static func plan(
        forMix mixURL: URL,
        stems: [StemKind],
        format: AudioFormat,
        temporaryID: UUID = UUID()
    ) throws -> StemLayout {
        guard let fileFormat = StemFileFormat.for(mix: format) else {
            throw StemLayoutError.ineligibleFormat
        }
        guard !stems.isEmpty else { throw StemLayoutError.noStems }
        guard Set(stems).count == stems.count else { throw StemLayoutError.duplicateStems }
        guard mixURL.isFileURL else { throw StemLayoutError.invalidMixName }

        let mix = StemPath.fileURL(mixURL)
        let fullBase = mix.deletingPathExtension().lastPathComponent
        let suffixes = stems.map { fileNameSuffix(for: $0, fileFormat: fileFormat) }
            + [folderNameSuffix(collisionSuffix: maximumCollisionSuffix)]
        let baseName = truncatedBase(fullBase, toFitEachOf: suffixes)
        guard !baseName.isEmpty else { throw StemLayoutError.invalidMixName }

        let parent = mix.deletingLastPathComponent()
        let layout = StemLayout(
            mixURL: mix,
            fileFormat: fileFormat,
            stems: stems,
            baseName: baseName,
            parentDirectory: parent,
            temporaryDirectory: parent.appendingPathComponent(
                temporaryDirectoryPrefix + temporaryID.uuidString, isDirectory: true
            )
        )
        assert(layout.folderNamesNeverLookLikeAudio, "a stems folder name must never end in an audio extension")

        let deepestDirectories = [layout.temporaryDirectory, layout.folderURL(collisionSuffix: maximumCollisionSuffix)]
        for directory in deepestDirectories {
            for stem in stems {
                let path = directory.appendingPathComponent(layout.fileName(for: stem), isDirectory: false)
                guard let bytes = fileSystemByteCount(of: path),
                      bytes + 1 <= maximumPathBytes else { throw StemLayoutError.pathTooLong }
            }
        }
        return layout
    }

    // MARK: Names

    /// `"<base> - <stem>.<ext>"`.
    func fileName(for stem: StemKind) -> String {
        baseName + Self.fileNameSuffix(for: stem, fileFormat: fileFormat)
    }

    /// `"<base> stems"`, or `"<base> stems (n)"` for n ≥ 1, the ` (n)`
    /// convention `RecordingController.generateFilePath` uses for takes.
    func folderName(collisionSuffix: Int) -> String {
        baseName + Self.folderNameSuffix(collisionSuffix: collisionSuffix)
    }

    func folderURL(collisionSuffix: Int) -> URL {
        parentDirectory.appendingPathComponent(folderName(collisionSuffix: collisionSuffix), isDirectory: true)
    }

    /// Where the writer creates `stem`'s file.
    func temporaryFileURL(for stem: StemKind) -> URL {
        temporaryDirectory.appendingPathComponent(fileName(for: stem), isDirectory: false)
    }

    private static func fileNameSuffix(for stem: StemKind, fileFormat: StemFileFormat) -> String {
        " - \(stem.rawValue).\(fileFormat.fileExtension)"
    }

    private static func folderNameSuffix(collisionSuffix: Int) -> String {
        collisionSuffix == 0 ? " stems" : " stems (\(collisionSuffix))"
    }

    /// True when no folder name this layout can produce would pass
    /// `RecoveryScanner`'s extension filter. Holds by construction (the
    /// suffix always contains a space after any dot); checked in Debug and
    /// pinned by a test.
    var folderNamesNeverLookLikeAudio: Bool {
        (0...Self.maximumCollisionSuffix).allSatisfy { suffix in
            let pathExtension = (folderName(collisionSuffix: suffix) as NSString).pathExtension.lowercased()
            return AudioFormat(rawValue: pathExtension) == nil
        }
    }

    /// Whether `name` is exactly a temporary folder name: the prefix, then an
    /// upper-case UUID, and nothing else. Equivalent to
    /// `^\.homerec-stems-[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$`, checked
    /// scalar by scalar so no Unicode matching rule can widen it. This is what
    /// keeps the sweep and `discardTemporaryDirectory` away from a user's own
    /// hidden folder that merely starts the same way.
    static func isTemporaryDirectoryName(_ name: String) -> Bool {
        let scalars = Array(name.unicodeScalars)
        let prefix = Array(temporaryDirectoryPrefix.unicodeScalars)
        guard scalars.count == prefix.count + 36, Array(scalars[..<prefix.count]) == prefix else { return false }
        for (offset, scalar) in scalars[prefix.count...].enumerated() {
            if [8, 13, 18, 23].contains(offset) {
                guard scalar == "-" else { return false }
            } else {
                guard ("0"..."9").contains(scalar) || ("A"..."F").contains(scalar) else { return false }
            }
        }
        return true
    }

    // MARK: Name limits

    /// The longest prefix of `base`, cut only between grapheme clusters, for
    /// which `base + suffix` fits the name limits for every suffix.
    ///
    /// Measured as the file system will receive the name: Foundation hands
    /// paths to the kernel decomposed, so an NFC `é` (2 bytes) costs 3. No
    /// normalisation of our own is applied; the mix's spelling is reused.
    private static func truncatedBase(_ base: String, toFitEachOf suffixes: [String]) -> String {
        func fits(_ candidate: String) -> Bool {
            suffixes.allSatisfy { suffix in
                guard let size = fileSystemNameSize(of: candidate + suffix) else { return false }
                return size.bytes <= maximumNameBytes && size.utf16Units <= maximumNameUTF16Units
            }
        }
        if fits(base) { return base }
        var kept = ""
        for character in base {
            let longer = kept + String(character)
            guard fits(longer) else { break }
            kept = longer
        }
        return kept
    }

    /// The name's size as the kernel receives it, measured through the same
    /// `URL` conversion every file operation here uses.
    private static func fileSystemNameSize(of name: String) -> (bytes: Int, utf16Units: Int)? {
        let url = URL(fileURLWithPath: "/", isDirectory: true).appendingPathComponent(name, isDirectory: false)
        return url.withUnsafeFileSystemRepresentation { pointer -> (bytes: Int, utf16Units: Int)? in
            guard let pointer else { return nil }
            let stored = String(cString: pointer).dropFirst()   // the leading "/"
            guard stored.utf8.count == strlen(pointer) - 1 else { return nil }
            return (stored.utf8.count, stored.utf16.count)
        }
    }

    private static func fileSystemByteCount(of url: URL) -> Int? {
        url.withUnsafeFileSystemRepresentation { pointer in
            pointer.map { strlen($0) }
        }
    }

    // MARK: Disk estimate

    static let wavHeaderBytes = Int64(WAVWriter.headerByteCount)

    /// Header allowance per FLAC file. Measured at 110 bytes for Apple's
    /// encoder; rounded up so metadata growth never breaks the bound.
    static let flacHeaderAllowanceBytes: Int64 = 4_096

    /// The disk space one job's stems need, in bytes. The only stems size
    /// estimate in the app: the disk preflight and the UI both call it.
    ///
    /// - WAV (WAV and M4A takes): exact, `stems × (44 + frames × channels × 2)`.
    /// - FLAC (24-bit): an upper bound. Noise-like stems barely compress, so it
    ///   assumes none: `frames × channels × 3` bytes, plus 2 % for framing
    ///   (measured overhead on full-scale white noise: under 0.1 %), plus a
    ///   header allowance, with `frames` raised to the encoder's minimum
    ///   (`FLACEncoder.minimumEncodableFrames`), which a short take is padded to.
    ///
    /// - Parameters:
    ///   - frames: the mix's length, `AVAudioFile(forReading:).length`. Stems
    ///     have the mix's rate and length, so the rate itself does not matter.
    ///   - stemCount: the engine's stem count; never assumed to be four.
    /// - Returns: nil when the take is not eligible (MP3). Saturates at
    ///   `Int64.max` rather than overflowing.
    static func estimatedBytes(frames: Int64, mixFormat: AudioFormat, stemCount: Int, channelCount: Int) -> Int64? {
        guard let fileFormat = StemFileFormat.for(mix: mixFormat) else { return nil }
        let frames = max(frames, 0)
        let stemCount = Int64(max(stemCount, 0))
        let channelCount = Int64(max(channelCount, 0))

        let perFile: Int64
        switch fileFormat {
        case .wav16:
            let data = saturatingProduct(frames, channelCount, 2)
            perFile = saturatingSum(wavHeaderBytes, data)
        case .flac24:
            let encodedFrames = max(frames, Int64(FLACEncoder.minimumEncodableFrames))
            let raw = saturatingProduct(encodedFrames, channelCount, 3)
            // ⌈raw × 1.02⌉, without leaving integer arithmetic.
            let withFraming = saturatingSum(raw, saturatingSum(raw / 50, raw % 50 == 0 ? 0 : 1))
            perFile = saturatingSum(withFraming, flacHeaderAllowanceBytes)
        }
        return saturatingProduct(perFile, stemCount)
    }

    /// `estimatedBytes` for this layout's format and stems.
    func estimatedBytes(frames: Int64, channelCount: Int) -> Int64 {
        // Non-nil: a layout exists only for an eligible format.
        Self.estimatedBytes(
            frames: frames,
            mixFormat: fileFormat.encoderFormat,
            stemCount: stems.count,
            channelCount: channelCount
        ) ?? Int64.max
    }

    private static func saturatingProduct(_ factors: Int64...) -> Int64 {
        var product: Int64 = 1
        for factor in factors {
            let (result, overflow) = product.multipliedReportingOverflow(by: factor)
            if overflow { return Int64.max }
            product = result
        }
        return product
    }

    private static func saturatingSum(_ a: Int64, _ b: Int64) -> Int64 {
        let (result, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int64.max : result
    }

    // MARK: Disk operations

    /// Creates the hidden temporary folder. I/O.
    ///
    /// Exclusive: if anything already has the name, this throws and leaves it
    /// alone. The folder gets the usual `0777 & ~umask` mode, because the
    /// rename carries it over to the user-visible stems folder.
    func createTemporaryDirectory() throws {
        let created = temporaryDirectory.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return mkdir(path, 0o777) == 0
        }
        guard created else { throw StemLayoutError.temporaryDirectoryUnavailable }

        guard let folderDevice = Self.device(of: temporaryDirectory),
              let parentDevice = Self.device(of: parentDirectory),
              folderDevice == parentDevice else {
            // rmdir, not removeItem: it only ever removes the empty folder just made.
            temporaryDirectory.withUnsafeFileSystemRepresentation { path in
                if let path { _ = rmdir(path) }
            }
            throw StemLayoutError.notSameVolume
        }
    }

    /// Removes this layout's temporary folder and everything in it. I/O.
    /// Idempotent and never throws.
    func discardTemporaryDirectory() {
        Self.discardTemporaryDirectory(at: temporaryDirectory)
    }

    /// Removes a temporary folder by URL, for a caller that kept only the URL
    /// (the job queue's write-ahead cleanup list). I/O. Idempotent, never
    /// throws, and refuses any URL whose name is not exactly a temporary
    /// folder name, so a bad path can never delete a user's folder.
    ///
    /// - Returns: false when the name was refused.
    @discardableResult
    static func discardTemporaryDirectory(at url: URL) -> Bool {
        guard isTemporaryDirectoryName(url.lastPathComponent) else { return false }
        // `removeItem` on a symbolic link removes the link, never its target.
        try? FileManager.default.removeItem(at: url)
        return true
    }

    /// Whether nothing is there any more. A disk that can't say doesn't count.
    static func isDeleted(_ url: URL) -> Bool {
        var info = stat()
        return url.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &info) != 0 && errno == ENOENT } ?? false
        }
    }

    /// The stems folder an earlier attempt already committed for this mix, if
    /// there is one. I/O: lists and opens files.
    ///
    /// A folder counts only if it holds exactly this layout's files (hidden
    /// entries such as Finder's `.DS_Store` aside), each a regular file that
    /// opens with `AVAudioFile` at the mix's length and rate. That makes a
    /// crash between the rename and the queue's own bookkeeping harmless: the
    /// retried job finds its work done. Anything else is someone else's
    /// folder, and the commit will pick the next free name instead.
    ///
    /// Every suffix is checked, because a collision may have sent the earlier
    /// commit to `" stems (1)"` or beyond.
    func existingCommittedFolder(mixFrameCount: Int64, sampleRate: Double) -> URL? {
        (0...Self.maximumCollisionSuffix)
            .lazy
            .map { folderURL(collisionSuffix: $0) }
            .first { isComplete($0, mixFrameCount: mixFrameCount, sampleRate: sampleRate) }
    }

    private func isComplete(_ folder: URL, mixFrameCount: Int64, sampleRate: Double) -> Bool {
        let fileManager = FileManager.default
        guard (try? fileManager.attributesOfItem(atPath: folder.path))?[.type] as? FileAttributeType == .typeDirectory,
              let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return false }
        let visible = names.filter { !$0.hasPrefix(".") }
        let expected = stems.map(fileName(for:))
        guard visible.count == expected.count, Set(visible) == Set(expected) else { return false }

        return expected.allSatisfy { name in
            let file = folder.appendingPathComponent(name, isDirectory: false)
            guard (try? fileManager.attributesOfItem(atPath: file.path))?[.type] as? FileAttributeType == .typeRegular,
                  let audio = try? AVAudioFile(forReading: file) else { return false }
            return audio.length == mixFrameCount && audio.fileFormat.sampleRate == sampleRate
        }
    }

    private static func device(of url: URL) -> dev_t? {
        url.withUnsafeFileSystemRepresentation { path -> dev_t? in
            guard let path else { return nil }
            var info = stat()
            return stat(path, &info) == 0 ? info.st_dev : nil
        }
    }

    // MARK: Commit

    /// Renames the prepared temporary folder into place and returns the
    /// folder's final URL. I/O: renames only; it writes, verifies, flushes
    /// and deletes nothing.
    ///
    /// Tries `"<base> stems"`, then `" (1)"` up to `" (99)"`, taking the first
    /// name that is free *at the moment of the rename*: a name taken between
    /// any earlier look and this call is simply skipped. Because of that, the
    /// returned URL is the only reliable record of where the stems went; it
    /// cannot be re-derived from the take's name.
    ///
    /// Safe to call long after the stems were prepared (the job queue holds
    /// them while a take is recording and commits when it stops): nothing here
    /// depends on how long ago the folder was written.
    ///
    /// On any error the temporary folder is left exactly as it was, for the
    /// caller to commit later or discard.
    static func commit(_ prepared: PreparedStems) throws -> URL {
        try commit(prepared, rename: renameRefusingExisting, fallbackMove: moveRefusingExisting)
    }

    /// One rename attempt: 0 on success, otherwise the `errno`.
    typealias RenameAttempt = (_ source: URL, _ destination: URL) -> Int32

    /// `commit` with its two file-system calls injectable, so tests can make
    /// a destination appear between the check and the rename, or simulate a
    /// volume without `RENAME_EXCL`.
    static func commit(
        _ prepared: PreparedStems,
        rename: RenameAttempt,
        fallbackMove: RenameAttempt
    ) throws -> URL {
        let layout = prepared.layout
        for suffix in 0...maximumCollisionSuffix {
            let destination = layout.folderURL(collisionSuffix: suffix)
            var result = rename(layout.temporaryDirectory, destination)
            if result == ENOTSUP {
                result = fallbackMove(layout.temporaryDirectory, destination)
            }
            switch result {
            case 0: return destination
            case EEXIST: continue
            default: throw StemLayoutError.commitFailed(errno: result)
            }
        }
        throw StemLayoutError.noFreeFolderName
    }

    /// `renamex_np(RENAME_EXCL)`: atomic, and `EEXIST` instead of replacing
    /// whatever has the destination's name (a folder, an empty folder, a file).
    static func renameRefusingExisting(_ source: URL, _ destination: URL) -> Int32 {
        source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { return EINVAL }
                return renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
        }
    }

    /// The fallback for volumes without `RENAME_EXCL`. `moveItem` refuses an
    /// existing destination; that refusal is reported as `EEXIST` so the
    /// commit moves on to the next name. Never `replaceItemAt`, which would
    /// replace it.
    static func moveRefusingExisting(_ source: URL, _ destination: URL) -> Int32 {
        do {
            try FileManager.default.moveItem(at: source, to: destination)
            return 0
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            return EEXIST
        } catch {
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            if let underlying, underlying.domain == NSPOSIXErrorDomain {
                return Int32(underlying.code)
            }
            return EIO
        }
    }
}

// MARK: - Prepared stems

/// Stems that are completely written, verified and flushed to disk inside
/// their temporary folder, and wait only for `StemLayout.commit`.
///
/// The render job creates one after every file has been finalised, reopened
/// and checked, and after the files and the folder have been `fsync`ed. Commit
/// itself only renames, so it can run on the main actor after the job queue's
/// last re-checks, possibly much later (while a take holds the gate closed).
nonisolated struct PreparedStems: Sendable, Equatable {
    let layout: StemLayout

    var temporaryDirectory: URL { layout.temporaryDirectory }

    /// - Precondition: every file of `layout` is final, verified and synced.
    init(verifiedLayout layout: StemLayout) {
        self.layout = layout
    }
}

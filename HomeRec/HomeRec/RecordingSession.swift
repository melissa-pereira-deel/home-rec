import Foundation

/// The folder a take went to.
enum SaveFolder: Sendable {
    case chosen
    /// The chosen one was away, so `SaveLocationProviding` gave another.
    case fallback
}

/// Owns the output file from before the encoder opens it until teardown finishes.
struct RecordingSession: Sendable {
    /// Tells this take's reports apart from an earlier take's. The layers below
    /// are shared across takes and deliver asynchronously, so a report can
    /// arrive after its take has been released and another has begun.
    let id = UUID()
    /// The file reserved for this take, including while capture starts or stops.
    let fileURL: URL
    let folder: SaveFolder
    var file: RecordingDrag?
    /// The user may have been told that it records, so nobody can give up on it.
    var hasBegun = false
    /// The one close of a start that failed or was given up on, and whether the
    /// file then has sound in it. Both can ask for it, in either order (BL-199).
    var failedStartClose: Task<Bool, Never>?
}

//
//  RecordingState.swift
//  HomeRec
//
//  Single source of truth for the recording lifecycle. The view model owns
//  one RecordingState and the UI derives entirely from it, so "UI says
//  recording while nothing is written" is no longer representable.
//

import Foundation

/// Why a buffer could not be written, carried from the encoder to the view model.
///
/// Typed rather than a `String` because the two cases need opposite copy: one
/// says the audio could not be saved, the other says it was saved *completely*
/// and simply reached the format's ceiling. Telling someone their six-hour take
/// failed when it is sitting complete on disk would be the same class of
/// dishonesty as the changelog claim BL-173 had to make true.
enum WriteFailure: Error, Equatable {
    /// The WAV container's 4 GiB ceiling (BL-170). The file is complete.
    case sizeLimitReached
    /// Anything else — a full disk, an ejected volume, a refused append.
    case other(String)

    nonisolated var recorderError: RecorderError {
        switch self {
        case .sizeLimitReached: return .sizeLimitReached
        case .other(let message): return .writeFailed(message)
        }
    }
}

/// A take ended without one frame of sound in its file, whatever the format
/// (BL-186d). Thrown instead of any other error, so that nobody downstream
/// mistakes the file for a recording.
///
/// Silence is not this: zeros are sound that was captured.
nonisolated struct NoAudioCaptured: Error, Equatable, LocalizedError {
    /// Why nothing could be written, if that is the reason. The file is then
    /// left where it is.
    var writeFailure: WriteFailure?

    var errorDescription: String? { "No audio was captured for this recording" }
}

/// A recoverable failure surfaced to the user during recording.
enum RecorderError: Error, Equatable, Sendable {
    case startFailed(String)
    /// The chosen capture source can't be captured right now — the app quit, or
    /// the microphone was unplugged (BL-100/BL-130).
    ///
    /// Carries the source error rather than its string: `AudioSourceError`
    /// already writes accurate, specific copy for both cases, and flattening it
    /// into `.startFailed` discarded that and replaced it with "make sure some
    /// audio is playing" — advice that cannot work for either cause.
    case sourceUnavailable(AudioSourceError)
    /// Microphone access was refused (BL-130).
    ///
    /// Distinct from `.startFailed` because the recovery differs and getting it
    /// wrong strands the user: once denied, `AVCaptureDevice.requestAccess`
    /// returns false **immediately and without prompting**, so offering "try
    /// again" here is an infinite loop. Settings is the only way out.
    case microphoneDenied
    case stopFailed(String)
    case incompleteTake
    /// The take was stopped before any sound reached it, so there is no
    /// recording (BL-186d).
    case noAudioCaptured
    /// A start arrived while the previous take still owned its output file.
    ///
    /// Distinct from `.startFailed` because nothing is wrong and no diagnosis
    /// applies: Home Rec is closing a file, and the only thing anyone can do is
    /// the thing that already works a moment later. `.startFailed`'s copy —
    /// "make sure some audio is playing" — is actively misleading here.
    case stillFinishing
    case streamFailed(String)
    /// The encoder refused a buffer mid-take, so the file stopped growing while
    /// the recording still looked healthy (BL-173).
    case writeFailed(String)
    /// The same, before any sound was in the file.
    case nothingSaved(String)
    /// The file could not be finished because its drive went away. What it
    /// holds is there, not in the save folder.
    case driveDisconnected(String)
    /// The take reached the largest size a WAV file can hold (BL-170). Unlike
    /// every other case here, **nothing went wrong** — the file is complete.
    case sizeLimitReached
    case outputCreationFailed
    case diskFull
    case saveLocationUnavailable

    /// The underlying technical detail (e.g. a system error description).
    /// Retained for logs/diagnostics — never shown directly to the user.
    nonisolated var detail: String {
        switch self {
        case .startFailed(let detail), .stopFailed(let detail), .streamFailed(let detail),
             .writeFailed(let detail), .nothingSaved(let detail), .driveDisconnected(let detail):
            return detail
        case .sizeLimitReached:
            return "WAV data chunk reached its 4 GiB maximum"
        case .incompleteTake:
            return "M4A writer closed with buffers still pending"
        case .noAudioCaptured:
            return "the take closed without a single frame"
        case .stillFinishing:
            return "the previous take still owns its output file"
        case .sourceUnavailable(let error):
            return error.errorDescription ?? "capture source unavailable"
        case .microphoneDenied:
            return "microphone access denied"
        case .outputCreationFailed:
            return "could not create the recording file"
        case .diskFull:
            return "insufficient free disk space"
        case .saveLocationUnavailable:
            return "configured save folder is missing or unwritable"
        }
    }

    /// Plain-language, non-technical message shown to the user.
    nonisolated var message: String {
        switch self {
        case .startFailed:
            return "Home Rec couldn't start recording. Make sure some audio is playing, then try again."
        case .sourceUnavailable(let error):
            // Already written for the specific cause — the app that quit, or the
            // microphone that was unplugged.
            return error.errorDescription ?? "The capture source you chose isn't available."
        case .microphoneDenied:
            return "Home Rec doesn't have permission to use the microphone."
        case .stillFinishing:
            return "Home Rec is still finishing the last recording. Try again in a moment."
        case .stopFailed:
            return "Home Rec couldn't finish saving the recording. Check your save folder for the audio captured so far."
        case .incompleteTake:
            return "The M4A recording was saved in your save folder, but some audio at the end could not be written."
        case .noAudioCaptured:
            return "No audio was captured for this recording. Check that audio was playing, then record again."
        case .streamFailed:
            // macOS says only that it ended the capture, in the system's own
            // language. So name what does it, and don't pick one: the display is
            // the likeliest, and it is the one nobody thinks of (BL-196).
            return "Recording stopped because macOS ended the capture. This happens when the display turns off or the lid is closed, or when Screen Recording permission is turned off."
        case .writeFailed:
            // Names the outcome, not the cause: at this point we cannot tell a
            // full disk from an ejected drive or a revoked folder permission,
            // and guessing wrong sends the user to fix the wrong thing.
            return "Home Rec stopped recording because it couldn't save the audio. What was captured up to that point is still in your save folder."
        case .nothingSaved:
            return "Home Rec couldn't save any of the audio, so there is no recording. Check the disk space or choose another save folder."
        case .driveDisconnected:
            // "Should": the last seconds may be missing, and nobody can look.
            return "The drive was disconnected before Home Rec finished saving this recording. What was saved before that should still be on the drive."
        case .sizeLimitReached:
            // Deliberately not phrased as a failure. The recording is complete
            // and valid; it met a limit of the WAV format itself, and the other
            // two formats genuinely do not have one — so naming them is a real
            // remedy rather than an apology.
            return "This recording reached the largest size a WAV file can be (about 6 hours). It has been saved complete. For longer recordings, choose M4A or FLAC in settings."
        case .outputCreationFailed:
            return "Home Rec couldn’t create the recording. Check the disk space or choose another save folder."
        case .diskFull:
            return "There isn't enough free space to start recording. Free up some disk space and try again."
        case .saveLocationUnavailable:
            return "Your chosen save folder isn't available, so this recording is going to your Desktop instead."
        }
    }

    /// A suggested next step the user can take, if any.
    nonisolated var recovery: RecoverySuggestion? {
        switch self {
        case .startFailed, .stillFinishing:
            return .tryAgain
        case .sourceUnavailable:
            // Deliberately not `.tryAgain`: the app is still closed and the mic is
            // still unplugged, so retrying fails identically. The fix is to change
            // the source, which lives in the menu.
            return nil
        case .microphoneDenied:
            return .openMicrophoneSettings
        case .streamFailed:
            return .openSettings
        case .outputCreationFailed, .saveLocationUnavailable:
            return .chooseFolder
        case .stopFailed, .incompleteTake, .noAudioCaptured, .diskFull, .sizeLimitReached:
            return nil
        case .writeFailed, .nothingSaved, .driveDisconnected:
            // No `.tryAgain`: whatever stopped the write — a full disk, a
            // disconnected volume — is still true a second later, so retrying
            // fails identically. Same reasoning as `.sourceUnavailable`.
            return nil
        }
    }
}

/// A concrete recovery action offered alongside an error.
enum RecoverySuggestion: Equatable, Sendable {
    case openSettings
    /// Opens the Microphone pane specifically. Separate from `.openSettings`,
    /// which goes to Screen Recording — sending someone to the wrong pane is
    /// the failure BL-081 existed to fix.
    case openMicrophoneSettings
    case tryAgain
    case chooseFolder

    nonisolated var label: String {
        switch self {
        case .openSettings:           return "Open settings"
        case .openMicrophoneSettings: return "Open settings"
        case .tryAgain:               return "Try again"
        case .chooseFolder:           return "Choose folder…"
        }
    }
}

/// The lifecycle states of a recording session.
enum RecordingState: Equatable, Sendable {
    case idle
    case starting
    case recording
    case stopping
    case error(RecorderError)
    case recovering

    /// Whether the user may change the capture source right now (BL-111).
    ///
    /// `.error` is deliberately **true**: changing the source is one of the ways
    /// a user fixes an error (the selected app quit, a mic was unplugged), so
    /// locking them out of it there would strand them.
    ///
    /// ⚠️ Written as an exhaustive switch with **no `default`** on purpose —
    /// unlike `canTransition` below, which has one. A new state (BL-132's
    /// `.paused`) must become a compile error here so someone decides, rather
    /// than silently inheriting "false". Do not copy the escape hatch up.
    nonisolated var allowsCaptureSourceChange: Bool {
        switch self {
        case .idle, .error:
            return true
        case .starting, .recording, .stopping, .recovering:
            return false
        }
    }

    /// Whether Sparkle may check for or install an update right now (BL-034).
    ///
    /// Installing an update quits and relaunches the app. Doing that with a take
    /// open destroys it: the encoder never reaches `finalize()`, so a WAV keeps a
    /// header claiming length it doesn't have, an M4A loses its `moov` atom, and
    /// a FLAC is simply unplayable until repaired. This is data safety, not
    /// politeness — the whole reason BL-016 and BL-140 exist.
    ///
    /// `.stopping` is included precisely because it is the *most* dangerous
    /// moment: that is when the file is being finalized.
    ///
    /// This currently returns exactly what `allowsCaptureSourceChange` returns,
    /// and is deliberately **not** folded into it. They answer different
    /// questions — "may the user retarget capture?" versus "may we terminate this
    /// process?" — and a future state can easily need one and not the other.
    ///
    /// ⚠️ **Necessary, not sufficient.** `.error` is entered before a failed
    /// take has finished closing its file, so the state can say yes while an
    /// encoder is still open. Callers deciding whether to end the process ask
    /// `RecorderViewModel.allowsProcessTermination`, which adds that (BL-171c).
    ///
    /// ⚠️ Exhaustive with **no `default`**, for the same reason as above: a new
    /// state must become a compile error so someone decides.
    nonisolated var allowsUpdateInstall: Bool {
        switch self {
        case .idle, .error:
            return true
        case .starting, .recording, .stopping, .recovering:
            return false
        }
    }

    /// Whether moving to `next` is a legal transition from `self`.
    /// Illegal transitions (e.g. `idle → stopping`) return `false`.
    nonisolated func canTransition(to next: RecordingState) -> Bool {
        switch (self, next) {
        case (.idle, .starting):
            return true
        case (.starting, .recording),
             (.starting, .error),
             (.starting, .idle):
            return true
        case (.recording, .stopping),
             (.recording, .error),
             (.recording, .recovering):
            return true
        case (.stopping, .idle),
             (.stopping, .error):
            return true
        case (.error, .idle),
             (.error, .starting):
            return true
        case (.recovering, .recording),
             (.recovering, .stopping),
             (.recovering, .error):
            return true
        default:
            return false
        }
    }
}

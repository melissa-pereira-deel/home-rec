//
//  StemsLogEvent.swift
//  HomeRec
//
//  The only place stems log event names, tokens and field keys are spelled.
//
//  The hardware acceptance checklist reconstructs what a separation job did
//  from `log show … category == "stems"` after the fact, by grepping for these
//  names. A name typed by hand at a call site would drift from that checklist
//  without any test noticing, so callers log through `StemsLogEvent.log` and
//  never write the event string themselves. The `documented…` tables below are
//  the vocabulary: the formatter enforces them and the tests check them.
//
//  Format: one line per event, the event name, then an optional bare token
//  (`model.download start`, `model.verify ok`), then `key=value` fields.
//
//  Privacy: the line is logged `.public`, so it stays readable in a Release
//  log capture instead of collapsing to `<private>`. That is only safe because
//  no value can carry user content: every token and value must match
//  `[a-z0-9._@:+-]{1,64}` and every key `[a-z_]{1,64}`. A path (`/`), a
//  sentence (spaces), an error description or a take's name fails that check
//  and is written as `invalid` instead, and trips an assertion in Debug.
//  Identify a job by `StemsLogEvent.id(_:)`, never by the mix's name or path.
//  Lower-casing happens in that helper rather than by widening the alphabet,
//  so a value with capitals still stands out as something that was not meant
//  to be logged.
//

import Foundation
import os

/// Stems lifecycle events, logged on `Log.stems` at `.notice`.
nonisolated enum StemsLogEvent: String, CaseIterable, Sendable {
    // Separation jobs.
    case enqueue = "stems.enqueue"
    case preflight = "stems.preflight"
    case start = "stems.start"
    case pause = "stems.pause"
    case resume = "stems.resume"
    case cancel = "stems.cancel"
    case done = "stems.done"
    case fail = "stems.fail"
    case skip = "stems.skip"
    case sweep = "stems.sweep"

    // Model delivery, install and load.
    case modelDownload = "model.download"
    case modelVerify = "model.verify"
    case modelCompile = "model.compile"
    case modelInstall = "model.install"
    case modelLoad = "model.load"

    /// Why a job paused. The job queue maps its own pause reason onto these,
    /// one to one, so the log tokens are not spelled at its call sites.
    /// `eject` has no such reason: it stops one job, and only for its drive.
    nonisolated enum PauseToken: String, CaseIterable, Sendable {
        case take, lowpower, memory, battery, sleep, thermal, eject
    }

    /// The bare tokens this event may carry. Empty means the event takes none;
    /// otherwise exactly one of these is required.
    var documentedTokens: [String] {
        switch self {
        case .modelDownload: ["start", "retry", "cancel", "done", "fail"]
        case .modelVerify: ["ok", "fail"]
        case .modelInstall: ["extract", "probe", "warmup", "cancel", "done", "fail"]
        case .modelLoad: ["recompile"]
        default: []
        }
    }

    /// The field keys this event may carry. Fields are optional; an
    /// undocumented key is rejected.
    var documentedFields: [String] {
        switch self {
        case .enqueue: ["job", "dur_s"]
        case .preflight: ["job", "required_mb", "free_mb", "reserve_mb"]
        case .start: ["job", "model"]                       // model=<id>@<version>
        case .pause: ["job", "reason", "latency_ms"]
        case .resume: ["job"]
        case .cancel: ["job", "reason"]
        // runs=<how often the engine went through the recording>
        case .done: ["job", "secs", "rtf", "runs", "clamped"]       // clamped=<count>, optional
        case .fail: ["job", "reason"]
        case .skip: ["job", "reason"]
        case .sweep: ["removed"]
        // `attempt`: the retry's number (1-based). `status`: the HTTP status of
        // a failed reply. `content_length`: what the server declared, logged
        // because the downloader never trusts it.
        case .modelDownload: ["bytes", "reason", "attempt", "status", "content_length"]
        case .modelVerify: ["reason"]
        case .modelCompile: ["secs"]
        case .modelInstall: ["secs", "reason"]
        case .modelLoad: ["secs"]
        }
    }

    /// The closed set of `reason=` values, where the vocabulary fixes one.
    /// `nil` means free-form (still limited to the safe alphabet).
    var documentedReasons: [String]? {
        switch self {
        case .pause: PauseToken.allCases.map(\.rawValue)
        // `limit`: the oldest waiting job, dropped when the queue is full.
        case .cancel: ["quit", "update", "off", "user", "moved", "space", "model", "limit"]
        // `unidentified`: the recorder couldn't say which file it made.
        case .skip: ["silent", "short", "ineligible", "recovered", "unidentified"]
        // `ModelDownloadError.logReason`, for `fail` and `retry`. `withdrawn`
        // is the host's 404 or 410; the integrity reasons are `insecure` (the
        // pinned URL), `redirect`, `oversize`, `hash` and `range`.
        case .modelDownload: ["offline", "withdrawn", "space", "insecure", "redirect", "oversize", "hash", "range",
                              "truncated", "timeout", "http", "tls", "network", "file"]
        // `ModelInstallError.logReason`. `hash` and `size` are the archive on
        // disk, `archive` what extraction refused, `layout` a package without
        // its parts; `compile` to `nonfinite` are Core ML's answers in order.
        case .modelInstall: ["hash", "size", "archive", "layout", "compile", "contract", "load", "predict", "nonfinite",
                             "space", "file", "terms", "missing"]
        default: nil
        }
    }

    /// The written form of a value that failed validation.
    static let invalidValue = "invalid"

    /// A UUID as a log value: lower-cased, so it passes the alphabet check.
    static func id(_ uuid: UUID) -> String {
        uuid.uuidString.lowercased()
    }

    /// Formats one log line. Fields keep their given order.
    ///
    /// - Parameter onInvalid: called once per rejected token, key or value.
    ///   Defaults to `assertionFailure`; tests inject a recorder.
    func line(
        token: String? = nil,
        _ fields: KeyValuePairs<String, String> = [:],
        onInvalid: (String) -> Void = { assertionFailure($0) }
    ) -> String {
        var parts = [rawValue]

        let tokens = documentedTokens
        if let token {
            if tokens.contains(token) {
                parts.append(token)
            } else {
                onInvalid("\(rawValue): undocumented token")
                parts.append(Self.invalidValue)
            }
        } else if !tokens.isEmpty {
            onInvalid("\(rawValue): missing token")
            parts.append(Self.invalidValue)
        }

        let keys = documentedFields
        for (key, value) in fields {
            var safeKey = key
            if !Self.isValidKey(key) || !keys.contains(key) {
                onInvalid("\(rawValue): undocumented or malformed key")
                safeKey = Self.invalidValue
            }
            var safeValue = value
            if !Self.isValidValue(value) {
                onInvalid("\(rawValue): malformed value for \(safeKey)")
                safeValue = Self.invalidValue
            } else if key == "reason", let reasons = documentedReasons, !reasons.contains(value) {
                onInvalid("\(rawValue): undocumented reason")
                safeValue = Self.invalidValue
            }
            parts.append("\(safeKey)=\(safeValue)")
        }
        return parts.joined(separator: " ")
    }

    /// Logs this event at `.notice` on `Log.stems`.
    func log(token: String? = nil, _ fields: KeyValuePairs<String, String> = [:]) {
        let message = line(token: token, fields)
        Log.stems.notice("\(message, privacy: .public)")
    }

    // MARK: - Validation

    private static let valueCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789._@:+-")
    private static let keyCharacters = Set("abcdefghijklmnopqrstuvwxyz_")

    static func isValidValue(_ value: String) -> Bool {
        (1...64).contains(value.count) && value.allSatisfy(valueCharacters.contains)
    }

    static func isValidKey(_ key: String) -> Bool {
        (1...64).contains(key.count) && key.allSatisfy(keyCharacters.contains)
    }
}

//
//  StemsLogEvent.swift
//  HomeRec
//
//  The only place stems log event names are spelled.
//
//  The hardware acceptance checklist reconstructs what a separation job did
//  from `log show … category == "stems"` after the fact, by grepping for these
//  names. A name typed by hand at a call site would drift from that checklist
//  without any test noticing, so callers log through `StemsLogEvent.log` and
//  never write the event string themselves.
//
//  Format: one line per event, the event name, then an optional bare outcome
//  token (`model.download start`, `model.verify ok`), then `key=value` fields.
//
//  Privacy: identify a job by its id, never by the mix's file name or any
//  path. Support reports and log captures leave the machine, and a take's
//  name is the user's content. Because no field may carry user content, the
//  line is logged `.public`, which keeps it readable in a Release log capture
//  instead of collapsing to `<private>`.
//

import os

/// Stems lifecycle events, logged on `Log.stems` at `.notice`.
nonisolated enum StemsLogEvent: String, CaseIterable, Sendable {
    // Separation jobs.
    case enqueue = "stems.enqueue"        // job= dur_s=
    case preflight = "stems.preflight"    // job= required_mb= free_mb= reserve_mb=
    case start = "stems.start"            // job= model=<id>@<version>
    case pause = "stems.pause"            // job= reason=take|thermal|lowpower|memory|battery|sleep latency_ms=
    case resume = "stems.resume"          // job=
    case cancel = "stems.cancel"          // job= reason=quit|update|off|user|moved|space
    case done = "stems.done"              // job= secs= rtf=
    case fail = "stems.fail"              // job= reason=
    case sweep = "stems.sweep"            // removed=

    // Model delivery and install.
    case modelDownload = "model.download" // start bytes= | retry | done | cancel | fail reason=
    case modelVerify = "model.verify"     // ok | fail reason=
    case modelCompile = "model.compile"   // secs=

    /// Formats one log line. Fields keep their given order.
    func line(token: String? = nil, _ fields: KeyValuePairs<String, String> = [:]) -> String {
        var parts = [rawValue]
        if let token { parts.append(token) }
        for (key, value) in fields { parts.append("\(key)=\(value)") }
        return parts.joined(separator: " ")
    }

    /// Logs this event at `.notice` on `Log.stems`.
    func log(token: String? = nil, _ fields: KeyValuePairs<String, String> = [:]) {
        let message = line(token: token, fields)
        Log.stems.notice("\(message, privacy: .public)")
    }
}

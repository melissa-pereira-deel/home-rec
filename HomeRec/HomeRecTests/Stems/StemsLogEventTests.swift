//
//  StemsLogEventTests.swift
//  HomeRecTests
//
//  The hardware acceptance checklist greps the unified log for these exact
//  event names, and the lines are logged `.public`. These tests check the
//  vocabulary tables in `StemsLogEvent` (the single source) for shape, and
//  check that the formatter refuses anything that could carry a path, break
//  the one-line `key=value` format, or slip past the documented vocabulary.
//

import Testing
import Foundation
@testable import HomeRec

struct StemsLogEventTests {

    /// Formats a line and returns it with every validation complaint, instead
    /// of letting the default `assertionFailure` stop the test host.
    private func format(
        _ event: StemsLogEvent,
        token: String? = nil,
        _ fields: KeyValuePairs<String, String> = [:]
    ) -> (line: String, complaints: [String]) {
        var complaints: [String] = []
        let line = event.line(token: token, fields, onInvalid: { complaints.append($0) })
        return (line, complaints)
    }

    // MARK: - Vocabulary shape

    @Test("Every event name is unique, lower-case and prefixed stems. or model.")
    func namesAreWellFormed() {
        let names = StemsLogEvent.allCases.map(\.rawValue)
        #expect(Set(names).count == names.count)
        for name in names {
            #expect(name == name.lowercased(), "\(name) is not lower-case")
            #expect(name.hasPrefix("stems.") || name.hasPrefix("model."), "\(name) has an undocumented prefix")
            #expect(StemsLogEvent.isValidValue(name), "\(name) is outside the safe alphabet")
        }
    }

    @Test("Every documented token, key and reason passes the formatter's own checks")
    func documentedVocabularyIsWellFormed() {
        for event in StemsLogEvent.allCases {
            #expect(Set(event.documentedTokens).count == event.documentedTokens.count, "\(event) repeats a token")
            #expect(Set(event.documentedFields).count == event.documentedFields.count, "\(event) repeats a key")
            for token in event.documentedTokens {
                #expect(StemsLogEvent.isValidValue(token), "\(event): token \(token)")
            }
            for key in event.documentedFields {
                #expect(StemsLogEvent.isValidKey(key), "\(event): key \(key)")
            }
            for reason in event.documentedReasons ?? [] {
                #expect(StemsLogEvent.isValidValue(reason), "\(event): reason \(reason)")
            }
            if event.documentedReasons != nil {
                #expect(event.documentedFields.contains("reason"), "\(event) fixes reasons but has no reason field")
            }
        }
    }

    /// Every documented combination must format cleanly; otherwise the
    /// vocabulary would document a line the formatter refuses to write.
    @Test("Every documented token, key and reason formats without a complaint")
    func documentedVocabularyFormatsCleanly() {
        for event in StemsLogEvent.allCases {
            let tokens: [String?] = event.documentedTokens.isEmpty ? [nil] : event.documentedTokens
            for token in tokens {
                for key in event.documentedFields {
                    let reasons = key == "reason" ? (event.documentedReasons ?? ["engine"]) : ["1"]
                    for value in reasons {
                        let result = format(event, token: token, [key: value])
                        #expect(result.complaints.isEmpty, "\(event) \(token ?? "-") \(key)=\(value): \(result.complaints)")
                        #expect(!result.line.contains(StemsLogEvent.invalidValue))
                    }
                }
            }
        }
    }

    /// `limit` is the job queue's: the oldest waiting job, dropped when the
    /// queue is full. Logged through the default formatter, an undocumented
    /// reason would trip the assertion in the test host.
    @Test("Cancel reasons are the documented set, including the queue's capacity limit")
    func cancelReasons() {
        #expect(StemsLogEvent.cancel.documentedReasons == ["quit", "update", "off", "user", "moved", "space", "model", "limit"])
        #expect(format(.cancel, ["job": "a1", "reason": "limit"]).complaints.isEmpty)
    }

    @Test("Pause tokens are the six documented reasons")
    func pauseTokens() {
        #expect(StemsLogEvent.PauseToken.allCases.map(\.rawValue) == ["take", "lowpower", "memory", "battery", "sleep", "thermal", "eject"])
        #expect(StemsLogEvent.pause.documentedReasons == StemsLogEvent.PauseToken.allCases.map(\.rawValue))
    }

    // MARK: - Formatting

    @Test("A valid line is the event name followed by key=value fields in order")
    func validLineUnchanged() {
        let result = format(.pause, ["job": "a1", "reason": StemsLogEvent.PauseToken.take.rawValue, "latency_ms": "12"])
        #expect(result.line == "stems.pause job=a1 reason=take latency_ms=12")
        #expect(result.complaints.isEmpty)
    }

    @Test("A line can carry a documented bare token before its fields")
    func lineWithToken() {
        let download = format(.modelDownload, token: "start", ["bytes": "1024"])
        #expect(download.line == "model.download start bytes=1024")
        #expect(download.complaints.isEmpty)
        #expect(format(.modelVerify, token: "ok").line == "model.verify ok")
        #expect(format(.modelLoad, token: "recompile").line == "model.load recompile")
    }

    @Test("A line with no fields is just the event name")
    func bareLine() {
        let result = format(.resume)
        #expect(result.line == "stems.resume")
        #expect(result.complaints.isEmpty)
    }

    @Test("Job ids are lower-cased UUIDs that pass validation")
    func uuidIdIsLowerCased() {
        let uuid = UUID()
        let id = StemsLogEvent.id(uuid)
        #expect(id == uuid.uuidString.lowercased())
        let result = format(.resume, ["job": id])
        #expect(result.line == "stems.resume job=\(id)")
        #expect(result.complaints.isEmpty)
    }

    // MARK: - Rejection

    @Test("Unsafe values are written as invalid and reported", arguments: [
        "/Users/someone/Music/My Take.wav",  // a path
        "has space",                         // breaks key=value
        "two\nlines",                        // breaks one line per event
        String(repeating: "a", count: 65),   // too long
        "Engine",                            // upper case
        "",                                  // empty
    ])
    func unsafeValueIsReplaced(value: String) {
        let result = format(.fail, ["job": "a1", "reason": value])
        #expect(result.line == "stems.fail job=a1 reason=invalid")
        #expect(result.complaints.count == 1)
    }

    @Test("A 64-character value is accepted")
    func maximumLengthAccepted() {
        let value = String(repeating: "a", count: 64)
        #expect(format(.fail, ["reason": value]).complaints.isEmpty)
    }

    @Test("Malformed or undocumented keys are written as invalid")
    func badKeys() {
        #expect(format(.resume, ["Job": "a1"]).line == "stems.resume invalid=a1")
        #expect(format(.resume, ["mix": "a1"]).line == "stems.resume invalid=a1")
        #expect(format(.resume, ["mix": "a1"]).complaints.count == 1)
    }

    @Test("An undocumented token, or a missing required token, is written as invalid")
    func badTokens() {
        #expect(format(.modelDownload, token: "begin").line == "model.download invalid")
        #expect(format(.modelDownload).line == "model.download invalid")
        #expect(format(.resume, token: "ok").line == "stems.resume invalid")
        #expect(format(.resume, token: "ok").complaints.count == 1)
    }

    @Test("A reason outside a closed set is written as invalid")
    func undocumentedReason() {
        let result = format(.cancel, ["job": "a1", "reason": "bored"])
        #expect(result.line == "stems.cancel job=a1 reason=invalid")
        #expect(result.complaints.count == 1)
        #expect(format(.cancel, ["reason": "model"]).complaints.isEmpty)
    }
}

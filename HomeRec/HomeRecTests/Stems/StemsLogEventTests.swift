//
//  StemsLogEventTests.swift
//  HomeRecTests
//
//  The hardware acceptance checklist greps the unified log for these exact
//  event names, so a typo or a duplicate silently breaks the evidence trail.
//  The vocabulary is pinned here, together with the one-line `key=value`
//  format every event uses.
//

import Testing
@testable import HomeRec

struct StemsLogEventTests {

    @Test("Every event name is unique")
    func namesAreUnique() {
        let names = StemsLogEvent.allCases.map(\.rawValue)
        #expect(Set(names).count == names.count)
    }

    @Test("Every event name is lower-case and starts with stems. or model.")
    func namesAreLowercaseAndPrefixed() {
        for event in StemsLogEvent.allCases {
            let name = event.rawValue
            #expect(name == name.lowercased(), "\(name) is not lower-case")
            #expect(name.hasPrefix("stems.") || name.hasPrefix("model."), "\(name) has an undocumented prefix")
            #expect(!name.contains(" "), "\(name) contains a space")
        }
    }

    @Test("The vocabulary is exactly the documented set")
    func vocabularyMatchesTheChecklist() {
        let expected: Set<String> = [
            "stems.enqueue", "stems.preflight", "stems.start", "stems.pause", "stems.resume",
            "stems.cancel", "stems.done", "stems.fail", "stems.sweep",
            "model.download", "model.verify", "model.compile",
        ]
        #expect(Set(StemsLogEvent.allCases.map(\.rawValue)) == expected)
    }

    @Test("A line is the event name followed by key=value fields in order")
    func lineWithFields() {
        let line = StemsLogEvent.pause.line(["job": "A1", "reason": "take", "latency_ms": "12"])
        #expect(line == "stems.pause job=A1 reason=take latency_ms=12")
    }

    @Test("A line can carry a bare outcome token before its fields")
    func lineWithToken() {
        #expect(StemsLogEvent.modelDownload.line(token: "start", ["bytes": "1024"]) == "model.download start bytes=1024")
        #expect(StemsLogEvent.modelVerify.line(token: "ok") == "model.verify ok")
    }

    @Test("A line with no fields is just the event name")
    func bareLine() {
        #expect(StemsLogEvent.resume.line() == "stems.resume")
    }
}

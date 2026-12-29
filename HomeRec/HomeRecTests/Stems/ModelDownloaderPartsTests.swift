//
//  ModelDownloaderPartsTests.swift
//  HomeRecTests
//
//  The downloader's small pure parts: the progress throttle, the
//  `Content-Range` parser, the failure mapping and the log vocabulary its
//  failures are written in.
//

import Testing
import Foundation
@testable import HomeRec

struct ModelDownloaderPartsTests {

    // MARK: - Progress throttle

    @Test func theThrottleReportsAtMostOncePerIntervalButAlwaysTheEnd() {
        var throttle = ProgressThrottle(total: 1000, interval: .milliseconds(250))
        #expect(throttle.next(received: 10, now: .zero) == ModelDownloadProgress(received: 10, total: 1000))
        #expect(throttle.next(received: 20, now: .milliseconds(249)) == nil)
        #expect(throttle.next(received: 30, now: .milliseconds(250)) == ModelDownloadProgress(received: 30, total: 1000))
        #expect(throttle.next(received: 1000, now: .milliseconds(251)) == ModelDownloadProgress(received: 1000, total: 1000))
        #expect(throttle.next(received: 1000, now: .seconds(5)) == nil, "the end is reported once")
    }

    @Test func theThrottleNeverGoesBackwards() {
        var throttle = ProgressThrottle(total: 1000, interval: .milliseconds(250))
        _ = throttle.next(received: 600, now: .zero)
        #expect(throttle.next(received: 100, now: .seconds(1)) == nil)
        #expect(throttle.next(received: 600, now: .seconds(2)) == nil)
        #expect(throttle.next(received: 700, now: .seconds(3)) == ModelDownloadProgress(received: 700, total: 1000))
    }

    // MARK: - Content-Range

    @Test func contentRangeParsesTheForms206Uses() {
        #expect(ContentRange("bytes 100-199/200") == ContentRange(start: 100, end: 199, total: 200))
        #expect(ContentRange("  BYTES 0-0/1 ") == ContentRange(start: 0, end: 0, total: 1))
        #expect(ContentRange("bytes 5-9/*")?.total == nil)
    }

    @Test(arguments: ["bytes */200", "bytes 10-5/200", "bytes 0-200/200", "items 0-1/2", "bytes 0-1", "bytes a-1/2",
                      "bytes 0-1/x", "", "bytes -1-5/10"])
    func malformedContentRangesAreRejected(header: String) {
        #expect(ContentRange(header) == nil)
    }

    // MARK: - Failure mapping

    @Test func everyFailureMapsToTheInstallStateTheRowShows() {
        #expect(ModelDownloadError.offline.installFailure == .offline)
        #expect(ModelDownloadError.withdrawn.installFailure == .downloadNotAvailable)
        #expect(ModelDownloadError.noSpace(requiredBytes: 7).installFailure == .noSpace(requiredBytes: 7))
        #expect(ModelDownloadError.cancelled.installFailure == nil)
        for integrity in [ModelDownloadError.Integrity.insecureURL, .insecureRedirect, .oversize, .hash, .contentRange] {
            #expect(ModelDownloadError.integrity(integrity).installFailure == .integrity)
        }
        for other in [ModelDownloadError.Other.truncated, .timeout, .http(status: 500), .tls, .network, .file] {
            #expect(ModelDownloadError.other(other).installFailure == .other)
        }
    }

    // MARK: - Log vocabulary

    private static let everyLoggedFailure: [ModelDownloadError] = [
        .offline, .withdrawn, .noSpace(requiredBytes: 1),
        .integrity(.insecureURL), .integrity(.insecureRedirect), .integrity(.oversize), .integrity(.hash),
        .integrity(.contentRange),
        .other(.truncated), .other(.timeout), .other(.http(status: 503)), .other(.tls), .other(.network), .other(.file),
    ]

    @Test func everyFailureReasonIsInTheDocumentedVocabulary() {
        let reasons = StemsLogEvent.modelDownload.documentedReasons ?? []
        for failure in Self.everyLoggedFailure {
            #expect(reasons.contains(failure.logReason), "\(failure) logs \(failure.logReason)")
        }
        #expect(Set(Self.everyLoggedFailure.map(\.logReason)) == Set(reasons), "no documented reason is unused")
    }

    @Test func aWithdrawnAssetLogsTheRulingsExactLine() {
        var invalid: [String] = []
        let line = StemsLogEvent.modelDownload.line(token: "fail", ["reason": ModelDownloadError.withdrawn.logReason]) {
            invalid.append($0)
        }
        #expect(line == "model.download fail reason=withdrawn")
        #expect(invalid.isEmpty)
    }

    @Test func theDownloadLinesUseOnlyDocumentedFields() {
        var invalid: [String] = []
        let record: (String) -> Void = { invalid.append($0) }
        let lines = [
            StemsLogEvent.modelDownload.line(token: "start", ["bytes": "84123456"], onInvalid: record),
            StemsLogEvent.modelDownload.line(token: "retry", ["attempt": "1", "reason": "network"], onInvalid: record),
            StemsLogEvent.modelDownload.line(token: "fail", ["reason": "http", "status": "503"], onInvalid: record),
            StemsLogEvent.modelDownload.line(token: "done", ["bytes": "84123456", "content_length": "84123456"],
                                             onInvalid: record),
            StemsLogEvent.modelDownload.line(token: "cancel", onInvalid: record),
            StemsLogEvent.modelVerify.line(token: "fail", ["reason": "hash"], onInvalid: record),
        ]
        #expect(invalid.isEmpty, "\(invalid)")
        #expect(lines[1] == "model.download retry attempt=1 reason=network")
        #expect(lines[3] == "model.download done bytes=84123456 content_length=84123456")
    }

    @Test func anUndocumentedDownloadReasonIsRejected() {
        var invalid: [String] = []
        let line = StemsLogEvent.modelDownload.line(token: "fail", ["reason": "gone"]) { invalid.append($0) }
        #expect(line == "model.download fail reason=invalid")
        #expect(invalid.count == 1)
    }
}

//
//  OtherCopy.swift
//  HomeRecTests
//
//  Another running copy of the app, as far as `StemsProcessLock` can tell: a
//  real process that holds the lock on a stems folder until it is killed.
//

import Foundation
import Testing
@testable import HomeRec

nonisolated final class OtherCopy: @unchecked Sendable {
    /// Takes the lock and says so, then waits for an end of input that never
    /// comes: only a signal ends it, as a crash would. If the test's own app
    /// has the lock it gives up, so that the test fails and doesn't hang.
    private static let script = """
    use Fcntl ":flock"; $| = 1; alarm(30);
    open(my $file, ">>", $ARGV[0]) or die; flock($file, LOCK_EX) or die; alarm(0);
    print "held\\n"; <STDIN>;
    """

    private let process = Process()
    private let input = Pipe()

    /// Returns once the process has the lock.
    init(holdingLockIn stemsDirectory: URL) async throws {
        try FileManager.default.createDirectory(at: stemsDirectory, withIntermediateDirectories: true)
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", Self.script, stemsDirectory.appendingPathComponent(StemsProcessLock.fileName).path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let said = await StemsBackgroundIO.run { output.fileHandleForReading.availableData }
        #expect(String(decoding: said, as: UTF8.self) == "held\n", "the other process has no lock")
    }

    deinit { crash() }

    /// Ends it with no chance to clean up after itself.
    func crash() {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

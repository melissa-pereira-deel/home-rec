//
//  StandInOutputHashValues.swift
//  HomeRecTests
//
//  What `StandInOutputHashTests` prints on one Mac, and which Mac that is. Core
//  ML and vDSP may round differently on another chip, macOS or Xcode, so the
//  values are asserted there and only printed anywhere else.
//
//  After an update of macOS or Xcode the tests say so and pass. To pin them
//  again, run them on a commit whose engine is known to be right, and replace
//  the machine and the lines below with what they print. A line that changes
//  while the machine stays the same is a change in what users hear.
//

import Foundation
@testable import HomeRec

nonisolated enum StandInOutputHashValues {

    struct Machine: Equatable, CustomStringConvertible {
        /// The Mac's model identifier.
        var mac: String
        /// The build of macOS.
        var system: String
        /// The build of Xcode that compiled the tests.
        var xcode: String

        var description: String { "\(mac), macOS \(system), Xcode \(xcode)" }

        static var current: Machine {
            var size = 0
            sysctlbyname("hw.model", nil, &size, nil, 0)
            var bytes = [UInt8](repeating: 0, count: size)
            sysctlbyname("hw.model", &bytes, &size, nil, 0)
            let tests = Bundle(for: BundleMarker.self)
            return Machine(mac: String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self),
                           system: ModelInstallEnvironment.currentOSBuild,
                           xcode: tests.object(forInfoDictionaryKey: "DTXcodeBuild") as? String ?? "unknown")
        }
    }

    private final class BundleMarker {}

    /// macOS 26.6.2 and Xcode 26.4.
    static let machine = Machine(mac: "Mac16,9", system: "25G83", xcode: "17E192")

    /// The value to hold a run on `machine` to, or nil on any other.
    static func expected(_ name: String, on machine: Machine = .current) -> String? {
        machine == Self.machine ? values[name] : nil
    }

    /// As printed, without the prefix. The NaN stand-in answers as `identity`
    /// once its first, broken prediction has been repeated.
    static let values: [String: String] = {
        let pairs = printed.split(separator: "\n").map { line in
            let end = line.lastIndex(of: " ")!
            return (String(line[..<end]), String(line[line.index(after: end)...]))
        }
        return Dictionary(uniqueKeysWithValues: pairs)
    }()

    private static let printed = """
        prediction bands 269ecb3064a091d16ac0f4be415e64f36f0d28fc575e10f06768a321d09864c4
        prediction gains 1c791e93e5b69bd460b5db62229388ad20f0182ea50bb70d3046c7926a398961
        prediction identity 8b3782f7ef308952aafe7cf279d47835816b540fbdd35e9236e139fa1c169d6a
        prediction mixer d8f7e584b704d31deae00381732450349c448fefcdd5700036e162c69c4d7491
        prediction nan 8b3782f7ef308952aafe7cf279d47835816b540fbdd35e9236e139fa1c169d6a
        split bands 44100 bee330b02e72ca8494c5d66cb7bb8a2e978de7876884db16e71c5083540e13a3
        split bands 48000 a01a98e4ab3956b9ffaf7d090a23e9d2f078b0102f7e6fc6e6b6d108ffa27be6
        split gains 44100 093e815271e884ae2011e06e2aed9c14ff94301ef92754f0aea34773d2dc1f76
        split gains 48000 9d3b3d4939b051931d53daa22abd2be65eabf6e49ed42b8ade81d4d6f321268d
        split identity 44100 eabcc8f1041c6d0697e1680763eef129df5982f5fa00a03990063cddf92350ff
        split identity 48000 7327f6366fd834307456127aeb385187f8ca40c6e15e43b9eb73f6f08b777eaa
        split mixer 44100 450833e8e92af0aa4455c7facebaa508d72786d1e7aa9fedadfc8da61a618efc
        split mixer 48000 faf255f1c8a4633d9bdd557088296663dfd221be55df672125d38d5a39679ff5
        split nan 44100 eabcc8f1041c6d0697e1680763eef129df5982f5fa00a03990063cddf92350ff
        split nan 48000 7327f6366fd834307456127aeb385187f8ca40c6e15e43b9eb73f6f08b777eaa
        """
}

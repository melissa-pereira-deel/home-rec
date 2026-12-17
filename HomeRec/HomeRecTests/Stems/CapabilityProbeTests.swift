//
//  CapabilityProbeTests.swift
//  HomeRecTests
//
//  BL-189d1: which Macs may split stems, and whether machine state pauses a
//  split right now.
//
//  Both functions are pure, so every branch is a table row: no hardware, no
//  sleeps. Every threshold has a row on each side of its boundary, so moving
//  a boundary by one byte or one level turns a row red. What this cannot
//  cover is whether the live facts match the machine; `LiveMachineFactsTests`
//  smoke-tests that, and the Rosetta, Low Power Mode, power and memory
//  transitions are manual (BL-189k).
//

import Foundation
import Testing
@testable import HomeRec

struct CapabilityProbeTests {

    private static let gib: UInt64 = 1 << 30

    private static func facts(
        arm64: Bool = true,
        translated: Bool = false,
        memory: UInt64,
        gpu: Bool = true
    ) -> HardwareFacts {
        HardwareFacts(
            isArm64Process: arm64,
            isTranslated: translated,
            physicalMemoryBytes: memory,
            hasGPUComputeDevice: gpu
        )
    }

    // MARK: - Capability

    struct CapabilityRow: Sendable, CustomTestStringConvertible {
        let name: String
        let facts: HardwareFacts
        let expected: StemsCapability
        var testDescription: String { name }
    }

    static let capabilityRows: [CapabilityRow] = [
        // A translated process is also not arm64; Rosetta is the reason a
        // user can act on, so it wins at any memory size.
        CapabilityRow(name: "Rosetta at 8 GiB",
                      facts: facts(arm64: false, translated: true, memory: 8 * gib),
                      expected: .unsupported(.rosetta)),
        CapabilityRow(name: "Rosetta at 16 GiB",
                      facts: facts(arm64: false, translated: true, memory: 16 * gib),
                      expected: .unsupported(.rosetta)),
        CapabilityRow(name: "translated and arm64 (impossible; precedence)",
                      facts: facts(arm64: true, translated: true, memory: 16 * gib),
                      expected: .unsupported(.rosetta)),
        CapabilityRow(name: "Intel",
                      facts: facts(arm64: false, memory: 16 * gib),
                      expected: .unsupported(.intel)),
        CapabilityRow(name: "Intel with no GPU and little memory (precedence)",
                      facts: facts(arm64: false, memory: 4 * gib, gpu: false),
                      expected: .unsupported(.intel)),
        CapabilityRow(name: "7 GiB virtual machine",
                      facts: facts(memory: 7 * gib),
                      expected: .unsupported(.belowMinimumMemory)),
        CapabilityRow(name: "8 GiB − 1 byte",
                      facts: facts(memory: 8 * gib - 1),
                      expected: .unsupported(.belowMinimumMemory)),
        CapabilityRow(name: "below minimum memory and no GPU (precedence)",
                      facts: facts(memory: 8 * gib - 1, gpu: false),
                      expected: .unsupported(.belowMinimumMemory)),
        CapabilityRow(name: "8 GiB exactly",
                      facts: facts(memory: 8 * gib),
                      expected: .supported(.constrained)),
        CapabilityRow(name: "16 GiB − 1 byte",
                      facts: facts(memory: 16 * gib - 1),
                      expected: .supported(.constrained)),
        CapabilityRow(name: "16 GiB exactly",
                      facts: facts(memory: 16 * gib),
                      expected: .supported(.standard)),
        CapabilityRow(name: "128 GiB",
                      facts: facts(memory: 128 * gib),
                      expected: .supported(.standard)),
        CapabilityRow(name: "no GPU at 8 GiB",
                      facts: facts(memory: 8 * gib, gpu: false),
                      expected: .unsupported(.noGPU)),
        CapabilityRow(name: "no GPU at 16 GiB",
                      facts: facts(memory: 16 * gib, gpu: false),
                      expected: .unsupported(.noGPU)),
    ]

    @Test("Capability for each row of the hardware table", arguments: capabilityRows)
    func capability(row: CapabilityRow) {
        #expect(CapabilityProbe.capability(for: row.facts) == row.expected)
    }

    /// The constants are binary GiB. A decimal 8 000 000 000 would let a
    /// 7.5 GiB machine through and still pass the "8 GiB exactly" row.
    @Test("Memory thresholds are binary GiB")
    func memoryThresholdsAreBinary() {
        #expect(CapabilityProbe.Thresholds.minimumMemoryBytes == 8_589_934_592)
        #expect(CapabilityProbe.Thresholds.standardTierMemoryBytes == 17_179_869_184)
    }

    @Test("Only a supported capability has a tier")
    func tierAccessor() {
        #expect(StemsCapability.supported(.constrained).tier == .constrained)
        #expect(StemsCapability.supported(.standard).tier == .standard)
        for reason in StemsUnsupportedReason.allCases {
            #expect(StemsCapability.unsupported(reason).tier == nil)
        }
    }

    // MARK: - Decision

    private static func conditions(
        thermal: ProcessInfo.ThermalState = .nominal,
        lowPower: Bool = false,
        power: RuntimeConditions.PowerSource = .ac,
        memory: RuntimeConditions.MemoryPressure = .normal
    ) -> RuntimeConditions {
        RuntimeConditions(
            thermalState: thermal,
            isLowPowerModeEnabled: lowPower,
            powerSource: power,
            memoryPressure: memory
        )
    }

    struct DecisionRow: Sendable, CustomTestStringConvertible {
        let name: String
        let tier: StemsTier
        let conditions: RuntimeConditions
        let expected: RunDecision
        var testDescription: String { "\(tier): \(name)" }
    }

    static let decisionRows: [DecisionRow] = {
        var rows: [DecisionRow] = []

        // Thermal: `.serious` and above pause, on both tiers. `.fair` never
        // does, which is the one level of hysteresis on resume.
        for tier in StemsTier.allCases {
            rows += [
                DecisionRow(name: "thermal nominal", tier: tier,
                            conditions: conditions(thermal: .nominal), expected: .run),
                DecisionRow(name: "thermal fair", tier: tier,
                            conditions: conditions(thermal: .fair), expected: .run),
                DecisionRow(name: "thermal serious", tier: tier,
                            conditions: conditions(thermal: .serious), expected: .pause([.thermal])),
                DecisionRow(name: "thermal critical", tier: tier,
                            conditions: conditions(thermal: .critical), expected: .pause([.thermal])),
            ]
        }

        // Low Power Mode pauses on both tiers.
        for tier in StemsTier.allCases {
            rows += [
                DecisionRow(name: "Low Power Mode off", tier: tier,
                            conditions: conditions(lowPower: false), expected: .run),
                DecisionRow(name: "Low Power Mode on", tier: tier,
                            conditions: conditions(lowPower: true), expected: .pause([.lowPowerMode])),
            ]
        }

        // Power: any battery pauses (DEC-9); AC, UPS and unknown do not.
        for tier in StemsTier.allCases {
            rows += [
                DecisionRow(name: "on AC", tier: tier,
                            conditions: conditions(power: .ac), expected: .run),
                DecisionRow(name: "on battery", tier: tier,
                            conditions: conditions(power: .battery), expected: .pause([.battery])),
                DecisionRow(name: "on UPS", tier: tier,
                            conditions: conditions(power: .ups), expected: .run),
                DecisionRow(name: "power source unknown", tier: tier,
                            conditions: conditions(power: .unknown), expected: .run),
            ]
        }

        // Memory: 8 GB pauses at warning, 16 GB+ only at critical.
        rows += [
            DecisionRow(name: "memory normal", tier: .constrained,
                        conditions: conditions(memory: .normal), expected: .run),
            DecisionRow(name: "memory warning", tier: .constrained,
                        conditions: conditions(memory: .warning), expected: .pause([.memoryPressure])),
            DecisionRow(name: "memory critical", tier: .constrained,
                        conditions: conditions(memory: .critical), expected: .pause([.memoryPressure])),
            DecisionRow(name: "memory normal", tier: .standard,
                        conditions: conditions(memory: .normal), expected: .run),
            DecisionRow(name: "memory warning", tier: .standard,
                        conditions: conditions(memory: .warning), expected: .run),
            DecisionRow(name: "memory critical", tier: .standard,
                        conditions: conditions(memory: .critical), expected: .pause([.memoryPressure])),
        ]

        // Several reasons at once: all are reported, in canonical order,
        // whatever order the rules are written in.
        rows += [
            DecisionRow(name: "thermal + Low Power Mode + memory warning", tier: .constrained,
                        conditions: conditions(thermal: .serious, lowPower: true, memory: .warning),
                        expected: .pause([.thermal, .memoryPressure, .lowPowerMode])),
            DecisionRow(name: "every reason", tier: .standard,
                        conditions: conditions(thermal: .critical, lowPower: true, power: .battery, memory: .critical),
                        expected: .pause([.thermal, .memoryPressure, .lowPowerMode, .battery])),
            DecisionRow(name: "every condition, but memory only at warning", tier: .standard,
                        conditions: conditions(thermal: .critical, lowPower: true, power: .battery, memory: .warning),
                        expected: .pause([.thermal, .lowPowerMode, .battery])),
            DecisionRow(name: "memory warning + battery", tier: .constrained,
                        conditions: conditions(power: .battery, memory: .warning),
                        expected: .pause([.memoryPressure, .battery])),
            DecisionRow(name: "fair + Low Power Mode on UPS", tier: .standard,
                        conditions: conditions(thermal: .fair, lowPower: true, power: .ups),
                        expected: .pause([.lowPowerMode])),
        ]
        return rows
    }()

    @Test("Decision for each row of the machine-state table", arguments: decisionRows)
    func decision(row: DecisionRow) {
        #expect(CapabilityProbe.decision(tier: row.tier, conditions: row.conditions) == row.expected)
    }

    /// `ThermalState` is an open Objective-C enum. A state above `.critical`
    /// is hotter, not unknown, and must pause.
    @Test("A thermal state above critical pauses")
    func thermalStateAboveCriticalPauses() throws {
        let hotter = try #require(ProcessInfo.ThermalState(rawValue: ProcessInfo.ThermalState.critical.rawValue + 1))
        for tier in StemsTier.allCases {
            #expect(CapabilityProbe.decision(tier: tier, conditions: Self.conditions(thermal: hotter))
                    == .pause([.thermal]))
        }
    }

    /// Over every combination of conditions on both tiers, a pause is never
    /// empty and its reasons are unique and in canonical order. The table
    /// pins *which* reasons; this pins the shape the queue relies on.
    @Test("Every pause lists unique reasons in canonical order")
    func pauseShapeOverAllCombinations() {
        let thermal: [ProcessInfo.ThermalState] = [.nominal, .fair, .serious, .critical]
        var pauses = 0
        for tier in StemsTier.allCases {
            for state in thermal {
                for lowPower in [false, true] {
                    for power in RuntimeConditions.PowerSource.allCases {
                        for memory in RuntimeConditions.MemoryPressure.allCases {
                            let conditions = Self.conditions(thermal: state, lowPower: lowPower,
                                                             power: power, memory: memory)
                            let decision = CapabilityProbe.decision(tier: tier, conditions: conditions)
                            guard case .pause(let reasons) = decision else { continue }
                            pauses += 1
                            #expect(!reasons.isEmpty)
                            let canonical = MachinePauseReason.allCases.filter(reasons.contains)
                            #expect(reasons == canonical, "\(tier) \(conditions)")
                        }
                    }
                }
            }
        }
        #expect(pauses > 0)
    }

    @Test("pauseReasons is empty for run and the list for pause")
    func pauseReasonsAccessor() {
        #expect(RunDecision.run.pauseReasons.isEmpty)
        #expect(RunDecision.pause([.thermal, .battery]).pauseReasons == [.thermal, .battery])
    }

    /// The queue's `StemsPauseReason` is defined elsewhere; this pins the
    /// names it maps onto one to one, so a rename here is a visible break.
    @Test("Machine pause reasons are the queue's machine-state reasons, in its order")
    func pauseReasonVocabulary() {
        #expect(MachinePauseReason.allCases.map { "\($0)" }
                == ["thermal", "memoryPressure", "lowPowerMode", "battery"])
    }
}

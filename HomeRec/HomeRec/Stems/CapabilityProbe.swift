//
//  CapabilityProbe.swift
//  HomeRec
//
//  Which Macs may split stems at all, and whether this one may run a split
//  right now (BL-189d1).
//
//  Two questions, two pure functions over injected facts, so every branch is
//  table-tested without touching the machine:
//
//    · `capability(for:)` — asked once. Hardware doesn't change while the app
//      runs. An unsupported answer hides the feature entirely.
//    · `decision(tier:conditions:)` — asked on every change of machine state.
//      It is *instantaneous*: it says what the conditions mean at this moment
//      and nothing about time. Holds, resume delays, sleep, the recording gate
//      and model readiness belong to the job queue, which consumes
//      `RuntimeConditionsMonitor`'s stream. Putting a debounce here as well
//      would give the queue two clocks to reason about.
//
//  Every tunable number lives in `CapabilityProbe.Thresholds`, because the
//  hardware spike may retune them and that should be a one-line change.
//

import Foundation

// MARK: - Hardware

/// What the probe needs to know about the hardware. Read once per launch by
/// `LiveHardwareFacts.read()`; constructed by hand in tests.
nonisolated struct HardwareFacts: Sendable, Equatable {
    /// Whether this process runs as arm64 code. False on Intel, and false
    /// for an x86_64 slice under Rosetta.
    var isArm64Process: Bool
    /// `sysctl.proc_translated == 1`: an Apple Silicon Mac running this
    /// process under Rosetta. Kept separate from `isArm64Process` so the
    /// unsupported reason can say which, and so precedence is testable.
    var isTranslated: Bool
    /// `ProcessInfo.physicalMemory`, in bytes.
    var physicalMemoryBytes: UInt64
    /// Whether Core ML reports a GPU compute device.
    var hasGPUComputeDevice: Bool
    /// The macOS that is running: 26 for macOS 26.1.
    var macOSMajorVersion: Int
}

/// How much a supported Mac may do. `constrained` is, in practice, exactly
/// the 8 GB Apple Silicon tier: no Apple Silicon Mac ships between 8 and 16 GB.
nonisolated enum StemsTier: Sendable, Equatable, CaseIterable {
    /// 8 GB. Allowed, but limited: it pauses at an earlier memory-pressure
    /// level than `standard`.
    case constrained
    /// 16 GB or more.
    case standard
}

/// Why a Mac cannot split stems. The UI hides the feature for every case;
/// the reason exists for logs and tests, not for copy.
nonisolated enum StemsUnsupportedReason: Sendable, Equatable, CaseIterable {
    /// An Apple Silicon Mac running this process under Rosetta.
    case rosetta
    /// An Intel Mac. Stems are Apple Silicon only in v1.
    case intel
    /// Less than 8 GiB of physical memory (a small virtual machine).
    case belowMinimumMemory
    /// Core ML reports no GPU compute device.
    case noGPU
    /// A macOS older than Stems works on.
    case macOSTooOld
}

/// Whether this Mac may split stems at all.
nonisolated enum StemsCapability: Sendable, Equatable {
    case supported(StemsTier)
    case unsupported(StemsUnsupportedReason)

    /// The tier, or `nil` when the feature must stay hidden.
    var tier: StemsTier? {
        if case .supported(let tier) = self { return tier }
        return nil
    }
}

// MARK: - Runtime conditions

/// The machine state that may pause a split, as one value so a change to any
/// part of it is one comparable event.
nonisolated struct RuntimeConditions: Sendable, Equatable {

    /// Where the Mac draws power from.
    ///
    /// No battery percentage: every battery state pauses (DEC-9), and carrying
    /// the percentage would turn each one-percent drop into a stream element
    /// that changes nothing.
    enum PowerSource: Sendable, Equatable, CaseIterable {
        case ac
        case battery
        /// A desktop whose mains power failed and which now runs from an
        /// external UPS. Reported separately so the decision table shows the
        /// choice instead of hiding it inside `.ac`.
        case ups
        /// IOKit gave no answer. Treated as mains power: a read failure must
        /// not stall a job forever.
        case unknown
    }

    /// The kernel's memory-pressure level, ordered so a threshold is a `>=`.
    enum MemoryPressure: Int, Sendable, Comparable, CaseIterable {
        case normal
        case warning
        case critical

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    var thermalState: ProcessInfo.ThermalState
    var isLowPowerModeEnabled: Bool
    var powerSource: PowerSource
    var memoryPressure: MemoryPressure
}

/// A machine-state reason to pause.
///
/// Each case maps one to one, by name, onto the job queue's
/// `StemsPauseReason` (`thermal`, `memoryPressure`, `lowPowerMode`,
/// `battery`). The queue adds the reasons this probe cannot know about
/// (`recording`, `sleep`). Declaration order is the order the decision
/// reports them in.
nonisolated enum MachinePauseReason: Sendable, Hashable, CaseIterable {
    case thermal
    case memoryPressure
    case lowPowerMode
    case battery
}

/// What the machine state means for a split at this moment.
nonisolated enum RunDecision: Sendable, Equatable {
    case run
    /// Every reason that applies: never empty, no duplicates, in
    /// `MachinePauseReason.allCases` order. All of them, not the first, so
    /// the queue can tell when the *last* reason clears.
    case pause([MachinePauseReason])

    /// The reasons to pause; empty for `.run`.
    var pauseReasons: [MachinePauseReason] {
        if case .pause(let reasons) = self { return reasons }
        return []
    }
}

// MARK: - Probe

nonisolated enum CapabilityProbe {

    /// Every number the hardware spike may retune, in one place.
    enum Thresholds {
        /// 8 GiB. Binary, because `ProcessInfo.physicalMemory` reports
        /// 8 589 934 592 on an "8 GB" Mac: a decimal 8 000 000 000 would pass by
        /// luck, and a strict `>` would exclude every 8 GB Mac.
        ///
        /// A Mac below this limit, or the next, shows nothing of Stems, also when
        /// someone there already uses it. Their model stays on disk, and so do the
        /// recordings that wait: once the Mac is above the limit, as after an update of
        /// macOS, those are split, however old they are by then.
        static let minimumMemoryBytes: UInt64 = 8 << 30
        /// The oldest macOS that Stems works on. 15 is the oldest that Home Rec
        /// itself runs on, so today this leaves no one out.
        static let minimumMacOSMajorVersion = 15
        /// 16 GiB and above is the standard tier.
        static let standardTierMemoryBytes: UInt64 = 16 << 30
        /// The first thermal state that pauses. `.fair` never pauses, so
        /// resuming at `.fair` gives one level of hysteresis.
        static let thermalPauseState: ProcessInfo.ThermalState = .serious

        /// The first memory-pressure level that pauses, per tier.
        ///
        /// On 16 GB and above the split's own footprint can raise `warning`;
        /// pausing there would cancel the job, free the memory, resume, and
        /// loop without ever finishing. A take is protected by the recording
        /// gate either way, so the larger tier waits for `critical`.
        static func memoryPressurePauseLevel(for tier: StemsTier) -> RuntimeConditions.MemoryPressure {
            switch tier {
            case .constrained: return .warning
            case .standard: return .critical
            }
        }
    }

    /// Whether this Mac may split stems at all. Pure: no I/O, no globals.
    ///
    /// The first matching rule wins, and the order is the contract: a
    /// translated process is reported as Rosetta even though it is also not
    /// arm64, because "open without Rosetta" is the thing a user can change.
    /// The version of macOS comes last, so that it is named only where an
    /// update of macOS is all that is missing.
    static func capability(for facts: HardwareFacts) -> StemsCapability {
        if facts.isTranslated {
            return .unsupported(.rosetta)
        }
        if !facts.isArm64Process {
            return .unsupported(.intel)
        }
        if facts.physicalMemoryBytes < Thresholds.minimumMemoryBytes {
            return .unsupported(.belowMinimumMemory)
        }
        if !facts.hasGPUComputeDevice {
            return .unsupported(.noGPU)
        }
        if facts.macOSMajorVersion < Thresholds.minimumMacOSMajorVersion {
            return .unsupported(.macOSTooOld)
        }
        if facts.physicalMemoryBytes >= Thresholds.standardTierMemoryBytes {
            return .supported(.standard)
        }
        return .supported(.constrained)
    }

    /// Whether a split may run under `conditions`, right now. Pure.
    ///
    /// Takes a `StemsTier`, not a `StemsCapability`, so asking about an
    /// unsupported Mac does not compile.
    static func decision(tier: StemsTier, conditions: RuntimeConditions) -> RunDecision {
        var reasons: [MachinePauseReason] = []
        // `ThermalState` is not `Comparable`; its raw values are ordered
        // nominal < fair < serious < critical, and a future state above
        // `.critical` should pause too.
        if conditions.thermalState.rawValue >= Thresholds.thermalPauseState.rawValue {
            reasons.append(.thermal)
        }
        if conditions.memoryPressure >= Thresholds.memoryPressurePauseLevel(for: tier) {
            reasons.append(.memoryPressure)
        }
        if conditions.isLowPowerModeEnabled {
            reasons.append(.lowPowerMode)
        }
        // DEC-9: any battery pauses, protecting heat and battery life. A UPS
        // and an unknown source do not.
        if conditions.powerSource == .battery {
            reasons.append(.battery)
        }
        return reasons.isEmpty ? .run : .pause(reasons)
    }
}

//
//  LiveMachineFacts.swift
//  HomeRec
//
//  Reads the real facts `CapabilityProbe` decides over (BL-189d1).
//
//  Everything here is a synchronous read that returns at once: no model is
//  loaded, nothing waits on a callback. Measured on an M4 Max, 2026-12-17:
//  `MLModel.availableComputeDevices` takes ~9 ms on its first call in a
//  process (it enumerates devices; it does not load a model) and ~5 µs after
//  that; the IOKit power read ~0.3 ms; the two `sysctl`s are negligible.
//  Nothing calls these at launch: the feature is dark, and the first reader is
//  whatever asks for the capability.
//
//  The raw-value interpretation is split out into small pure functions so
//  the mapping is tested without the machine.
//

import CoreML
import Darwin
import Foundation
import IOKit.ps

// MARK: - Hardware

nonisolated enum LiveHardwareFacts {

    /// The running Mac's hardware facts. Cheap and non-blocking, but not free
    /// (see the file header): call it off the main actor, once, and keep the
    /// answer — none of these facts change while the app runs.
    static func read() -> HardwareFacts {
        HardwareFacts(
            isArm64Process: isArm64Process,
            isTranslated: readIsTranslated(),
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            hasGPUComputeDevice: MLModel.availableComputeDevices.contains { device in
                if case .gpu = device { return true }
                return false
            },
            macOSMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        )
    }

    /// Decided at compile time: an x86_64 slice is never arm64, translated or not.
    static var isArm64Process: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }

    /// Interprets `sysctlbyname("sysctl.proc_translated")`.
    ///
    /// `1` means Rosetta. On a native Intel Mac the name does not exist and
    /// the call fails with `ENOENT`, which is "not translated". Any other
    /// failure is also read as "not translated": the arm64 check that follows
    /// in `capability(for:)` still refuses an x86_64 process, so the only
    /// thing a wrong guess here can change is which unsupported reason is
    /// reported.
    static func isTranslated(sysctlStatus: Int32, value: Int32) -> Bool {
        sysctlStatus == 0 && value == 1
    }

    private static func readIsTranslated() -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let status = sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0)
        return isTranslated(sysctlStatus: status, value: value)
    }
}

// MARK: - Runtime conditions

/// Reads the current machine state. The monitor calls this on its own utility
/// queue, never on the main actor and never on a capture queue.
nonisolated protocol RuntimeConditionsReading: Sendable {
    func read() -> RuntimeConditions
}

nonisolated struct LiveRuntimeConditionsReader: RuntimeConditionsReading {

    func read() -> RuntimeConditions {
        let processInfo = ProcessInfo.processInfo
        return RuntimeConditions(
            thermalState: processInfo.thermalState,
            isLowPowerModeEnabled: processInfo.isLowPowerModeEnabled,
            powerSource: Self.readPowerSource(),
            memoryPressure: Self.readMemoryPressure()
        )
    }

    /// Maps `IOPSGetProvidingPowerSourceType`'s answer. A desktop with no
    /// battery reports AC; `nil` (IOKit gave nothing) is `.unknown`.
    static func powerSource(providingType: String?) -> RuntimeConditions.PowerSource {
        switch providingType {
        case kIOPMACPowerKey: return .ac
        case kIOPMBatteryPowerKey: return .battery
        case kIOPMUPSPowerKey: return .ups
        default: return .unknown
        }
    }

    /// Maps `kern.memorystatus_vm_pressure_level`, whose values are the
    /// `DISPATCH_MEMORYPRESSURE_*` bits: 1 normal, 2 warning, 4 critical.
    ///
    /// A failed read or an unexpected value is `.normal`. Failing closed would
    /// pause stems forever on a Mac where the read is refused, and the take is
    /// protected by the recording gate regardless of this answer.
    static func memoryPressure(sysctlStatus: Int32, level: Int32) -> RuntimeConditions.MemoryPressure {
        guard sysctlStatus == 0 else { return .normal }
        switch level {
        case 4: return .critical
        case 2: return .warning
        default: return .normal
        }
    }

    private static func readPowerSource() -> RuntimeConditions.PowerSource {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return .unknown
        }
        let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        return powerSource(providingType: type)
    }

    /// Read from the kernel rather than remembered from the dispatch source,
    /// because the source reports changes only: a monitor started under
    /// pressure would otherwise believe it was `.normal`.
    private static func readMemoryPressure() -> RuntimeConditions.MemoryPressure {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let status = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        return memoryPressure(sysctlStatus: status, level: level)
    }
}

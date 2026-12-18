//
//  Machine.swift
//  StemsSpike
//
//  The facts every result carries, so a number is never read without the
//  machine and the conditions it was measured under. Same vocabulary as the
//  app's `LiveMachineFacts` (hardware model, memory, power source, Low Power
//  Mode, thermal state, memory pressure), plus what a measurement session
//  needs: macOS build, uptime (evidence of a fresh reboot for the cold-start
//  figure) and swap in use (swapping on an 8 GB Mac is itself a finding).
//

import CoreML
import Darwin
import Foundation
import IOKit.ps

nonisolated struct MachineFacts: Codable, Sendable {
    var hardwareModel: String
    var chip: String
    var gpu: String
    var memoryBytes: UInt64
    var performanceCores: Int
    var efficiencyCores: Int
    var macOSVersion: String
    var macOSBuild: String
    var secondsSinceBoot: Double

    /// Binding for BL-189a2 only on an 8 GB M1; everything else is information.
    var isBindingMachine: Bool {
        chip.contains("M1") && !chip.contains("Pro") && !chip.contains("Max") && !chip.contains("Ultra")
            && memoryBytes <= 8 << 30
    }

    var shortName: String {
        let gb = memoryBytes >> 30
        return "\(chip.replacingOccurrences(of: "Apple ", with: "")) \(gb) GB"
    }

    static func read() -> MachineFacts {
        let gpuName = MLModel.availableComputeDevices.compactMap { device -> String? in
            if case .gpu(let gpu) = device { return gpu.metalDevice.name }
            return nil
        }.first ?? "none"
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        let bootOK = sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0
        let bootSeconds = Double(boot.tv_sec) + Double(boot.tv_usec) / 1e6
        return MachineFacts(
            hardwareModel: sysctlString("hw.model") ?? "unknown",
            chip: sysctlString("machdep.cpu.brand_string") ?? "unknown",
            gpu: gpuName,
            memoryBytes: ProcessInfo.processInfo.physicalMemory,
            performanceCores: sysctlInt("hw.perflevel0.physicalcpu") ?? 0,
            efficiencyCores: sysctlInt("hw.perflevel1.physicalcpu") ?? 0,
            macOSVersion: sysctlString("kern.osproductversion") ?? ProcessInfo.processInfo.operatingSystemVersionString,
            macOSBuild: sysctlString("kern.osversion") ?? "unknown",
            secondsSinceBoot: bootOK ? Date().timeIntervalSince1970 - bootSeconds : -1
        )
    }
}

/// What can change during a session. Read at every phase boundary.
nonisolated struct Conditions: Codable, Sendable {
    var thermalState: String
    var lowPowerMode: Bool
    var powerSource: String
    var memoryPressure: String
    var swapUsedBytes: UInt64

    static func read() -> Conditions {
        let info = ProcessInfo.processInfo
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let swapOK = sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0
        return Conditions(
            thermalState: thermalName(info.thermalState),
            lowPowerMode: info.isLowPowerModeEnabled,
            powerSource: powerSourceName(),
            memoryPressure: memoryPressureName(),
            swapUsedBytes: swapOK ? usage.xsu_used : 0
        )
    }
}

nonisolated func thermalName(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}

nonisolated func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
    return buffer.withUnsafeBufferPointer { pointer in
        pointer.baseAddress.map { String(cString: $0) }
    }
}

nonisolated func sysctlInt(_ name: String) -> Int? {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    return Int(value)
}

private nonisolated func powerSourceName() -> String {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return "unknown" }
    switch IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
    case kIOPMACPowerKey: return "ac"
    case kIOPMBatteryPowerKey: return "battery"
    case kIOPMUPSPowerKey: return "ups"
    default: return "unknown"
    }
}

/// `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warning, 4 critical.
private nonisolated func memoryPressureName() -> String {
    switch sysctlInt("kern.memorystatus_vm_pressure_level") {
    case 1: return "normal"
    case 2: return "warning"
    case 4: return "critical"
    case let other?: return "level-\(other)"
    case nil: return "unknown"
    }
}

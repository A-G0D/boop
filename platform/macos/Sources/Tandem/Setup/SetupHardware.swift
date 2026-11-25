import Foundation
import Metal
import IOKit.ps

// Setup model chooser, part 1: what machine is this. `HardwareDetector` is the seam: the Mac implementation is below; a Windows build
// plugs in its own (CPU model, DXGI/NVML VRAM, GetSystemPowerStatus) and returns the same `HardwareProfile`.

enum ComputeBackend: String, Codable, Hashable { case cpu, metal, coreml, cuda, directml, onnx, cloud }

struct HardwareProfile: Equatable {
    var platform = "macos"              // "macos" | "windows"
    var os = ""
    var chip = ""
    var appleSilicon = false
    var totalCores = 0
    var perfCores = 0
    var ramGB = 0.0
    var gpuName = ""
    /// Dedicated VRAM on a discrete GPU; on Apple Silicon the unified-memory share Metal will let one process use.
    var gpuVRAMGB: Double?
    var hasNPU = false
    var freeDiskGB = 0.0
    /// nil = no battery (desktop) or unknown.
    var onBattery: Bool?
    var backends: Set<ComputeBackend> = [.cpu]

    var summary: String {
        var parts = [chip.isEmpty ? "Unknown chip" : chip, String(format: "%.0f GB memory", ramGB), "\(totalCores) cores"]
        if let v = gpuVRAMGB, !appleSilicon { parts.append(String(format: "%.0f GB graphics memory", v)) }
        parts.append(String(format: "%.0f GB free", freeDiskGB))
        if let b = onBattery { parts.append(b ? "on battery" : "plugged in") }
        return parts.joined(separator: ", ")
    }
}

protocol HardwareDetector { func detect() -> HardwareProfile }

struct MacHardwareDetector: HardwareDetector {
    private func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }
    private func sysctlInt(_ name: String) -> Int? {
        var v: Int64 = 0; var size = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else {
            var i: Int32 = 0; var s = MemoryLayout<Int32>.size
            return sysctlbyname(name, &i, &s, nil, 0) == 0 ? Int(i) : nil
        }
        return Int(v)
    }

    func detect() -> HardwareProfile {
        var p = HardwareProfile()
        p.os = ProcessInfo.processInfo.operatingSystemVersionString
        p.chip = sysctlString("machdep.cpu.brand_string") ?? ""
        p.appleSilicon = (sysctlInt("hw.optional.arm64") ?? 0) == 1
        p.totalCores = sysctlInt("hw.ncpu") ?? ProcessInfo.processInfo.processorCount
        p.perfCores = sysctlInt("hw.perflevel0.physicalcpu") ?? p.totalCores
        p.ramGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        p.hasNPU = p.appleSilicon                       // every Apple Silicon Mac has the Neural Engine (CoreML models can use it)
        if let dev = MTLCreateSystemDefaultDevice() {
            p.gpuName = dev.name
            p.backends.insert(.metal)
            p.gpuVRAMGB = dev.hasUnifiedMemory ? Double(dev.recommendedMaxWorkingSetSize) / 1_073_741_824 : Double(dev.recommendedMaxWorkingSetSize) / 1_073_741_824
        }
        if p.appleSilicon { p.backends.insert(.coreml) }
        if let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            p.freeDiskGB = Double(v) / 1_073_741_824
        }
        if let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef], !list.isEmpty,
           let type = IOPSGetProvidingPowerSourceType(snap)?.takeRetainedValue() as String? {
            p.onBattery = type == kIOPSBatteryPowerValue
        }
        return p
    }
}

/// Test profiles for the selftest and the demo.
enum FakeHardware {
    static func mac(chip: String = "Apple M5 Pro", ramGB: Double, cores: Int = 14, disk: Double = 400, battery: Bool? = false) -> HardwareProfile {
        HardwareProfile(platform: "macos", os: "macOS", chip: chip, appleSilicon: true, totalCores: cores, perfCores: cores / 2, ramGB: ramGB,
                        gpuName: chip, gpuVRAMGB: ramGB * 0.75, hasNPU: true, freeDiskGB: disk, onBattery: battery, backends: [.cpu, .metal, .coreml])
    }
    static let intelMac = HardwareProfile(platform: "macos", os: "macOS", chip: "Intel Core i5", appleSilicon: false, totalCores: 4, perfCores: 4, ramGB: 8,
                                          gpuName: "Intel UHD", gpuVRAMGB: 1.5, hasNPU: false, freeDiskGB: 100, onBattery: true, backends: [.cpu, .metal])
    static let windowsRTX = HardwareProfile(platform: "windows", os: "Windows 11", chip: "Ryzen 7", appleSilicon: false, totalCores: 16, perfCores: 8, ramGB: 32,
                                            gpuName: "RTX 4070", gpuVRAMGB: 12, hasNPU: false, freeDiskGB: 500, onBattery: nil, backends: [.cpu, .cuda, .directml])
    static let windowsIntegrated = HardwareProfile(platform: "windows", os: "Windows 11", chip: "Core i5", appleSilicon: false, totalCores: 8, perfCores: 4, ramGB: 8,
                                                   gpuName: "UHD", gpuVRAMGB: 1, hasNPU: false, freeDiskGB: 60, onBattery: true, backends: [.cpu, .directml])
}

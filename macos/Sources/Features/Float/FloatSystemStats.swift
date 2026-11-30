import Darwin
import Foundation

/// CPU, memory, swap and disk readings for the usage bar. The math is pure and unit tested;
/// `FloatSystemSampler` reads the kernel (host_statistics, sysctl, volume keys), no shell.
enum FloatCPUMath {
    /// Busy percent (0...100) between two cumulative tick samples in CPU_STATE order: user, system, idle, nice.
    static func percent(previous: [UInt32], current: [UInt32]) -> Double {
        guard previous.count >= 4, current.count >= 4 else { return 0 }
        let deltas = (0..<4).map { Double(current[$0] &- previous[$0]) }
        let total = deltas.reduce(0, +)
        guard total > 0 else { return 0 }
        return min(100, max(0, (total - deltas[2]) / total * 100))
    }
}

/// Memory as Activity Monitor counts it: used = app (active) + wired + compressed.
/// Cached = file-backed pages plus purgeable pages.
struct FloatMemoryBreakdown: Equatable {
    let total: UInt64
    let app: UInt64
    let wired: UInt64
    let compressed: UInt64
    let cached: UInt64
    let free: UInt64

    var used: UInt64 { app + wired + compressed }
    var usedFraction: Double { total > 0 ? min(1, Double(used) / Double(total)) : 0 }
}

enum FloatMemoryMath {
    /// Page counts from vm_statistics64 turned into bytes.
    static func breakdown(total: UInt64, pageSize: UInt64, active: UInt64, wired: UInt64, compressed: UInt64,
                          external: UInt64, purgeable: UInt64, free: UInt64) -> FloatMemoryBreakdown {
        FloatMemoryBreakdown(
            total: total,
            app: active * pageSize,
            wired: wired * pageSize,
            compressed: compressed * pageSize,
            cached: (external + purgeable) * pageSize,
            free: free * pageSize)
    }
}

struct FloatSwapUsage: Equatable {
    let used: UInt64
    let total: UInt64

    var usedFraction: Double { total > 0 ? min(1, Double(used) / Double(total)) : 0 }
}

enum FloatSwapMath {
    /// True when swap grew by more than `threshold` since the last reading (a first reading is never growing).
    static func growing(previousUsed: UInt64?, currentUsed: UInt64, threshold: UInt64 = 1 << 20) -> Bool {
        guard let previousUsed else { return false }
        return currentUsed > previousUsed + threshold
    }
}

/// The kernel's memory pressure level (kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical).
enum FloatMemoryPressure: Equatable {
    case normal
    case warning
    case critical

    static func from(level: Int32) -> FloatMemoryPressure {
        switch level {
        case 4: .critical
        case 2: .warning
        default: .normal
        }
    }

    var label: String {
        switch self {
        case .normal: "보통"
        case .warning: "주의"
        case .critical: "위험"
        }
    }
}

enum FloatDiskMath {
    /// Below this share of the volume free, the disk text turns red.
    static let lowFraction = 0.10

    static func isLow(available: Int64, total: Int64) -> Bool {
        total > 0 && Double(available) / Double(total) < lowFraction
    }

    /// "42GB" style, rounded down (1 GB = 1,000,000,000 bytes as Finder shows it).
    static func gigabytes(_ bytes: Int64) -> String {
        "\(max(0, bytes) / 1_000_000_000)GB"
    }
}

enum FloatRamPace {
    /// 0...100 pressure from RAM and swap: memory share, plus half the swap share, plus 20 while swap grows.
    static func pressure(memoryFraction: Double, swapFraction: Double, swapGrowing: Bool) -> Double {
        let raw = memoryFraction * 100 + min(max(swapFraction, 0), 1) * 50 + (swapGrowing ? 20 : 0)
        return min(100, max(0, raw))
    }
}

enum FloatCatPace {
    /// Seconds per animation frame for a load (0...100). nil while the cat rests (load under 1%).
    /// Faster as load rises: 1% → about 0.59s per frame, 100% → 0.07s per frame.
    static func frameInterval(load: Double) -> TimeInterval? {
        let clamped = min(100, max(0, load))
        guard clamped >= 1 else { return nil }
        return 0.6 - (0.6 - 0.07) * (clamped / 100)
    }
}

/// One reading of CPU, memory, swap and pressure, as the usage bar and popover show it.
struct FloatSystemReading: Equatable {
    let cpuPercent: Double
    let memory: FloatMemoryBreakdown
    let swap: FloatSwapUsage
    let swapGrowing: Bool
    let pressure: FloatMemoryPressure

    /// The RAM cat's pace: RAM and swap pressure together.
    var ramPressure: Double {
        FloatRamPace.pressure(memoryFraction: memory.usedFraction, swapFraction: swap.usedFraction, swapGrowing: swapGrowing)
    }
}

/// Reads the kernel. Keeps the previous CPU ticks and swap use for the deltas.
final class FloatSystemSampler {
    private var lastTicks: [UInt32]?
    private var lastSwapUsed: UInt64?

    func sample() -> FloatSystemReading {
        let cpu = cpuTicks().map { ticks -> Double in
            let percent = lastTicks.map { FloatCPUMath.percent(previous: $0, current: ticks) } ?? 0
            lastTicks = ticks
            return percent
        } ?? 0
        let memory = memoryBreakdown() ?? FloatMemoryBreakdown(total: 0, app: 0, wired: 0, compressed: 0, cached: 0, free: 0)
        let swap = swapUsage() ?? FloatSwapUsage(used: 0, total: 0)
        let growing = FloatSwapMath.growing(previousUsed: lastSwapUsed, currentUsed: swap.used)
        lastSwapUsed = swap.used
        return FloatSystemReading(cpuPercent: cpu, memory: memory, swap: swap, swapGrowing: growing, pressure: pressureLevel())
    }

    private func cpuTicks() -> [UInt32]? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]
    }

    private func memoryBreakdown() -> FloatMemoryBreakdown? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return FloatMemoryMath.breakdown(
            total: ProcessInfo.processInfo.physicalMemory,
            pageSize: UInt64(vm_kernel_page_size),
            active: UInt64(info.active_count),
            wired: UInt64(info.wire_count),
            compressed: UInt64(info.compressor_page_count),
            external: UInt64(info.external_page_count),
            purgeable: UInt64(info.purgeable_count),
            free: UInt64(info.free_count))
    }

    private func swapUsage() -> FloatSwapUsage? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.stride
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return FloatSwapUsage(used: usage.xsu_used, total: usage.xsu_total)
    }

    private func pressureLevel() -> FloatMemoryPressure {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .normal }
        return FloatMemoryPressure.from(level: level)
    }
}

/// Free space of the startup volume. Read at most every 30 seconds by the caller.
enum FloatDiskSampler {
    static func read() -> (available: Int64, total: Int64)? {
        let url = URL(fileURLWithPath: "/")
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
              let available = values.volumeAvailableCapacityForImportantUsage,
              let total = values.volumeTotalCapacity else { return nil }
        return (available, Int64(total))
    }
}

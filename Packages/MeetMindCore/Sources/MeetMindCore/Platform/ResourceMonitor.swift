import Darwin
import Foundation

public enum MemoryPressure: String, Sendable {
    case normal, warning, critical, unknown
}

public struct ResourceSnapshot: Sendable, Equatable {
    public var timestamp: Date
    /// Whole-system CPU utilisation 0...1; `nil` on the first sample (needs a delta).
    public var cpuUsage: Double?
    public var memoryUsedBytes: UInt64
    public var memoryTotalBytes: UInt64
    /// This process's physical footprint (what Activity Monitor shows as "Memory").
    public var appFootprintBytes: UInt64
    public var pressure: MemoryPressure

    public var memoryUsedFraction: Double {
        memoryTotalBytes == 0 ? 0 : Double(memoryUsedBytes) / Double(memoryTotalBytes)
    }
}

/// Samples CPU and memory using Mach host statistics.
public actor ResourceMonitor {
    private struct Ticks { var busy: UInt64; var total: UInt64 }
    private var previous: Ticks?

    public init() {}

    public func sample() -> ResourceSnapshot {
        var cpu: Double?
        if let ticks = Self.cpuTicks() {
            if let previous, ticks.total > previous.total {
                cpu = Double(ticks.busy - previous.busy) / Double(ticks.total - previous.total)
            }
            previous = ticks
        }
        let memory = Self.memoryUsage()
        return ResourceSnapshot(timestamp: Date(), cpuUsage: cpu,
                                memoryUsedBytes: memory.used, memoryTotalBytes: memory.total,
                                appFootprintBytes: Self.appFootprint(), pressure: Self.pressure())
    }

    private static func cpuTicks() -> Ticks? {
        let host = mach_host_self()
        defer { mach_port_deallocate(task_self_trap(), host) }
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        return Ticks(busy: user + system + nice, total: user + system + idle + nice)
    }

    /// "Memory Used" as Activity Monitor computes it: app + wired + compressed.
    private static func memoryUsage() -> (used: UInt64, total: UInt64) {
        let total = ProcessInfo.processInfo.physicalMemory
        let host = mach_host_self()
        defer { mach_port_deallocate(task_self_trap(), host) }
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, total) }
        let page = UInt64(getpagesize())
        let internalPages = UInt64(stats.internal_page_count)
        let purgeable = UInt64(stats.purgeable_count)
        let appPages = internalPages > purgeable ? internalPages - purgeable : 0
        let used = (appPages + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        return (min(used, total), total)
    }

    private static func appFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(task_self_trap(), task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func pressure() -> MemoryPressure {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .unknown }
        switch level {
        case 1: return .normal
        case 2: return .warning
        case 4: return .critical
        default: return .unknown
        }
    }
}

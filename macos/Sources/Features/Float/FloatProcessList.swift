import AppKit
import Darwin
import Foundation
import SwiftUI

/// One process in the usage popover. `pane` is the FloatTerm pane the process belongs to, when it runs under one.
struct FloatProcessRow: Equatable {
    let pid: Int32
    let name: String
    let cpuPercent: Double
    let memoryMB: Double
    let pane: String?
}

enum FloatProcessRanking {
    enum Key {
        case cpu
        case memory
    }

    /// The top `count` rows by CPU or memory, largest first; ties by lower PID.
    static func top(_ rows: [FloatProcessRow], by key: Key, count: Int = 10) -> [FloatProcessRow] {
        let sorted = rows.sorted { lhs, rhs in
            let left = key == .cpu ? lhs.cpuPercent : lhs.memoryMB
            let right = key == .cpu ? rhs.cpuPercent : rhs.memoryMB
            if left != right { return left > right }
            return lhs.pid < rhs.pid
        }
        return Array(sorted.prefix(max(0, count)))
    }

    /// Bytes → MB (1 MB = 1,048,576 bytes).
    static func megabytes(_ bytes: UInt64) -> Double {
        Double(bytes) / 1_048_576
    }

    /// CPU percent (one core = 100) from two cumulative CPU-time samples in nanoseconds.
    static func cpuPercent(previousNs: UInt64, currentNs: UInt64, seconds: Double) -> Double {
        guard seconds > 0, currentNs >= previousNs else { return 0 }
        return Double(currentNs - previousNs) / (seconds * 1_000_000_000) * 100
    }
}

/// Reads every process with libproc (no ps). CPU% needs two samples, so the first pass reads 0.
final class FloatProcessSampler {
    private var lastCPU: [Int32: UInt64] = [:]
    private var lastDate: Date?
    private static let maxParentHops = 40

    /// `paneRoots` maps a pane's shell PID to the pane's name. A process is labelled with the first pane root above it.
    func sample(now: Date, paneRoots: [Int32: String]) -> [FloatProcessRow] {
        let seconds = lastDate.map { now.timeIntervalSince($0) } ?? 0
        var nextCPU: [Int32: UInt64] = [:]
        var rows: [FloatProcessRow] = []
        for pid in allPids() where pid > 0 {
            guard let cpu = cpuNanoseconds(pid), let footprint = footprintBytes(pid) else { continue }
            nextCPU[pid] = cpu
            let percent = lastCPU[pid].map { FloatProcessRanking.cpuPercent(previousNs: $0, currentNs: cpu, seconds: seconds) } ?? 0
            rows.append(FloatProcessRow(
                pid: pid,
                name: name(pid),
                cpuPercent: percent,
                memoryMB: FloatProcessRanking.megabytes(footprint),
                pane: paneName(pid, paneRoots)))
        }
        lastCPU = nextCPU
        lastDate = now
        return rows
    }

    private func allPids() -> [Int32] {
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard bytes > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(bytes) / MemoryLayout<Int32>.stride + 16)
        let written = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<Int32>.stride))
        guard written > 0 else { return [] }
        return Array(pids.prefix(Int(written) / MemoryLayout<Int32>.stride))
    }

    /// User + system CPU time of a process (PROC_PIDTASKINFO), in nanoseconds.
    private func cpuNanoseconds(_ pid: Int32) -> UInt64? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        return info.pti_total_user &+ info.pti_total_system
    }

    /// Physical footprint, the number Activity Monitor shows as Memory (proc_pid_rusage).
    private func footprintBytes(_ pid: Int32) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }

    private func name(_ pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : "pid \(pid)"
    }

    private func parent(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(truncatingIfNeeded: info.pbi_ppid)
    }

    private func paneName(_ pid: Int32, _ roots: [Int32: String]) -> String? {
        var current = pid
        for _ in 0..<Self.maxParentHops {
            if let name = roots[current] { return name }
            guard let next = parent(current), next > 1, next != current else { return nil }
            current = next
        }
        return nil
    }
}

/// What the usage popover shows. Updated on the main thread: every 2 seconds for the readings,
/// and for the process list only while the popover is open.
final class FloatSystemModel: ObservableObject {
    static let shared = FloatSystemModel()

    @Published var reading: FloatSystemReading?
    @Published var disk: (available: Int64, total: Int64)?
    @Published var rows: [FloatProcessRow] = []
    @Published var byCPU = true
}

/// The popover: top 10 processes (CPU or memory tab), then the RAM and disk detail lines.
struct FloatUsagePopoverView: View {
    @ObservedObject var model: FloatSystemModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("정렬", selection: $model.byCPU) {
                Text("CPU").tag(true)
                Text("메모리").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            VStack(alignment: .leading, spacing: 3) {
                ForEach(FloatProcessRanking.top(model.rows, by: model.byCPU ? .cpu : .memory), id: \.pid) { row in
                    HStack(spacing: 6) {
                        Text(row.pane.map { "\(row.name) · \($0)" } ?? row.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(row.pid)").monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
                        Text(String(format: "%.1f%%", row.cpuPercent)).monospacedDigit().frame(width: 56, alignment: .trailing)
                        Text(String(format: "%.0f MB", row.memoryMB)).monospacedDigit().frame(width: 74, alignment: .trailing)
                    }
                    .font(.system(size: 11))
                }
            }
            Divider()
            Text(ramLine)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(diskLine)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 440)
    }

    private var ramLine: String {
        guard let reading = model.reading else { return "메모리 읽는 중" }
        let m = reading.memory
        return "RAM 사용 \(gb(m.used)) (앱 \(gb(m.app)) · wired \(gb(m.wired)) · 압축 \(gb(m.compressed))) · 캐시 \(gb(m.cached)) · 스왑 \(gb(reading.swap.used)) · 압력 \(reading.pressure.label)"
    }

    private var diskLine: String {
        guard let disk = model.disk else { return "디스크 읽는 중" }
        let used = disk.total - disk.available
        return "디스크 전체 \(FloatDiskMath.gigabytes(disk.total)) · 사용 \(FloatDiskMath.gigabytes(used)) · 남음 \(FloatDiskMath.gigabytes(disk.available))"
    }

    private func gb(_ bytes: UInt64) -> String {
        String(format: "%.1fGB", Double(bytes) / 1_000_000_000)
    }
}

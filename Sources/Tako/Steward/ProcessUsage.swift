import Darwin
import Foundation

/// One process's footprint (what Activity Monitor calls Memory, not RSS) and CPU time so far.
struct ProcessUsage {
    var footprint: UInt64
    var cpuNanoseconds: UInt64

    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(info.numer), UInt64(max(info.denom, 1)))
    }()

    static func read(_ pid: pid_t) -> ProcessUsage? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { return nil }
        // rusage times are mach ticks on Apple silicon.
        let ticks = info.ri_user_time + info.ri_system_time
        return ProcessUsage(footprint: info.ri_phys_footprint, cpuNanoseconds: ticks * timebase.numer / timebase.denom)
    }

    /// Tako's own Chromium: its helpers (renderers, GPU, network) run as Tako's children from the
    /// app bundle's Frameworks, outside every session's process tree. So does the cloud browsers'
    /// Chromium, whose helpers are its own children.
    static func browserProcesses() -> (count: Int, footprint: UInt64) {
        let own = children(of: getpid()).filter { path($0)?.contains(".app/Contents/Frameworks/") == true }
        let sizes = (own + own.flatMap(children)).compactMap { read($0)?.footprint }
        return (sizes.count, sizes.reduce(0, +))
    }

    static func children(of pid: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 1024)
        let returned = Int(proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        // libproc answers in pids on some releases and bytes on others.
        let count = min(returned > pids.count ? returned / MemoryLayout<pid_t>.size : returned, pids.count)
        return pids.prefix(max(count, 0)).filter { $0 > 0 }
    }

    /// The process's executable path.
    static func path(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// The process's short name (its executable's), e.g. "claude" or "node".
    static func name(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}

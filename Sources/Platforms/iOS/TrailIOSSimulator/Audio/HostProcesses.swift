import Darwin
import Foundation

/// Read-only lookups in the Mac's process table: a simulator's `launchd_sim`, process names, parents,
/// start times and arguments. Nothing here needs a permission.
enum HostProcesses {
    static func allPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return [] }
        return Array(pids[0..<Int(filled)]).filter { $0 > 0 }
    }

    /// The process's short name (`p_comm`, up to 16 characters). Unlike `proc_name`, it reads processes of
    /// other users too, such as `coreaudiod`.
    static func name(of pid: pid_t) -> String? {
        guard let info = kernelInfo(of: pid) else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return name.isEmpty ? nil : name
    }

    private static func kernelInfo(of pid: pid_t) -> kinfo_proc? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }

    static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let written = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard written == Int32(MemoryLayout<proc_bsdinfo>.size) else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// When the process started. Readable for processes of any user, root's included.
    static func startTime(of pid: pid_t) -> Date? {
        guard let info = kernelInfo(of: pid) else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    /// KERN_PROCARGS2 flattened to one string (a UDID is searched for, not parsed).
    static func arguments(of pid: pid_t) -> String {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buffer[0..<size].map { $0 == 0 ? UInt8(ascii: " ") : $0 }, as: UTF8.self)
    }

    /// The `launchd_sim` whose arguments carry the UDID: the booted simulator's root process.
    static func launchdSimPID(udid: String) -> pid_t? {
        allPIDs().first { isLaunchdSim($0, udid: udid) }
    }

    static func isLaunchdSim(_ pid: pid_t, udid: String) -> Bool {
        name(of: pid) == "launchd_sim" && arguments(of: pid).contains(udid)
    }

    /// The first process with this name.
    static func pid(named target: String) -> pid_t? {
        allPIDs().first { name(of: $0) == target }
    }
}

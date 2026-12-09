import Darwin
import Foundation
import TrailRuntime

/// One guest process, as the host kernel accounts for it.
public struct LaunchdSimProcessEntry: Hashable, Sendable {
    public let pid: Int32
    public let name: String
    public let physicalFootprintBytes: UInt64

    public init(pid: Int32, name: String, physicalFootprintBytes: UInt64) {
        self.pid = pid
        self.name = name
        self.physicalFootprintBytes = physicalFootprintBytes
    }
}

/// One guest process and the executable it runs, read from its argv[0].
public struct LaunchdSimGuestProcess: Hashable, Sendable {
    public let pid: Int32
    public let executablePath: String

    public init(pid: Int32, executablePath: String) {
        self.pid = pid
        self.executablePath = executablePath
    }
}

/// What one Simulator is costing the host right now, plus how loaded the host is.
public struct LaunchdSimProcessSample: Hashable, Sendable {
    public let udid: String
    public let processCount: Int
    public let physicalFootprintBytes: UInt64
    /// The heaviest processes, as many as the caller asked for.
    public let heaviest: [LaunchdSimProcessEntry]
    public let hostLoadAverage1m: Double
    public let hostSwapUsedBytes: UInt64

    public var physicalFootprintMegabytes: Int { Int(physicalFootprintBytes / 1_048_576) }
}

/// Counts and weighs the `launchd_sim` tree of one Simulator without `ps` or `top`.
///
/// A Simulator process costs 30–100 MB of shared-cache relocation whatever it does, so the number
/// of processes is the figure that moves the host; both come from the same walk. The read is in
/// process (`proc_listallpids` + `KERN_PROCARGS2` + `proc_pid_rusage`): about a quarter of a
/// second for 255 processes, cheap enough to attach to a boot timeout or a boot-identity failure
/// when they most need explaining.
public struct LaunchdSimProcessSampler: Sendable {
    private let processLocator: any IOSSimulatorLaunchdProcessLocating

    public init() {
        self.init(processLocator: DarwinLaunchdSimProcessLocator())
    }

    init(processLocator: any IOSSimulatorLaunchdProcessLocating) {
        self.processLocator = processLocator
    }

    /// `nil` when the device has no `launchd_sim`, which is the honest answer for a device that
    /// is not booted — never a sample of zero processes.
    public func sample(udid: String, topCount: Int = 0) -> LaunchdSimProcessSample? {
        guard let pids = treePIDs(udid: udid) else { return nil }

        var entries: [LaunchdSimProcessEntry] = []
        var total: UInt64 = 0
        for pid in pids {
            let footprint = Self.physicalFootprint(of: pid)
            entries.append(
                LaunchdSimProcessEntry(
                    pid: pid,
                    name: Self.name(of: pid),
                    physicalFootprintBytes: footprint
                )
            )
            total &+= footprint
        }

        let host = Self.hostPressure()
        return LaunchdSimProcessSample(
            udid: udid,
            processCount: entries.count,
            physicalFootprintBytes: total,
            heaviest: topCount > 0
                ? Array(entries.sorted { $0.physicalFootprintBytes > $1.physicalFootprintBytes }
                    .prefix(topCount))
                : [],
            hostLoadAverage1m: host.loadAverage1m,
            hostSwapUsedBytes: host.swapUsedBytes
        )
    }

    /// Every process of one Simulator with the executable it runs. `nil` when it is not booted.
    public func guestProcesses(udid: String) -> [LaunchdSimGuestProcess]? {
        treePIDs(udid: udid)?.compactMap { pid in
            DarwinLaunchdSimProcessLocator.arguments(of: pid)?.first.map {
                LaunchdSimGuestProcess(pid: pid, executablePath: $0)
            }
        }
    }

    /// The host pid of the Simulator's `launchd_sim`, the parent of every guest process; nil when
    /// the device is not booted. Crash capture watches it for forks (new app processes).
    public func rootProcessID(udid: String) -> Int32? {
        rootPID(udid: udid)
    }

    /// `launchd_sim` and everything under it, from one read of the host process table.
    private func treePIDs(udid: String) -> [Int32]? {
        guard let root = rootPID(udid: udid) else { return nil }

        let pids: [Int32]
        do {
            pids = try DarwinLaunchdSimProcessLocator.allProcessIDs()
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not read the host process table while walking \(udid, privacy: .id); cause=\(error: error)"
            )
            return nil
        }

        var children: [Int32: [Int32]] = [:]
        for pid in pids {
            guard let parent = Self.parent(of: pid) else { continue }
            children[parent, default: []].append(pid)
        }

        var tree: [Int32] = []
        var stack = [root]
        var seen: Set<Int32> = []
        while let pid = stack.popLast() {
            guard seen.insert(pid).inserted else { continue }
            tree.append(pid)
            stack.append(contentsOf: children[pid] ?? [])
        }
        return tree
    }

    private func rootPID(udid: String) -> Int32? {
        do {
            // Two launchd_sim for one UDID cannot happen; if it ever did, the tree would be
            // ambiguous and a number worse than none.
            let pids = try processLocator.launchdSimPIDs(forUDID: udid)
            return pids.count == 1 ? pids[0] : nil
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not locate launchd_sim while sampling \(udid, privacy: .id); cause=\(error: error)"
            )
            return nil
        }
    }

    /// Load and swap of the host itself: a slim Simulator's point is the host staying usable.
    public static func hostPressure() -> (loadAverage1m: Double, swapUsedBytes: UInt64) {
        var loads = [Double](repeating: 0, count: 3)
        let read = getloadavg(&loads, 3)
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let swapRead = sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0
        return (read > 0 ? loads[0] : 0, swapRead ? usage.xsu_used : 0)
    }

    private static func parent(of pid: Int32) -> Int32? {
        var information = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &information, expected) == expected else {
            return nil
        }
        return Int32(bitPattern: information.pbi_ppid)
    }

    static func physicalFootprint(of pid: Int32) -> UInt64 {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
            }
        }
        return result == 0 ? usage.ri_phys_footprint : 0
    }

    /// `proc_name` fails for guest processes, so the name comes from argv[0] as it does for
    /// `launchd_sim` itself; `proc_name` stays as the fallback.
    private static func name(of pid: Int32) -> String {
        if let executable = DarwinLaunchdSimProcessLocator.arguments(of: pid)?.first,
           let last = executable.split(separator: "/").last
        {
            return String(last)
        }
        var buffer = [CChar](repeating: 0, count: 1_024)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return "?" }
        return String(cString: buffer)
    }
}

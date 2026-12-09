#if canImport(Darwin)
    import Darwin
#endif
import Foundation

/// The TCP ports this Mac's JavaScript dev servers listen on.
///
/// Metro is not always on 8081: a second app, a worktree or `--port` puts it elsewhere, and an iOS
/// Simulator (or an Android emulator through `10.0.2.2`) reaches any host port. Trail reads the
/// listening sockets of the user's `node`/`bun` processes through libproc — no subprocess, no port
/// scan — and the target matcher (application id and device) picks the right one.
public enum HostMetroPorts {
    /// The processes Metro and the Expo CLI run as.
    public static let serverProcessNames: Set<String> = ["node", "bun"]

    /// Candidate Metro endpoints: the default port first, then every listening port of a JavaScript
    /// server process, ascending.
    public static func candidates() -> [MetroEndpoint] {
        var ports = [ReactNativeDefaults.metro.port]
        for port in listeningPorts(processNames: serverProcessNames).sorted() where !ports.contains(port) {
            ports.append(port)
        }
        return ports.map { MetroEndpoint(port: $0) }
    }

    /// The `node`/`bun` processes listening on `port` right now: what a Metro found on that port
    /// runs as. A process watcher on these tells at once when the dev server stops.
    public static func listeningProcessIDs(port: Int) -> Set<Int32> {
        var pids: Set<Int32> = []
        for pid in allProcessIDs() where processNames(serverProcessNames, contain: pid) {
            if listeningPorts(of: pid).contains(port) { pids.insert(pid) }
        }
        return pids
    }

    private static func processNames(_ names: Set<String>, contain pid: Int32) -> Bool {
        names.contains(name(of: pid) ?? "")
    }

    /// Listening TCP ports of the processes named `processNames` that this user can inspect.
    static func listeningPorts(processNames: Set<String>) -> Set<Int> {
        var ports: Set<Int> = []
        for pid in allProcessIDs() where processNames.contains(name(of: pid) ?? "") {
            ports.formUnion(listeningPorts(of: pid))
        }
        return ports
    }

    /// Listening TCP ports of one process; empty when it is gone or not ours.
    static func listeningPorts(of pid: Int32) -> Set<Int> {
        #if canImport(Darwin)
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let capacity = Int(size) / MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let read = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard read > 0 else { return [] }
        var ports: Set<Int> = []
        for fd in fds.prefix(Int(read) / MemoryLayout<proc_fdinfo>.stride)
        where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let got = proc_pidfdinfo(
                pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size)
            )
            guard got == Int32(MemoryLayout<socket_fdinfo>.size),
                  info.psi.soi_kind == Int32(SOCKINFO_TCP),
                  info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN
            else { continue }
            let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport)))
            if port > 0 { ports.insert(port) }
        }
        return ports
        #else
            return []
        #endif
    }

    private static func allProcessIDs() -> [Int32] {
        #if canImport(Darwin)
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        // Room for processes started between the two calls.
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let listed = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        return listed > 0 ? Array(pids.prefix(Int(listed))) : []
        #else
            // libproc is the Mac's; elsewhere Metro is looked for on its default port only.
            return []
        #endif
    }

    private static func name(of pid: Int32) -> String? {
        #if canImport(Darwin)
        // proc_name answers 0 (no name) for a buffer shorter than the kernel's 2 × MAXCOMLEN name.
        var buffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
        #else
            return nil
        #endif
    }
}

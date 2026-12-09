#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif
import Foundation
import TrailAndroidShared
import TrailRuntime

/// The processes the steward reasons about.
package protocol AndroidProcessInspecting: Sendable {
    /// This daemon.
    var current: AndroidProcessIdentity { get }
    /// The process listening on the adb server port (5037), nil when nothing listens.
    func listeningADBServerPID() async -> Int32?
    /// Whether exactly this process (PID and start time) still runs.
    func isRunning(_ process: AndroidProcessIdentity) -> Bool
    /// When that process started; nil when the system does not say.
    func startTime(of pid: Int32) -> Date?
}

/// Restarts the adb server when it lost Local Network access: by itself only when a Trail daemon that has quit started it; with the person's
/// consent (Desktop, `trail doctor --fix adb-server`, MCP) otherwise. Restarting stops the server for
/// about a second: Android Studio, React Native, Flutter and the terminal's adb reconnect by
/// themselves. Trail never runs a server on a private port.
package actor AndroidADBServerSteward {
    static let commandTimeoutNanoseconds: UInt64 = 15_000_000_000
    static let maxRestartAttempts = 3
    private static let logger = TrailLogger(.android, "device.adb-server")

    private let adbPath: String?
    private let executor: any AndroidCommandExecuting
    private let store: AndroidADBServerRecordStore
    private let processes: any AndroidProcessInspecting
    private let anotherTrailUsesADB: @Sendable () async -> Bool

    /// - Parameter anotherTrailUsesADB: whether another Trail on this Mac drives an Android device
    ///   (physical or emulator) through the shared server now. Rule "a daemon only changes what it
    ///   uses": the automatic restart waits while it does.
    package init(
        adbPath: String?,
        executor: any AndroidCommandExecuting,
        store: AndroidADBServerRecordStore,
        processes: any AndroidProcessInspecting,
        anotherTrailUsesADB: @escaping @Sendable () async -> Bool = { false }
    ) {
        self.adbPath = adbPath
        self.executor = executor
        self.store = store
        self.processes = processes
        self.anotherTrailUsesADB = anotherTrailUsesADB
    }

    /// Who started the server that listens now.
    package func starter() async -> AndroidADBServerStarter {
        AndroidADBServerStarter.classify(
            record: store.read(),
            listeningPID: await processes.listeningADBServerPID(),
            me: processes.current,
            isAlive: { [processes] in processes.isRunning($0) }
        )
    }

    /// After this daemon ran `start-server` at `since`: records the listening server as this daemon's, but
    /// only when that server started at or after `since`. adb exits 0 when a server already answers, so an
    /// older server (another program won the race) is not Trail's and is never recorded as such.
    /// - Returns: whether the record was written.
    @discardableResult
    package func recordStartedServer(since: Date) async -> Bool {
        guard let serverPID = await processes.listeningADBServerPID() else {
            Self.logger.debug("adb server started but nothing listens on 5037; no record written")
            return false
        }
        guard let startedAt = processes.startTime(of: serverPID), startedAt >= since else {
            Self.logger.debug("adb server listening on 5037 was up before Trail's start; not recorded as Trail's")
            return false
        }
        do {
            try store.write(AndroidADBServerRecord(serverPID: serverPID, starter: processes.current))
            return true
        } catch {
            Self.logger.debug("adb server record could not be written", ["error": .error(error)])
            return false
        }
    }

    /// `kill-server` then `start-server` from this daemon, so the new server takes this daemon's
    /// Local Network access. Every Trail on this Mac starts the adb server when it sees none, so right
    /// after the kill another daemon can win: our `start-server` then exits non-zero while that other
    /// program's server listens. The server is then not ours (and no record is written): try again, up to
    /// `attempts` times (each kills the server that listens, so only a restart the person asked for retries).
    /// Throws when no SDK adb is known or the server never came back as ours.
    package func restart(attempts: Int = AndroidADBServerSteward.maxRestartAttempts) async throws {
        guard let adbPath else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail has no Android SDK adb to restart the adb server with."
            )
        }
        var anotherProgramListens = false
        for attempt in 1 ... max(1, attempts) {
            let kill = try await executor.run(
                AndroidCommand(executable: adbPath, arguments: ["kill-server"]),
                timeoutNanoseconds: Self.commandTimeoutNanoseconds
            )
            if !kill.termination.succeeded {
                // Nothing running is not a failure: the start below decides.
                Self.logger.debug("adb kill-server did not succeed", ["termination": .private("\(kill.termination)")])
            }
            let startedAt = Date()
            let start = try await executor.run(
                AndroidCommand(executable: adbPath, arguments: ["start-server"]),
                timeoutNanoseconds: Self.commandTimeoutNanoseconds
            )
            let listening = await processes.listeningADBServerPID() != nil
            if start.termination.succeeded, listening, await recordStartedServer(since: startedAt) {
                Self.logger.notice("adb server restarted by Trail")
                return
            }
            anotherProgramListens = listening
            Self.logger.debug(
                "adb start-server did not give Trail the server",
                [
                    "attempt": .private("\(attempt)"),
                    "termination": .private("\(start.termination)"),
                    "anotherServerListens": .private("\(listening)"),
                ]
            )
        }
        throw TrailError(
            code: .hostTransportUnavailable,
            message: anotherProgramListens
                ? "Another program started the adb server again before Trail could."
                : "The adb server did not start again.",
            retryable: true
        )
    }

    /// The user turned Wi-Fi on, so the adb server must browse mDNS (Trail started it without, until now):
    /// restarts a server this daemon or a quit Trail started, and only while no other Trail drives an
    /// Android device through it. Any other server (Android Studio, a terminal) is left alone: its own
    /// mDNS setting stays. True when it restarted.
    package func restartForLocalNetworkIntent() async -> Bool {
        let starter = await starter()
        guard starter == .thisTrail || starter == .trailGone else { return false }
        guard await !anotherTrailUsesADB() else {
            Self.logger.debug("adb server kept without mDNS: another Trail uses an Android device through it")
            return false
        }
        do {
            try await restart(attempts: 1)
            return true
        } catch {
            Self.logger.debug("adb server restart for the Wi-Fi intent failed", ["error": .error(error)])
            return false
        }
    }

    /// The automatic half: restarts only a server a quit Trail daemon left, and only while no
    /// other Trail drives an Android device through it (killing it would drop that Trail's Session).
    /// True when it did.
    package func restartIfLeftByTrail() async -> Bool {
        guard await starter() == .trailGone else { return false }
        guard await !anotherTrailUsesADB() else {
            Self.logger.debug("adb server left by a quit Trail kept: another Trail uses an Android device through it")
            return false
        }
        do {
            // One kill only: a server another program starts right after it is not Trail's to kill again.
            try await restart(attempts: 1)
            return true
        } catch {
            Self.logger.debug("automatic adb server restart failed", ["error": .error(error)])
            return false
        }
    }
}

/// The real processes: `lsof` for the listener on 5037, `proc_pidinfo` for start times.
package struct SystemProcessInspector: AndroidProcessInspecting {
    private static let logger = TrailLogger(.android, "device.adb-server")
    private let executor: any AndroidCommandExecuting

    package init(executor: any AndroidCommandExecuting) {
        self.executor = executor
    }

    package var current: AndroidProcessIdentity {
        let pid = getpid()
        return AndroidProcessIdentity(pid: pid, startedAt: Self.startTime(of: pid) ?? .distantPast)
    }

    package func listeningADBServerPID() async -> Int32? {
        do {
            let result = try await executor.run(
                AndroidCommand(executable: "/usr/sbin/lsof", arguments: ["-nP", "-iTCP:5037", "-sTCP:LISTEN", "-t"]),
                timeoutNanoseconds: 5_000_000_000
            )
            // lsof exits 1 when nothing listens.
            return result.standardOutput.split(whereSeparator: \.isNewline).lazy.compactMap { Int32($0) }.first
        } catch {
            Self.logger.debug("lsof could not read the adb server port", ["error": .error(error)])
            return nil
        }
    }

    package func isRunning(_ process: AndroidProcessIdentity) -> Bool {
        Self.startTime(of: process.pid) == process.startedAt
    }

    package func startTime(of pid: Int32) -> Date? {
        Self.startTime(of: pid)
    }

    static func startTime(of pid: Int32) -> Date? {
        #if canImport(Darwin)
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
                + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
        #elseif os(Linux)
            // Field 22 of /proc/<pid>/stat is the start in clock ticks after boot (`btime` in
            // /proc/stat). The command name (field 2) may hold spaces: split after its ')'.
            guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
                  let close = stat.lastIndex(of: ")"),
                  let system = try? String(contentsOfFile: "/proc/stat", encoding: .utf8),
                  let bootLine = system.split(separator: "\n").first(where: { $0.hasPrefix("btime ") }),
                  let boot = Double(bootLine.dropFirst("btime ".count))
            else { return nil }
            let fields = stat[stat.index(after: close)...].split(separator: " ")
            // fields[0] is field 3 (state), so field 22 is fields[19].
            guard fields.count > 19, let ticks = Double(fields[19]) else { return nil }
            return Date(timeIntervalSince1970: boot + ticks / Double(sysconf(Int32(_SC_CLK_TCK))))
        #else
            return nil
        #endif
    }
}

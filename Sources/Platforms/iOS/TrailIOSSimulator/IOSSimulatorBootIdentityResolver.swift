import Darwin
import Foundation
import TrailRuntime

protocol IOSSimulatorBootIdentityResolving: Sendable {
    func resolveBootIdentity(for device: DeviceDescriptor) throws -> String
}

/// Identifies one boot instance of an iOS Simulator by the generation of its host `launchd_sim`.
///
/// Every boot starts exactly one `launchd_sim` on the host whose bootstrap argument lives under the
/// device's own `<UDID>/data` directory; its PID plus kernel start time cannot survive a reboot or
/// a PID reuse. The read is in process (`proc_listallpids` + `KERN_PROCARGS2`), so readiness never
/// pays the `simctl spawn` floor (~1 s, and it times out under load right after power-on).
struct IOSSimulatorBootIdentityResolver: IOSSimulatorBootIdentityResolving {
    private let processLocator: any IOSSimulatorLaunchdProcessLocating
    private let processIdentityProvider: any HostProcessIdentityProviding

    init(
        processLocator: any IOSSimulatorLaunchdProcessLocating = DarwinLaunchdSimProcessLocator(),
        processIdentityProvider: any HostProcessIdentityProviding = DarwinProcessIdentityProvider()
    ) {
        self.processLocator = processLocator
        self.processIdentityProvider = processIdentityProvider
    }

    func resolveBootIdentity(for device: DeviceDescriptor) throws -> String {
        guard device.observedState == .started else {
            throw TrailError(
                code: .deviceNotReady,
                message: "A boot identity requires an already booted iOS Simulator.",
                retryable: true,
                details: [.init(key: "deviceId", value: device.deviceID.rawValue)]
            )
        }

        let udid = device.deviceID.nativeIdentifier
        let launchdPID = try uniqueLaunchdPID(for: device.deviceID, udid: udid)
        guard let processIdentity = processIdentityProvider.identity(for: launchdPID) else {
            throw unavailableIdentityError(deviceID: device.deviceID, cause: "process_not_found")
        }
        // A reboot between enumeration and the start-time read would pair the new PID with the old
        // generation; the second read proves both belong to the same process.
        let confirmedPID = try uniqueLaunchdPID(for: device.deviceID, udid: udid)
        guard confirmedPID == launchdPID,
              processIdentityProvider.identity(for: confirmedPID) == processIdentity
        else {
            throw unavailableIdentityError(deviceID: device.deviceID, cause: "launchd_sim_changed")
        }

        return Self.compose(
            deviceID: device.deviceID,
            runtime: device.runtime,
            processIdentity: processIdentity
        )
    }

    private func uniqueLaunchdPID(for deviceID: DeviceID, udid: String) throws -> Int32 {
        let pids = try processLocator.launchdSimPIDs(forUDID: udid)
        guard let pid = pids.first else {
            throw unavailableIdentityError(deviceID: deviceID, cause: "launchd_sim_not_found")
        }
        guard pids.count == 1 else {
            throw unavailableIdentityError(deviceID: deviceID, cause: "launchd_sim_ambiguous")
        }
        return pid
    }

    static func compose(
        deviceID: DeviceID,
        runtime: String,
        processIdentity: HostProcessIdentity
    ) -> String {
        let processToken = "\(processIdentity.pid):\(processIdentity.startSeconds):\(processIdentity.startMicroseconds)"
        return "launchd-sim:\(deviceID.rawValue.utf8.count):\(deviceID.rawValue):\(runtime.utf8.count):\(runtime):\(processToken.utf8.count):\(processToken)"
    }

    private func unavailableIdentityError(
        deviceID: DeviceID,
        cause: String
    ) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "Could not establish the iOS Simulator boot identity.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "cause", value: cause),
            ]
        )
    }
}

extension IOSSimulatorBootIdentityResolver {
    /// Seconds since the guest's `launchd_sim` started, which is its boot; `nil` when the
    /// Simulator is not running or the process cannot be read.
    static func secondsSinceBoot(
        udid: String,
        locator: any IOSSimulatorLaunchdProcessLocating = DarwinLaunchdSimProcessLocator(),
        identities: any HostProcessIdentityProviding = DarwinProcessIdentityProvider(),
        now: Date = Date()
    ) -> UInt64? {
        do {
            let pids = try locator.launchdSimPIDs(forUDID: udid)
            guard pids.count == 1, let identity = identities.identity(for: pids[0]) else {
                return nil
            }
            let started = Double(identity.startSeconds) + Double(identity.startMicroseconds) / 1_000_000
            let elapsed = now.timeIntervalSince1970 - started
            return elapsed > 0 ? UInt64(elapsed) : 0
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not read the Simulator boot time udid=\(udid, privacy: .id) cause=\(error: error)"
            )
            return nil
        }
    }
}

protocol IOSSimulatorLaunchdProcessLocating: Sendable {
    /// Host PIDs of every `launchd_sim` whose bootstrap path belongs to `udid`.
    func launchdSimPIDs(forUDID udid: String) throws -> [Int32]
}

struct DarwinLaunchdSimProcessLocator: IOSSimulatorLaunchdProcessLocating {
    static let processName = "launchd_sim"

    func launchdSimPIDs(forUDID udid: String) throws -> [Int32] {
        // `proc_name` fails for launchd_sim (spawned by CoreSimulatorService), so the process name
        // comes from argv[0] in the same KERN_PROCARGS2 read that carries the bootstrap path.
        // Processes whose arguments are unreadable (other users, system daemons) cannot be a
        // launchd_sim of this user's device set and are skipped.
        try Self.allProcessIDs().filter { pid in
            guard let arguments = Self.arguments(of: pid), Self.isLaunchdSim(arguments) else {
                return false
            }
            return Self.bootstrapArgumentsBelong(arguments, toUDID: udid)
        }
    }

    static func isLaunchdSim(_ arguments: [String]) -> Bool {
        guard let executable = arguments.first else { return false }
        return executable.split(separator: "/").last.map(String.init) == processName
    }

    /// `launchd_sim <device set>/<UDID>/data/var/run/launchd_bootstrap.plist`: the UDID must be a
    /// whole path component directly above the device's `data` directory.
    static func bootstrapArgumentsBelong(_ arguments: [String], toUDID udid: String) -> Bool {
        let marker = "/\(udid)/data/"
        return arguments.dropFirst().contains { $0.contains(marker) }
    }

    static func allProcessIDs() throws -> [Int32] {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else {
            throw processTableUnavailable()
        }
        // Headroom for processes started between the size query and the listing.
        var pids = [Int32](repeating: 0, count: Int(estimated) + 64)
        let count = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else {
            throw processTableUnavailable()
        }
        return pids.prefix(Int(count)).filter { $0 > 0 }
    }

    private static func processTableUnavailable() -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The host process table could not be read.",
            retryable: true,
            details: [.init(key: "errno", value: String(errno))]
        )
    }

    /// argv of `pid` from `KERN_PROCARGS2`.
    static func arguments(of pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parseProcessArguments(Array(buffer.prefix(size)))
    }

    /// `KERN_PROCARGS2` layout: `argc` (Int32), the exec path, NUL padding, then `argc` strings.
    static func parseProcessArguments(_ buffer: [UInt8]) -> [String]? {
        let headerSize = MemoryLayout<Int32>.size
        guard buffer.count > headerSize else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }

        var index = headerSize
        while index < buffer.count, buffer[index] != 0 { index += 1 }
        while index < buffer.count, buffer[index] == 0 { index += 1 }

        var arguments: [String] = []
        arguments.reserveCapacity(Int(argc))
        while arguments.count < Int(argc), index < buffer.count {
            let start = index
            while index < buffer.count, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments.count == Int(argc) ? arguments : nil
    }
}

struct HostProcessIdentity: Sendable, Hashable {
    let pid: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
}

protocol HostProcessIdentityProviding: Sendable {
    func identity(for pid: Int32) -> HostProcessIdentity?
}

struct DarwinProcessIdentityProvider: HostProcessIdentityProviding {
    func identity(for pid: Int32) -> HostProcessIdentity? {
        guard pid > 0 else { return nil }

        var information = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bytesRead = proc_pidinfo(
            pid,
            PROC_PIDTBSDINFO,
            0,
            &information,
            expectedSize
        )
        guard bytesRead == expectedSize,
              information.pbi_pid == UInt32(pid)
        else {
            return nil
        }

        return HostProcessIdentity(
            pid: pid,
            startSeconds: information.pbi_start_tvsec,
            startMicroseconds: information.pbi_start_tvusec
        )
    }
}

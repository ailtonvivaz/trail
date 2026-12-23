import CoreAudio
import Foundation

/// Which of the Mac's processes belong to one booted simulator, and whether one of them is playing.
/// Reading it needs no permission and records nothing.
public struct IOSSimulatorSoundProcesses: Sendable {
    /// VoiceOver and `systemsoundserver-simd` keep their output running while they are quiet. The kernel cuts
    /// a name at 16 characters.
    private static let alwaysRunning: Set<String> = ["vot", "systemsoundserve"]

    private let root: pid_t

    /// nil when the simulator is not booted.
    public init?(udid: String) {
        guard let root = HostProcesses.launchdSimPID(udid: udid) else { return nil }
        self.root = root
    }

    /// The same simulator boot is still running.
    public func isRunning(udid: String) -> Bool { HostProcesses.isLaunchdSim(root, udid: udid) }

    public func contains(_ pid: pid_t) -> Bool {
        var current = pid
        // The processes that play are children of `launchd_sim`; an app extension's helper may be deeper.
        for _ in 0 ..< 8 {
            if current == root { return true }
            guard current > 1, let parent = HostProcesses.parentPID(of: current) else { return false }
            current = parent
        }
        return false
    }

    /// Whether an app or service of the simulator has its output running. It can be running and quiet.
    public func isPlaying() -> Bool {
        do {
            return try AudioHardwareSystem.shared.processes.contains { process in
                guard let pid = try? process.pid, (try? process.isRunningOutput) == true, contains(pid) else { return false }
                return !Self.alwaysRunning.contains(HostProcesses.name(of: pid) ?? "")
            }
        } catch {
            IOSSimulatorLog.runtime.debug("Could not list the Mac's audio processes: \(error: error)")
            return false
        }
    }
}

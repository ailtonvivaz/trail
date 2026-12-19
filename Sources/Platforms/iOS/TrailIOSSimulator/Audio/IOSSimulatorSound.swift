import Foundation

/// Whether a booted simulator still has sound. A simulator connects to Core Audio when it boots; when
/// `coreaudiod` restarts (installing or removing any audio driver does it) every simulator booted before
/// keeps a dead connection: no input, no output, and a route that falls back to the Mac's microphone.
/// Only restarting the simulator brings sound back; choosing its input again does not.
public enum IOSSimulatorSound {
    /// True when the simulator booted before Core Audio last started. False when either is unknown.
    public static func lostSound(udid: String) -> Bool {
        simulatorsWithoutSound(udids: [udid]).contains(udid)
    }

    /// Check all the open simulators against the same Core Audio start time in one process scan.
    public static func simulatorsWithoutSound(udids: Set<String>) -> Set<String> {
        guard !udids.isEmpty else { return [] }
        var coreAudio: Date?
        var boots: [String: Date] = [:]
        for pid in HostProcesses.allPIDs() {
            switch HostProcesses.name(of: pid) {
            case "coreaudiod":
                coreAudio = HostProcesses.startTime(of: pid)
            case "launchd_sim":
                let arguments = HostProcesses.arguments(of: pid)
                if let udid = udids.first(where: { arguments.contains("/\($0)/data/") }) {
                    boots[udid] = HostProcesses.startTime(of: pid)
                }
            default:
                continue
            }
            if coreAudio != nil, boots.count == udids.count { break }
        }
        guard let coreAudio else { return [] }
        return Set(boots.compactMap { udid, boot in
            lostSound(simulatorBoot: boot, coreAudioStart: coreAudio) ? udid : nil
        })
    }

    static func lostSound(simulatorBoot: Date, coreAudioStart: Date) -> Bool {
        simulatorBoot < coreAudioStart
    }
}

import Foundation

/// Whether a booted simulator still has sound. A simulator connects to Core Audio when it boots; when
/// `coreaudiod` restarts (installing or removing any audio driver does it) every simulator booted before
/// keeps a dead connection: no input, no output, and a route that falls back to the Mac's microphone.
/// Only restarting the simulator brings sound back; choosing its input again does not.
public enum IOSSimulatorSound {
    /// True when the simulator booted before Core Audio last started. False when either is unknown.
    public static func lostSound(udid: String) -> Bool {
        guard let coreAudio = HostProcesses.pid(named: "coreaudiod").flatMap(HostProcesses.startTime(of:)),
              let simulator = HostProcesses.launchdSimPID(udid: udid).flatMap(HostProcesses.startTime(of:))
        else { return false }
        return lostSound(simulatorBoot: simulator, coreAudioStart: coreAudio)
    }

    static func lostSound(simulatorBoot: Date, coreAudioStart: Date) -> Bool {
        simulatorBoot < coreAudioStart
    }
}

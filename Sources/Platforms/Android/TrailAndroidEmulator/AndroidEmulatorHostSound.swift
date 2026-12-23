import Foundation

/// Who plays a running Emulator's sound on the Mac. An Emulator Trail starts has no output of its own: that
/// Trail plays its `streamAudio` on the output the person chose, or nowhere. The Emulator can only choose
/// its output when it starts, and names the Trail that plays it so that no other one does too.
package enum AndroidEmulatorHostSound {
    private static let output = "QEMU_AUDIO_DRV"
    private static let owner = "TRAIL_SOUND_OWNER"

    static func environment(
        owner name: String, base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        base.merging([output: "none", owner: name]) { $1 }
    }

    #if os(macOS)
        /// Whether `owner` started this process, so nobody hears it unless that Trail plays it.
        package static func isPlayed(by owner: String, processID: Int32) -> Bool {
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, processID]
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return false }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return false }
            return isPlayed(by: owner, argumentsAndEnvironment: buffer.prefix(size))
        }
    #endif

    /// The process's arguments and environment, one NUL-terminated string after the other.
    static func isPlayed(by name: String, argumentsAndEnvironment bytes: some Sequence<UInt8>) -> Bool {
        let wanted = Array("\(owner)=\(name)".utf8)
        return bytes.split(separator: 0).contains { $0.elementsEqual(wanted) }
    }
}

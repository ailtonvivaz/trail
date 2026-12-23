import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("trail sound")
struct TrailSoundCommandTests {
    struct Example: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let state: SoundOutputState
        let text: String
    }

    @Test("Status says what is heard, where, and what is missing", arguments: [
        Example(
            testDescription: "an agent",
            state: .init(
                deviceID: "ios:one", silence: "agent", agentUsing: true,
                outputs: [.init(id: "a", name: "Speakers"), .init(id: "b", name: "USB")], defaultOutput: "a"
            ),
            text: "Sound: silent while an agent uses the device\nOutput: the Mac's current output\nAgents: silent while one uses the device\n  a  Speakers (current)\n  b  USB"
        ),
        Example(
            testDescription: "an agent that just stopped",
            state: .init(deviceID: "ios:one", silence: "agent", agentUsing: true, recentAgent: "Agent"),
            text: "Sound: silent, Agent just used the device\nOutput: the Mac's current output\nAgents: silent while one uses the device"
        ),
        Example(
            testDescription: "a chosen output",
            state: .init(deviceID: "ios:one", output: "b", muteForAgents: false, outputs: [.init(id: "b", name: "USB")]),
            text: "Sound: on\nOutput: USB\nAgents: heard\n  b  USB"
        ),
        Example(
            testDescription: "a chosen output that is away",
            state: .init(deviceID: "ios:one", output: "b", outputName: "USB", outputAvailable: false),
            text: "Sound: on\nOutput: USB, not available: plays on the Mac's current output\nAgents: silent while one uses the device"
        ),
        Example(
            testDescription: "no driver",
            state: .init(deviceID: "ios:one", needsDriver: true, output: "system"),
            text: "Sound: on\nOutput: the Mac's current output\nAgents: silent while one uses the device\nTrail's audio driver is missing or out of date, so this device cannot be silenced: trail microphone driver install"
        ),
        Example(
            testDescription: "an emulator of another tool",
            state: .init(deviceID: "android:one", unsupportedReason: "startedOutsideTrail"),
            text: "Another tool started this emulator: it plays its own sound. Restart it with Trail to change that."
        ),
    ])
    func status(_ example: Example) {
        #expect(soundOutputText(example.state) == example.text)
    }

    @Test("The commands parse", arguments: [
        ["sound"], ["sound", "status", "--json"], ["sound", "mute"], ["sound", "unmute", "--device", "ios:one"],
        ["sound", "output", "system"], ["sound", "agents", "hear"],
    ])
    func parses(arguments: [String]) throws {
        _ = try TrailCommand.parseAsRoot(arguments)
    }
}

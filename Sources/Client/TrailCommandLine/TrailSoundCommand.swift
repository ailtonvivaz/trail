import ArgumentParser
import TrailClient

struct SoundCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sound",
        abstract: "Choose where a simulator or emulator plays its sound on the Mac.",
        discussion: """
        A device plays on the Mac's current output, or on the one you choose, and is silent while an agent uses it \
        ('trail sound agents' changes that); its sound comes back two minutes after the agent's last command, or at once when you take the device over. Videos keep \
        the sound in every case. Silencing an iOS Simulator needs Trail's audio driver \
        ('trail microphone driver install'). An emulator started outside Trail always plays its own sound.
        """,
        subcommands: [
            SoundStatusCommand.self, SoundMuteCommand.self, SoundUnmuteCommand.self, SoundOutputCommand.self,
            SoundAgentsCommand.self,
        ],
        defaultSubcommand: SoundStatusCommand.self
    )
}

private struct SoundOptions: ParsableArguments {
    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    func run(command: String, change: SoundOutputChange? = nil) async throws {
        try await runCommand(command: command, json: json) { environment, output in
            let deviceID = try await selectDevice(
                explicitDeviceID: device, environment: environment, output: output
            ).deviceID
            let state = if let change {
                try await environment.changeSoundOutput(deviceID, change)
            } else {
                try await environment.soundOutput(deviceID)
            }
            try output.success(command: command, payload: state, json: json, human: soundOutputText(state))
        }
    }
}

private struct SoundStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show where the device plays, why it is silent and the Mac's outputs."
    )

    @OptionGroup var options: SoundOptions

    mutating func run() async throws { try await options.run(command: "sound.status") }
}

private struct SoundMuteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mute",
        abstract: "Silence the device on the Mac.",
        discussion: "While an agent uses the device, this lasts until the agent finishes. Otherwise it stays until 'trail sound unmute'."
    )

    @OptionGroup var options: SoundOptions

    mutating func run() async throws { try await options.run(command: "sound.mute", change: .muted(true)) }
}

private struct SoundUnmuteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unmute",
        abstract: "Hear the device on the Mac again.",
        discussion: "While an agent uses the device, you hear it until that agent finishes; the next one starts silent. An agent cannot turn on a device a person muted."
    )

    @OptionGroup var options: SoundOptions

    mutating func run() async throws { try await options.run(command: "sound.unmute", change: .muted(false)) }
}

private struct SoundOutputCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "output",
        abstract: "Choose the Mac output the device plays on.",
        discussion: "Only a person makes this choice. It stays with the device. If that output disconnects, the device plays on the Mac's current output until it is back; Bluetooth headphones are back once they are the Mac's current output or you choose them again."
    )

    @OptionGroup var options: SoundOptions

    @Argument(help: "system (the Mac's current output), none (no sound, whoever uses the device) or an output's id from 'trail sound status'.")
    var output: String

    mutating func run() async throws { try await options.run(command: "sound.output", change: .output(output)) }
}

private struct SoundAgentsCommand: AsyncParsableCommand {
    enum Choice: String, ExpressibleByArgument, CaseIterable { case mute, hear }

    static let configuration = CommandConfiguration(
        commandName: "agents",
        abstract: "Choose whether the device is silent while an agent uses it.",
        discussion: "Only a person makes this choice. It stays with the device, whatever its output."
    )

    @OptionGroup var options: SoundOptions

    @Argument(help: "mute (silent while an agent uses the device) or hear.")
    var choice: Choice

    mutating func run() async throws {
        try await options.run(command: "sound.agents", change: .muteForAgents(choice == .mute))
    }
}

func soundOutputText(_ state: SoundOutputState) -> String {
    if let reason = state.unsupportedReason {
        return switch reason {
        case "physicalDevice": "A physical device plays on its own speaker."
        case "startedOutsideTrail": "Another tool started this emulator: it plays its own sound. Restart it with Trail to change that."
        default: "This device's sound output cannot be changed on this Mac."
        }
    }
    let output = switch state.output {
    case SoundOutputState.system: "the Mac's current output"
    default: state.chosenName
    }
    let now = switch state.silence {
    case "person": "off"
    case "agent": state.recentAgent.map { "silent, \($0) just used the device" } ?? "silent while an agent uses the device"
    default: "on"
    }
    var lines = ["Sound: \(now)", "Output: \(output)\(state.outputAvailable ? "" : ", not available: plays on the Mac's current output")",
                 "Agents: \(state.muteForAgents ? "silent while one uses the device" : "heard")"]
    if state.needsDriver {
        lines.append("Trail's audio driver is missing or out of date, so this device cannot be silenced: trail microphone driver install")
    }
    lines += state.outputs.map { "  \($0.id)  \($0.name)\($0.id == state.defaultOutput ? " (current)" : "")" }
    return lines.joined(separator: "\n")
}

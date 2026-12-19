import ArgumentParser
import Foundation
import TrailClient

struct MicrophoneCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "microphone",
        abstract: "Read or change the device's microphone input.",
        subcommands: [
            MicrophoneGetCommand.self, MicrophoneSetCommand.self, MicrophonePresetsCommand.self,
            MicrophoneDriverCommand.self,
        ],
        defaultSubcommand: MicrophoneGetCommand.self
    )
}

private struct MicrophoneOptions: ParsableArguments {
    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    func run(command: String, selection: MicrophoneSelection? = nil) async throws {
        try await runCommand(command: command, json: json) { environment, output in
            let deviceID = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            ).deviceID
            let state: MicrophoneState
            if let selection {
                state = try await environment.setMicrophone(deviceID, selection)
            } else {
                state = try await environment.microphone(deviceID)
            }
            try output.success(command: command, payload: state, json: json, human: microphoneDescription(state))
        }
    }
}

private struct MicrophoneGetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Show supported sources, microphone activity and recent changes."
    )

    @OptionGroup var options: MicrophoneOptions

    mutating func run() async throws {
        try await options.run(command: "microphone.get")
    }
}

private struct MicrophoneSetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Choose the device's microphone input.",
        discussion: """
        Check supported sources with 'trail microphone get'. --app names the app to follow; the choice covers \
        the entire device, so a speech recognizer recording for the app hears it too. On iOS Simulator, every \
        source needs Trail Microphone ('trail microphone driver install'). Each recording by the app plays the \
        audio from the start, after half a second of silence. Speech takes up to 256 characters. Host plays one \
        of the Mac's inputs (--input, an id from 'trail microphone get'; the Mac's default input without it): \
        Trail asks for microphone access when you choose it and opens the input only while the device records. \
        It carries real sound from around the Mac: select it only when a person asks, never as an automation step. The app still needs its own microphone permission. Use off to restore the previous \
        input if it hasn't changed.
        """
    )

    @OptionGroup var options: MicrophoneOptions
    @OptionGroup var input: MicrophoneSourceOptions

    @Option(name: .long, help: "Bundle identifier or package name of the installed app to follow. Required except for off.")
    var app: String?

    mutating func run() async throws {
        try await options.run(command: "microphone.set", selection: input.selection(app: app))
    }
}

private struct MicrophoneSourceOptions: ParsableArguments {
    @Argument(help: "Input source. Check supported sources with 'trail microphone get'.")
    var source: String

    @Option(name: .long, help: "Absolute path to the audio file on the host.")
    var path: String?

    @Flag(name: .long, help: "Repeat the audio file.")
    var loop = false

    @Option(name: .long, help: "Text to speak.")
    var text: String?

    @Option(name: .long, help: "Name or identifier of an installed voice.")
    var voice: String?

    @Option(name: .long, help: "Speech language code, such as en-US.")
    var language: String?

    @Option(name: .long, help: "For host, the id of the Mac's input to play, from 'trail microphone get'.")
    var input: String?

    func selection(app: String?) -> MicrophoneSelection {
        MicrophoneSelection(
            source: source,
            applicationID: app,
            path: path,
            loop: loop ? true : nil,
            text: text,
            voice: voice,
            language: language,
            input: input
        )
    }
}

func microphoneDescription(_ state: MicrophoneState) -> String {
    switch state.unsupportedReason {
    case "physicalDevice":
        return "Microphone simulation is unavailable on physical devices."
    case "androidCaptureUnavailable":
        return "Trail can't confirm that an app is recording on this Android Emulator."
    case "driverRequired":
        return "Install Trail Microphone to simulate a microphone in \(state.deviceID): trail microphone driver install"
    case "restartRequired":
        return "\(state.deviceID) has had no sound since the Mac's sound restarted. Restart it to simulate a microphone: trail devices restart \(state.deviceID)"
    case .some:
        return "Microphone simulation is unavailable on \(state.deviceID)."
    case nil:
        break
    }
    var lines = [
        "Microphone for \(state.deviceID)",
        "Source: \(state.source)",
        "Supported sources: \(state.supportedSources.joined(separator: ", "))",
    ]
    lines.append("Mac microphone access: \(state.permission)")
    if let applicationID = state.applicationID { lines.append("App: \(applicationID)") }
    if let selected = state.selection?.input ?? (state.source == "host" ? state.defaultInput : nil),
       let name = state.inputs.first(where: { $0.id == selected })?.name {
        lines.append("Input: \(name)")
    }
    if let duration = state.audioDuration { lines.append("Audio length: \(duration) s") }
    if let level = state.level { lines.append("Input level: \(level)") }
    if state.injecting {
        lines.append("The app is recording.")
    } else if ["file", "speech", "host"].contains(state.source) {
        lines.append("Waiting for the app to record")
    }
    if state.source == "releasing" {
        lines.append("Use off again to restore the previous input.")
    } else if state.pending {
        lines.append("Waiting for a source")
    }
    if !state.inputs.isEmpty {
        lines.append("Mac inputs (--input):")
        for input in state.inputs {
            lines.append("  \(input.id)\t\(input.name)\(input.id == state.defaultInput ? " (default)" : "")")
        }
    }
    for event in state.history {
        let time = Date(timeIntervalSince1970: event.timestamp).ISO8601Format()
        var line = "\(time) \(event.source) \(event.kind)"
        if let duration = event.duration { line += " (\(duration) s)" }
        if let detail = event.text ?? event.fileName { line += " \(String(reflecting: detail))" }
        lines.append(line)
    }
    return lines.joined(separator: "\n")
}

private struct MicrophonePresetsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "presets",
        abstract: "Manage an app's file and speech presets: pinned ones, and the five it heard most recently.",
        subcommands: [List.self, Save.self, Delete.self]
    )

    struct Options: ParsableArguments {
        @Option(name: .long, help: "Application identifier.")
        var app: String

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        func run(
            _ command: String,
            action: (TrailCommandApplicationEnvironment, String) async throws -> MicrophonePresetCollection
        ) async throws {
            try await runCommand(command: command, json: json) { environment, output in
                let collection = try await action(environment.applications, app)
                let rows = collection.presets.map { preset in
                    let input = preset.selection
                    let detail = input.path ?? input.text ?? ""
                    return "\(preset.id)\t\(preset.pinned ? "pinned" : "recent")\t\(preset.name)\t\(input.source)\t\(String(reflecting: detail))"
                }
                try output.success(
                    command: command,
                    payload: collection,
                    json: json,
                    human: rows.isEmpty ? "No microphone presets saved for \(app)." : rows.joined(separator: "\n")
                )
            }
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "Show the app's presets.")
        @OptionGroup var options: Options

        mutating func run() async throws {
            try await options.run("microphone.presets.list") { applications, app in
                try await applications.microphonePresets(app)
            }
        }
    }

    struct Save: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "save",
            abstract: "Save file or speech settings without changing the active source.",
            discussion: """
            A saved preset is pinned: kept until deleted. With --id, saving renames, changes or pins a preset, \
            a recent one included; --no-pinned returns it to the recent ones.
            """
        )
        @OptionGroup var options: Options
        @OptionGroup var input: MicrophoneSourceOptions
        @Option(name: .long, help: "Preset name.") var name: String
        @Option(name: .long, help: "ID of a preset to update.") var id: String?
        @Flag(inversion: .prefixedNo, help: "Keep it until deleted.") var pinned = true

        mutating func run() async throws {
            let preset = MicrophonePreset(id: id ?? "", name: name, selection: input.selection(app: options.app), pinned: pinned)
            try await options.run("microphone.presets.save") { applications, _ in
                try await applications.saveMicrophonePreset(preset)
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "delete", abstract: "Delete a saved preset from the app's library."
        )
        @OptionGroup var options: Options
        @OptionGroup var confirmation: TrailConfirmationOptions
        @Argument(help: "Preset ID from 'microphone presets list'.") var presetID: String

        mutating func run() async throws {
            let id = presetID
            let confirmed = confirmation.confirm
            try await options.run("microphone.presets.delete") { applications, app in
                guard confirmed else {
                    throw TrailClientError(
                        code: .confirmationRequired,
                        message: "Deleting a microphone preset requires --confirm.",
                        details: [
                            .init(key: "effect", value: "delete_microphone_preset"),
                            .init(key: "summary", value: "Delete microphone preset \(id) for \(app)."),
                        ]
                    )
                }
                return try await applications.deleteMicrophonePreset(app, id)
            }
        }
    }
}

private struct MicrophoneDriverCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "driver",
        abstract: "Check, install or remove Trail Microphone, the virtual input iOS Simulators hear.",
        subcommands: [Status.self, Install.self, Remove.self],
        defaultSubcommand: Status.self
    )

    struct Options: ParsableArguments {
        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        func run(
            _ command: String,
            changesCoreAudio: Bool = false,
            action: @escaping @Sendable (TrailCommandEnvironment) async throws -> MicrophoneDriverState
        ) async throws {
            if changesCoreAudio, !json {
                // macOS words the administrator prompt itself and names traild, so say what it is for.
                FileHandle.standardError.write(Data(
                    "macOS will ask for an administrator password to change Trail Microphone in /Library/Audio/Plug-Ins/HAL.\n".utf8
                ))
            }
            try await runCommand(command: command, json: json) { environment, output in
                let state = try await action(environment)
                try output.success(command: command, payload: state, json: json, human: Self.description(state))
            }
        }

        static func description(_ state: MicrophoneDriverState) -> String {
            let status = switch state.status {
            case .installed:
                "Trail Microphone: installed."
            case .missing:
                "Trail Microphone: not installed. Run trail microphone driver install."
            case .outdated:
                "Trail Microphone: outdated. Run trail microphone driver install."
            case .notLoaded:
                "Trail Microphone: installed but not loaded. Restart the Mac if it stays not loaded."
            }
            guard !state.simulatorsWithoutSound.isEmpty else { return status }
            let names = state.simulatorsWithoutSound.map { "\($0.name) (\($0.deviceID))" }.joined(separator: ", ")
            return status + "\nNo sound until restarted, since the Mac's sound restarted: \(names). "
                + "Restart each with trail devices restart <device>."
        }
    }

    /// Changing the driver restarts Core Audio, which leaves every open simulator without sound.
    struct RestartOptions: ParsableArguments {
        @Flag(name: .long, help: "Afterwards, restart the open simulators that lost sound with the change.")
        var restartSimulators = false
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "Show whether Trail Microphone is installed. Never prompts."
        )
        @OptionGroup var options: Options

        mutating func run() async throws {
            try await options.run("microphone.driver.status") { try await $0.microphoneDriver() }
        }
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "install",
            abstract: "Install or update Trail Microphone.",
            discussion: """
            Shows the macOS administrator prompt and restarts Core Audio, which interrupts sound on the Mac \
            for a moment and leaves open simulators without sound until they restart; --restart-simulators \
            restarts them afterwards. Every source on an iOS Simulator needs it.
            """
        )
        @OptionGroup var options: Options
        @OptionGroup var restart: RestartOptions

        mutating func run() async throws {
            let restartSimulators = restart.restartSimulators
            try await options.run("microphone.driver.install", changesCoreAudio: true) {
                try await $0.changeMicrophoneDriver(.install, restartSimulators)
            }
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "remove",
            abstract: "Remove Trail Microphone.",
            discussion: """
            Shows the macOS administrator prompt and restarts Core Audio, which interrupts sound on the Mac \
            for a moment and leaves open simulators without sound until they restart; --restart-simulators \
            restarts them afterwards. Requires --confirm.
            """
        )
        @OptionGroup var options: Options
        @OptionGroup var restart: RestartOptions
        @OptionGroup var confirmation: TrailConfirmationOptions

        mutating func run() async throws {
            let confirmed = confirmation.confirm
            let restartSimulators = restart.restartSimulators
            try await options.run("microphone.driver.remove", changesCoreAudio: confirmed) { environment in
                guard confirmed else {
                    throw TrailClientError(
                        code: .confirmationRequired,
                        message: "Removing Trail Microphone requires --confirm.",
                        details: [
                            .init(key: "effect", value: "remove_microphone_driver"),
                            .init(key: "summary", value: "Remove Trail Microphone from this Mac."),
                        ]
                    )
                }
                return try await environment.changeMicrophoneDriver(.remove, restartSimulators)
            }
        }
    }
}

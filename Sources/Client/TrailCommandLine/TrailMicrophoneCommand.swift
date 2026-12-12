import ArgumentParser
import Foundation
import TrailClient

struct MicrophoneCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "microphone",
        abstract: "Read or change the device's microphone input.",
        subcommands: [MicrophoneGetCommand.self, MicrophoneSetCommand.self, MicrophonePresetsCommand.self],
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
        Check supported sources with 'trail microphone get'. On iOS Simulator, host uses the Mac's default \
        input for the entire simulator. The host source requires --app to track one app. Start recording in the app \
        and review any access requests in iOS and macOS. Use off to restore the previous input if it hasn't \
        changed. This leaves the microphone available to apps.
        """
    )

    @OptionGroup var options: MicrophoneOptions

    @Argument(help: "Use host to select the Mac input or off to release it.")
    var source: String

    @Option(name: .long, help: "Bundle identifier of the installed app to observe. Required for host.")
    var app: String?

    mutating func run() async throws {
        try await options.run(command: "microphone.set", selection: .init(source: source, applicationID: app))
    }
}

private struct MicrophoneSourceOptions: ParsableArguments {
    @Argument(help: "Input source.")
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

    func selection(app: String?) -> MicrophoneSelection {
        MicrophoneSelection(
            source: source,
            applicationID: app,
            path: path,
            loop: loop ? true : nil,
            text: text,
            voice: voice,
            language: language
        )
    }
}

private func microphoneDescription(_ state: MicrophoneState) -> String {
    switch state.unsupportedReason {
    case "physicalDevice":
        return "Microphone simulation is unavailable on physical devices."
    case "androidCaptureUnavailable":
        return "Trail can't confirm that an app is recording on this Android Emulator."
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
    if state.permission == "managedBySimulator" {
        lines.append("The simulator and the app manage microphone access.")
        if state.source == "host" {
            lines.append("All apps in this simulator use the Mac's default input.")
        }
    } else {
        lines.append("Mac microphone access: \(state.permission)")
    }
    if let applicationID = state.applicationID { lines.append("App: \(applicationID)") }
    if let level = state.level { lines.append("Input level: \(level)") }
    if state.injecting {
        lines.append(state.permission == "managedBySimulator" ? "The app has an active audio input." : "Sending audio")
    } else if ["file", "speech", "host"].contains(state.source) {
        lines.append("Waiting for the app to record")
    }
    if state.source == "releasing" {
        lines.append("Use off again to restore the previous input.")
    } else if state.pending {
        lines.append("Waiting for a source")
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
        abstract: "Manage file and speech presets for an app.",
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
                    return "\(preset.id)\t\(preset.name)\t\(input.source)\t\(String(reflecting: detail))"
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
            commandName: "save", abstract: "Save file or speech settings without changing the active source."
        )
        @OptionGroup var options: Options
        @OptionGroup var input: MicrophoneSourceOptions
        @Option(name: .long, help: "Preset name.") var name: String
        @Option(name: .long, help: "ID of a preset to update.") var id: String?

        mutating func run() async throws {
            let preset = MicrophonePreset(id: id ?? "", name: name, selection: input.selection(app: options.app))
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

import ArgumentParser
import Foundation
import TrailClient

struct ClipboardCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clipboard",
        abstract: "Read or write the device clipboard.",
        subcommands: [Read.self, Write.self]
    )

    struct Read: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "read",
            abstract: "Read exact clipboard text."
        )
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            try await runCommand(command: "clipboard.read", json: json) { environment, output in
                let selected = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                )
                let result = try await environment.readClipboard(selected.deviceID)
                try output.success(
                    command: "clipboard.read",
                    payload: result,
                    json: json,
                    human: result.text
                )
            }
        }
    }

    struct Write: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "write",
            abstract: "Write exact clipboard text from an argument or standard input."
        )
        @Argument(help: "Exact text to write. Omit only when using --stdin.") var text: String?
        @Flag(name: .long, help: "Read exact UTF-8 text from standard input.") var stdin = false
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false
        @OptionGroup var confirmation: TrailConfirmationOptions

        mutating func run() async throws {
            let confirm = confirmation.confirm
            try await runCommand(command: "clipboard.write", json: json) { environment, output in
                guard (text == nil) == stdin else {
                    throw TrailClientError(
                        code: .invalidArgument,
                        message: "Provide either clipboard text or --stdin, but not both."
                    )
                }
                let value: String
                if stdin {
                    let data = try environment.readStandardInput()
                    guard let decoded = String(data: data, encoding: .utf8) else {
                        throw TrailClientError(
                            code: .invalidArgument,
                            message: "Clipboard standard input must be valid UTF-8."
                        )
                    }
                    value = decoded
                } else {
                    value = text!
                }
                try ClipboardContract.validate(text: value)
                let selected = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                )
                let result = try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
                    try await environment.writeClipboard(selected.deviceID, value)
                }
                try output.success(
                    command: "clipboard.write",
                    payload: result,
                    json: json,
                    human: "Wrote \(result.byteCount) UTF-8 bytes."
                )
            }
        }
    }
}

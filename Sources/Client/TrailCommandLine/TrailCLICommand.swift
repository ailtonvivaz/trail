import ArgumentParser
import Foundation
import TrailClient
import TrailInstallation

/// The managed `trail` command in the user's terminal: a link in `~/.local/bin` to this installation.
struct CLICommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cli",
        abstract: "Show, install or remove the terminal command link to this Trail.",
        discussion: """
            `install` links this installation into ~/.local/bin so a terminal finds it. It never \
            runs on its own, never edits shell profiles and never touches a file or link that \
            is not Trail's. A link whose Trail was removed is repaired the next time a Trail \
            release starts.
            """,
        subcommands: [CLIStatusCommand.self, CLIInstallCommand.self, CLIRemoveCommand.self],
        defaultSubcommand: CLIStatusCommand.self
    )
}

/// What `trail cli` reports; the same fields in the human lines and the JSON `data`.
typealias CommandLinkReport = TrailCommandLinkReport

extension TrailCommandLinkReport {
    var humanLines: [String] {
        var lines = [
            "Link:    \(location ?? "unavailable (development build; set \(TrailCommandLink.directoryEnvironmentKey))")",
            "State:   \(stateText)",
        ]
        if let target { lines.append("Target:  \(target)\(targetExists == false ? " (missing)" : "")") }
        if let targetVersion { lines.append("Version: \(targetVersion)") }
        lines.append("PATH:    \(directoryOnPath ? "the link folder is on PATH" : "the link folder is not on PATH")")
        if let pathHint { lines.append("Add to your shell profile: \(pathHint)") }
        lines.append("Finds:   \(firstOnPath ?? "no \(TrailProduct.commandName) on PATH")")
        if let message { lines.append(message) }
        return lines
    }

    private var stateText: String {
        switch state {
        case .absent: "not installed"
        case .pointsHere: "installed, points to this Trail"
        case .pointsToAnotherTrail: targetExists == false ? "points to a Trail that was removed" : "points to another Trail"
        case .notTrails: "not Trail's; left alone"
        }
    }
}

private func commandLinkError(_ error: any Error) -> any Error {
    guard let error = error as? TrailCommandLink.Error else { return error }
    return TrailClientError(code: .invalidArgument, message: error.description)
}

struct CLIStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show where the terminal command link points and whether a terminal finds it."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCommand(command: "cli.status", json: json) { environment, output in
            let report = CommandLinkReport(link: environment.commandLink)
            try output.success(command: "cli.status", payload: report, json: json, human: report.humanLines.joined(separator: "\n"))
        }
    }
}

struct CLIInstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Link this Trail into ~/.local/bin so a terminal finds it.",
        discussion: "Refuses an app that has not been moved to Applications, a Homebrew install (brew links its own) and anything that is not Trail's."
    )

    @Flag(name: .long, help: "Point the link here when it points to another Trail that still exists.")
    var replace = false
    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        let replace = replace
        try await runCommand(command: "cli.install", json: json) { environment, output in
            let link = environment.commandLink
            if TrailInstallationChannel.detect(executable: link.executable) == .homebrew {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Homebrew links \(TrailProduct.commandName) itself; run `trail cli status` to see it."
                )
            }
            do {
                try link.install(replacingAnotherTrail: replace)
            } catch {
                throw commandLinkError(error)
            }
            let report = CommandLinkReport(link: link, message: "Linked.")
            try output.success(command: "cli.install", payload: report, json: json, human: report.humanLines.joined(separator: "\n"))
        }
    }
}

struct CLIRemoveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Remove the terminal command link when it points to this Trail or is broken."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCommand(command: "cli.remove", json: json) { environment, output in
            let link = environment.commandLink
            do {
                try link.remove()
            } catch {
                throw commandLinkError(error)
            }
            let report = CommandLinkReport(link: link, message: "Removed.")
            try output.success(command: "cli.remove", payload: report, json: json, human: report.humanLines.joined(separator: "\n"))
        }
    }
}

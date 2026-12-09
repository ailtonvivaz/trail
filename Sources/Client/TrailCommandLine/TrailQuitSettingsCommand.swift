import ArgumentParser
import Foundation
import TrailClient

/// `trail quit-settings`: reads, or with options changes, what quitting does. The same document
/// as Trail Desktop's Settings › General and the MCP's `get_quit_settings`/`set_quit_settings`.
struct QuitSettingsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quit-settings",
        abstract: "Read or change what quitting Trail does.",
        discussion: """
            With no option, prints the settings. --keep-in-menu-bar on (the default) makes Quit in \
            Trail Desktop (⌘Q) close only the Desktop: Trail stays in the menu bar and the CLI and the \
            MCP keep working; off makes it quit Trail completely, like Quit Trail Completely in the \
            menu bar. --devices-on-quit says what happens to the devices Trail started when Trail \
            quits completely: ask (Trail Desktop asks), shutDown or keepRunning. Trail Desktop \
            shows every change at once.
            """
    )

    @Option(name: .long, help: "on|off: ⌘Q in Trail Desktop closes only the Desktop (on) or quits Trail completely (off).")
    var keepInMenuBar: QuitSettingsSwitch?

    @Option(name: .long, help: "ask|shutDown|keepRunning: the devices Trail started, when Trail quits completely.")
    var devicesOnQuit: TrailQuitDevicesPolicy?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let keepInMenuBar = keepInMenuBar.map { $0 == .on }
        let devicesOnQuit = devicesOnQuit
        let json = json
        let changes = keepInMenuBar != nil || devicesOnQuit != nil
        let command = changes ? "quit-settings.change" : "quit-settings.read"
        try await runCommand(command: command, json: json) { environment, printer in
            let settings = changes
                ? try await environment.changeQuitSettings(keepInMenuBar, devicesOnQuit)
                : try await environment.quitSettings()
            try printer.success(
                command: command,
                payload: settings,
                json: json,
                human: quitSettingsLines(settings).joined(separator: "\n")
            )
        }
    }
}

enum QuitSettingsSwitch: String, ExpressibleByArgument, CaseIterable {
    case on
    case off
}

extension TrailQuitDevicesPolicy: ExpressibleByArgument {}

func quitSettingsLines(_ settings: TrailQuitSettings) -> [String] {
    [
        "Keep in menu bar: \(settings.keepInMenuBar ? "on" : "off")",
        "Devices on quit: \(settings.devicesOnQuit.rawValue)",
    ]
}

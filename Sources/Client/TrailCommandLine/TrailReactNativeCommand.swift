import ArgumentParser
import Foundation
import TrailClient

struct ReactNativeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rn",
        abstract: "Inspect a React Native app's JavaScript through its Metro.",
        subcommands: [ReactNativeStatusCommand.self, ReactNativeConnectCommand.self]
    )
}

struct ReactNativeStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Whether Trail can read the app's JavaScript through Metro, and why not when it cannot.",
        discussion: """
        Only HTTP to Metro: no debugger session is opened, so it never takes a slot from the
        React Native DevTools you may have open. When connected, `trail network traffic start`
        reads the app's requests from its JavaScript instead of the proxy. `displaced`: another
        debugger took an app that allows one at a time; `trail rn connect` lets Trail read it again.
        """
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Application bundle identifier or package name.")
    var app: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "rn.status", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let status = try await environment.reactNativeStatus(selected.deviceID, app)
            try output.success(
                command: "rn.status",
                payload: status,
                json: json,
                human: reactNativeStatusDescription(status)
            )
        }
    }
}

func reactNativeStatusDescription(_ status: ReactNativeStatus) -> String {
    let app = status.applicationID
    switch status.state {
    case .connected:
        let version = status.target?.reactNativeVersion.map { "React Native \($0)" } ?? "React Native"
        return "\(app): \(version), JavaScript readable through Metro at \(status.metro ?? "?")."
            + (status.target.map { "\nTarget: \($0.id)" + ($0.deviceName.map { " (\($0))" } ?? "") } ?? "")
    case .noMetro:
        return "\(app): no Metro answered. Start it (`npx expo start` or `npx react-native start`) to read the app's JavaScript."
    case .targetNotFound:
        return "\(app): Metro at \(status.metro ?? "?") has no target for this app on this device "
            + "(release build, another app, or the app is not running)."
    case .ambiguousTarget:
        return "\(app): more than one device matches in Metro at \(status.metro ?? "?"); Trail does not guess."
    case .displaced:
        return "\(app): another debugger (React Native DevTools) took the app, which allows one at a time. "
            + "Trail waits; `trail rn connect --app \(app)` reads it again and drops the other debugger."
    }
}

struct ReactNativeConnectCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "connect",
        abstract: "Let Trail read the app's JavaScript again after another debugger took it.",
        discussion: """
        A React Native that allows one debugger at a time (`displaced` in `trail rn status`) drops
        the older session when a new one opens. Trail never takes the app back by itself; this
        does. The next read opens the session, and React Native then drops the other debugger
        (your DevTools shows it disconnected and can reconnect).
        """
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Application bundle identifier or package name.")
    var app: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "rn.connect", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let status = try await environment.reconnectReactNative(selected.deviceID, app)
            try output.success(
                command: "rn.connect",
                payload: status,
                json: json,
                human: reactNativeStatusDescription(status)
            )
        }
    }
}

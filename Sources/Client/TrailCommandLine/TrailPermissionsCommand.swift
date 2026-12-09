import ArgumentParser
import TrailClient

struct PermissionsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "permissions",
        abstract: "Inspect or change application permissions on one device.",
        subcommands: [List.self, Set.self, Reset.self]
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List declared permissions and current states."
        )

        @Option(name: .long, help: TrailCLIHelp.device)
        var device: String?

        @Option(name: .long, help: "Application bundle identifier.")
        var app: String

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            let applicationID = app
            try await runPermissionsCommand(
                command: "permissions list",
                device: device,
                app: app,
                json: json
            ) { environment, deviceID in
                try await environment.listAppPermissions(deviceID, applicationID)
            }
        }
    }

    struct Set: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Apply and confirm one application permission state."
        )

        @Option(name: .long, help: TrailCLIHelp.device)
        var device: String?

        @Option(name: .long, help: "Application bundle identifier.")
        var app: String

        @Option(name: .long, help: "Canonical permission kind.")
        var kind: String

        @Option(name: .long, help: "Canonical target status.")
        var status: String

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            let rawKind = kind
            let rawStatus = status
            let applicationID = app
            let explicitDeviceID = device
            let emitJSON = json
            try await runCommand(command: "permissions set", json: emitJSON) { environment, output in
                guard let permissionKind = PermissionKind(rawValue: rawKind) else {
                    throw invalidPermissionOption(field: "kind", value: rawKind)
                }
                guard let permissionStatus = PermissionStatus(rawValue: rawStatus) else {
                    throw invalidPermissionOption(field: "status", value: rawStatus)
                }
                let selected = try await selectDevice(
                    explicitDeviceID: explicitDeviceID,
                    environment: environment,
                    output: output
                )
                let result = try await environment.setAppPermission(
                    selected.deviceID,
                    applicationID,
                    permissionKind,
                    permissionStatus
                )
                try output.success(
                    command: "permissions set",
                    payload: result,
                    json: emitJSON,
                    human: permissionsDescription(result)
                )
            }
        }
    }

    struct Reset: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "reset",
            abstract: "Reset all application permissions to Ask."
        )

        @Option(name: .long, help: TrailCLIHelp.device)
        var device: String?

        @Option(name: .long, help: "Application bundle identifier.")
        var app: String

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            let applicationID = app
            try await runPermissionsCommand(
                command: "permissions reset",
                device: device,
                app: app,
                json: json
            ) { environment, deviceID in
                try await environment.resetAppPermissions(deviceID, applicationID)
            }
        }
    }
}

private func runPermissionsCommand(
    command: String,
    device: String?,
    app: String,
    json: Bool,
    operation: @escaping @Sendable (
        TrailCommandEnvironment,
        String
    ) async throws -> AppPermissionsResult
) async throws {
    try await runCommand(command: command, json: json) { environment, output in
        let selected = try await selectDevice(
            explicitDeviceID: device,
            environment: environment,
            output: output
        )
        let result = try await operation(environment, selected.deviceID)
        try output.success(
            command: command,
            payload: result,
            json: json,
            human: permissionsDescription(result)
        )
    }
}

private func permissionsDescription(_ result: AppPermissionsResult) -> String {
    let human = result.permissions.map { permission in
        let settable = permission.settableStatuses.map(\.rawValue).joined(separator: ",")
        let suffix = permission.note.map { " note=\($0)" } ?? ""
        return "\(permission.kind.rawValue)\t\(permission.status.rawValue)\tsettable=\(settable)\(suffix)"
    }.joined(separator: "\n")
    return human.isEmpty ? "No application permissions declared." : human
}

private func invalidPermissionOption(field: String, value: String) -> TrailClientError {
    TrailClientError(
        code: .invalidArgument,
        message: "The permission option is not supported.",
        details: [
            .init(key: "field", value: field),
            .init(key: "value", value: value),
        ]
    )
}

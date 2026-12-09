import ArgumentParser
import TrailClient

struct AppDataCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "app-data",
        abstract: "Inspect bounded, read-only application data.",
        subcommands: [AppDataSourcesCommand.self, AppDataReadCommand.self, AppDataTableCommand.self]
    )
}

struct AppDataSourcesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sources")

    @Option(name: .long, help: TrailCLIHelp.device) var device: String?
    @Option(name: .long, help: "Application bundle identifier.") var app: String
    @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

    mutating func run() async throws {
        try await runCommand(command: "app-data.sources", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device, environment: environment, output: output
            )
            let result = try await environment.listAppDataSources(selected.deviceID, app)
            let human = result.sources.isEmpty ? "No App Data sources." : result.sources.map {
                "\($0.kind.rawValue)\t\($0.sourceID)\t\($0.name)"
            }.joined(separator: "\n")
            try output.success(command: "app-data.sources", payload: result, json: json, human: human)
        }
    }
}

struct AppDataReadCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "read")

    @Option(name: .long, help: TrailCLIHelp.device) var device: String?
    @Option(name: .long, help: "Application bundle identifier.") var app: String
    @Option(name: .long, help: "Source ID returned by app-data sources.") var source: String
    @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

    mutating func run() async throws {
        try await runCommand(command: "app-data.read", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device, environment: environment, output: output
            )
            let result = try await environment.readAppDataContent(selected.deviceID, app, source)
            try output.success(
                command: "app-data.read", payload: result, json: json, human: describe(result)
            )
        }
    }
}

struct AppDataTableCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "table")

    @Option(name: .long, help: TrailCLIHelp.device) var device: String?
    @Option(name: .long, help: "Application bundle identifier.") var app: String
    @Option(name: .long, help: "SQLite source ID returned by app-data sources.") var source: String
    @Option(name: .long, help: "Exact SQLite table name.") var table: String
    @Option(name: .long, help: "Zero-based row offset.") var offset = 0
    @Option(name: .long, help: "Rows to return (1...500).") var limit = AppDataClientLimits.defaultPageLimit
    @Flag(name: .long, help: "Allow reading SQLite internal tables.") var includeInternal = false
    @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

    mutating func run() async throws {
        try await runCommand(command: "app-data.table", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device, environment: environment, output: output
            )
            let result = try await environment.readAppDataTable(
                selected.deviceID, app, source, table, offset, limit, includeInternal
            )
            try output.success(
                command: "app-data.table", payload: result, json: json, human: describe(result)
            )
        }
    }
}

private func describe(_ result: AppDataContentResult) -> String {
    switch result.kind {
    case .keyValue:
        return result.groups.flatMap { group in
            group.entries.map { "\(group.name)\t\($0.key)\t\($0.value)" }
        }.joined(separator: "\n")
    case .tables:
        return result.tables.map {
            "\($0.name)\trows=\($0.rowCount)\tinternal=\($0.isInternal)"
        }.joined(separator: "\n")
    }
}

private func describe(_ result: AppDataTableResult) -> String {
    ([result.columns.joined(separator: "\t")] + result.rows.map { $0.joined(separator: "\t") })
        .joined(separator: "\n")
}

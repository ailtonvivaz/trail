import ArgumentParser
import Foundation
import TrailClient

struct ApplicationCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "app",
        abstract: "Inspect and control applications through the Runtime Session.",
        subcommands: [
            ApplicationListCommand.self,
            ApplicationContextCommand.self,
            ApplicationSelectCommand.self,
            ApplicationInstallCommand.self,
            ApplicationUninstallCommand.self,
            ApplicationLaunchCommand.self,
            ApplicationActivateCommand.self,
            ApplicationTerminateCommand.self,
            ApplicationResetCommand.self,
            ApplicationClearDataCommand.self,
            ApplicationInfoCommand.self,
            ApplicationExportCommand.self,
            ApplicationOpenDataCommand.self,
            ApplicationOpenURLCommand.self,
            ApplicationLinksCommand.self,
            ApplicationIconCommand.self,
        ]
    )
}

struct ApplicationDeviceOptions: ParsableArguments {
    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false
}

struct ApplicationListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list")
    @Flag(name: .long, help: "Also read each user app's details (one read per app; no data sizes).")
    var details = false
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let details = self.details
        try await runCommand(command: "app.list", json: options.json) { environment, output in
            let deviceID = try await selectedDevice(options.device, environment: environment, output: output)
            let result = try await environment.applications.list(deviceID)
            if details {
                // One app that cannot be read (uninstalled meanwhile) never hides the others.
                var entries: [ApplicationListDetailsEntry] = []
                for application in result.applications where !application.isSystem {
                    do {
                        let read = try await environment.applications.details(deviceID, application.applicationID, false)
                        entries.append(.init(applicationID: application.applicationID, details: read, error: nil))
                    } catch {
                        entries.append(.init(
                            applicationID: application.applicationID,
                            details: nil,
                            error: (error as? TrailClientError)?.message ?? String(describing: error)
                        ))
                    }
                }
                let human = entries.isEmpty
                    ? "No user applications installed."
                    : entries.map { entry in
                        entry.details.map(applicationDetailsText) ?? "\(entry.applicationID)\tunreadable: \(entry.error ?? "")"
                    }.joined(separator: "\n\n")
                try output.success(command: "app.list", payload: entries, json: options.json, human: human)
                return
            }
            let human = result.applications.isEmpty ? "No applications installed." : result.applications.map {
                let selected = $0.applicationID == result.selectedApplicationID ? "*" : " "
                let kind = $0.isSystem ? "system" : "user"
                // Version as people read it: `1.0 (1)`, the build in parentheses.
                let version = [$0.version, $0.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
                let versionColumn = version.isEmpty ? "" : "\t\(version)"
                return "\(selected)\t\($0.applicationID)\t\(kind)\t\($0.name)\(versionColumn)"
            }.joined(separator: "\n")
            // The text is already one line per app; the brief drops the bundle path from the JSON.
            try output.result(
                command: "app.list",
                json: options.json,
                brief: ApplicationListBrief(result),
                human: human
            )
        }
    }
}

/// What is on screen: the focused application, every application on screen (more than one on a
/// split screen) and the selected application's presence.
struct ApplicationContextCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "context",
        abstract: "Show the focused application, every application on screen, and the selected one's presence."
    )
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        try await runCommand(command: "app.context", json: options.json) { environment, output in
            let deviceID = try await selectedDevice(options.device, environment: environment, output: output)
            let result = try await environment.applications.context(deviceID)
            try output.result(
                command: "app.context",
                json: options.json,
                brief: ApplicationFrontBrief(result),
                human: applicationContextText(result)
            )
        }
    }
}

func applicationContextText(_ context: ApplicationContextSnapshot) -> String {
    var lines: [String] = []
    switch context.surface {
    case .application: lines.append("Focused:\t\(context.surfaceApplicationID ?? "unknown")")
    case .home: lines.append("Focused:\tHome Screen")
    case .systemUI: lines.append("Focused:\tsystem UI")
    case .unknown: lines.append("Focused:\tunknown")
    }
    let visible = context.visibleApplicationIDs ?? context.surfaceApplicationID.map { [$0] } ?? []
    if !visible.isEmpty {
        lines.append("On screen:\t\(visible.joined(separator: ", "))")
    }
    if let selected = context.selectedApplicationID {
        let presence = context.applicationPresence?.presence.rawValue ?? "unknown"
        lines.append("Selected:\t\(selected) (\(presence))")
    }
    lines.append("Device:\t\(context.deviceID)")
    return lines.joined(separator: "\n")
}

struct ApplicationSelectCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "select")
    @Argument(help: "Application identifier.") var applicationID: String
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        try await applicationReceiptCommand("app.select", options: options) { environment, deviceID in
            try await environment.applications.select(deviceID, applicationID)
        }
    }
}

struct ApplicationInstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install")
    @Argument(help: "Path to a local application artifact (.app or .ipa for iOS, .apk for Android).") var path: String
    @Flag(name: .long, help: "Launch the installed application right after installing it.") var launch = false
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let path = self.path
        guard launch else {
            try await applicationReceiptCommand("app.install", options: options) { environment, deviceID in
                try await environment.applications.install(deviceID, Self.artifactURL(path, environment))
            }
            return
        }
        let options = self.options
        try await runCommand(command: "app.install", json: options.json) { environment, output in
            let deviceID = try await selectedDevice(options.device, environment: environment, output: output)
            let result = try await ApplicationInstallLaunch.perform(
                install: { try await environment.applications.install(deviceID, Self.artifactURL(path, environment)) },
                launch: { applicationID in
                    try await environment.applications.launch(deviceID, applicationID, ApplicationLaunchOptions())
                }
            )
            // The install has no brief of its own: a launch that came back means it completed,
            // and the launch names the application (same as MCP).
            try output.result(
                command: "app.install",
                json: options.json,
                brief: ApplicationBrief(result.launch),
                human: applicationBriefDescription(ApplicationBrief(result.launch))
            )
        }
    }

    private static func artifactURL(_ path: String, _ environment: TrailCommandEnvironment) -> URL {
        URL(fileURLWithPath: path, relativeTo: environment.currentDirectory).standardizedFileURL
    }
}

struct ApplicationUninstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall")
    @Argument(help: "Application identifier.") var applicationID: String
    @OptionGroup var options: ApplicationDeviceOptions
    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        let confirm = confirmation.confirm
        try await applicationReceiptCommand("app.uninstall", options: options) { environment, deviceID in
            try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
                try await environment.applications.uninstall(deviceID, applicationID)
            }
        }
    }
}

struct ApplicationLaunchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "launch")
    @Argument(help: "Application identifier. Omit to use the selected application.") var applicationID: String?
    @Flag(name: .long, help: "Terminate the app before launching it.") var relaunch = false
    @Option(
        name: .customLong("arg"),
        parsing: .unconditionalSingleValue,
        help: "Argument passed to the app. Repeat as needed."
    )
    var arguments: [String] = []
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        let launchOptions = ApplicationLaunchOptions(
            relaunch: relaunch,
            arguments: arguments
        )
        try await applicationReceiptCommand("app.launch", options: options) { environment, deviceID in
            try await environment.applications.launch(
                deviceID,
                applicationID,
                launchOptions
            )
        }
    }
}

struct ApplicationActivateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "activate")
    @Argument(help: "Application identifier. Omit to use the selected application.") var applicationID: String?
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        try await applicationReceiptCommand("app.activate", options: options) { environment, deviceID in
            try await environment.applications.activate(deviceID, applicationID)
        }
    }
}

struct ApplicationTerminateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "terminate")
    @Argument(help: "Application identifier. Omit to use the selected application.") var applicationID: String?
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        try await applicationReceiptCommand("app.terminate", options: options) { environment, deviceID in
            try await environment.applications.terminate(deviceID, applicationID)
        }
    }
}

struct ApplicationResetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reset")
    @Argument(help: "Application identifier. Omit to use the selected application.") var applicationID: String?
    @OptionGroup var options: ApplicationDeviceOptions
    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        let confirm = confirmation.confirm
        try await applicationReceiptCommand("app.reset", options: options) { environment, deviceID in
            try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
                try await environment.applications.reset(deviceID, applicationID)
            }
        }
    }
}

struct ApplicationOpenURLCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "open-url")
    @Argument(help: "Absolute URL to open on the device.") var value: String
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        guard let url = URL(string: value), url.scheme?.isEmpty == false else {
            throw ValidationError("URL must be absolute and include a scheme.")
        }
        try await applicationReceiptCommand("app.open-url", options: options) { environment, deviceID in
            try await environment.applications.openURL(deviceID, url)
        }
    }
}

/// The icon the device shows for an application.
struct ApplicationIconCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "icon",
        abstract: "Read an application's icon; with --output, save the image."
    )
    @Argument(help: "Application identifier.") var applicationID: String
    @Option(name: .long, help: "Write the icon image to this file.") var output: String?
    @Flag(name: .long, help: "Replace an existing output file.") var force = false
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        let destination = self.output
        let force = self.force
        let json = options.json
        try await runCommand(command: "app.icon", json: json) { environment, output in
            let deviceID = try await selectedDevice(options.device, environment: environment, output: output)
            let result = try await environment.applications.icon(deviceID, applicationID)
            let summary = ApplicationIconSummary(result.descriptor)
            var path: String?
            if let destination {
                guard let data = result.data else {
                    throw TrailClientError(
                        code: .capabilityUnavailable,
                        message: "\(applicationID) has no icon image.",
                        details: [
                            .init(key: "reason", value: summary.unavailableReason?.rawValue ?? "unknown")
                        ]
                    )
                }
                let url = URL(fileURLWithPath: destination, relativeTo: environment.currentDirectory)
                    .standardizedFileURL
                try environment.writeFile(data, url, force)
                path = url.path
            }
            let human: String =
                if let path {
                    "Wrote the icon of \(applicationID) (\(summary.byteCount) bytes) to \(path)."
                } else if summary.available {
                    "\(applicationID) has a \(summary.mediaType ?? "image") icon of \(summary.byteCount) bytes."
                } else {
                    "\(applicationID) has no icon: \(summary.unavailableReason?.rawValue ?? "unknown")."
                }
            try output.success(
                command: "app.icon",
                payload: ApplicationIconOutput(icon: summary, path: path),
                json: json,
                human: human
            )
        }
    }
}

private struct ApplicationIconOutput: Encodable {
    let icon: ApplicationIconSummary
    let path: String?
}

/// Deep links saved per application, shared by every device.
struct ApplicationLinksCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "links",
        abstract: "List, save, or delete the deep links saved for an application.",
        subcommands: [List.self, Save.self, Delete.self]
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list")
        @Argument(help: "Application identifier.") var applicationID: String
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            let applicationID = self.applicationID
            try await runCommand(command: "app.links.list", json: json) { environment, output in
                let links = try await environment.applications.savedDeepLinks(applicationID)
                try output.success(
                    command: "app.links.list",
                    payload: links,
                    json: json,
                    human: savedDeepLinksText(links)
                )
            }
        }
    }

    struct Save: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "save")
        @Argument(help: "Application identifier.") var applicationID: String
        @Option(name: .long, help: "Link name.") var name: String
        @Option(name: .long, help: "Absolute URL, including its scheme.") var url: String
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            guard let url = URL(string: self.url), url.scheme?.isEmpty == false else {
                throw ValidationError("--url must be absolute and include a scheme.")
            }
            let applicationID = self.applicationID
            let name = self.name
            try await runCommand(command: "app.links.save", json: json) { environment, output in
                let links = try await environment.applications.saveDeepLink(applicationID, name, url)
                try output.success(
                    command: "app.links.save",
                    payload: links,
                    json: json,
                    human: "Saved \(name).\n" + savedDeepLinksText(links)
                )
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "delete")
        @Argument(help: "Application identifier.") var applicationID: String
        @Argument(help: "Link ID, as listed.") var linkID: String
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            let applicationID = self.applicationID
            let linkID = self.linkID
            try await runCommand(command: "app.links.delete", json: json) { environment, output in
                let deletion = try await environment.applications.deleteDeepLink(applicationID, linkID)
                try output.success(
                    command: "app.links.delete",
                    payload: deletion,
                    json: json,
                    human: deletion.deleted ? "Deleted \(linkID)." : "No link \(linkID) was saved."
                )
            }
        }
    }
}

private func savedDeepLinksText(_ links: SavedDeepLinkCollection) -> String {
    links.links.isEmpty
        ? "No deep links saved for \(links.applicationID)."
        : links.links.map { "\($0.id)\t\($0.name)\t\($0.url.absoluteString)" }
            .joined(separator: "\n")
}

private func applicationReceiptCommand(
    _ command: String,
    options: ApplicationDeviceOptions,
    operation: @escaping @Sendable (
        TrailCommandEnvironment,
        String
    ) async throws -> ApplicationOperationReceipt
) async throws {
    try await runCommand(command: command, json: options.json) { environment, output in
        let deviceID = try await selectedDevice(options.device, environment: environment, output: output)
        let receipt = try await operation(environment, deviceID)
        try output.result(
            command: command,
            json: options.json,
            brief: ApplicationBrief(receipt),
            human: applicationBriefDescription(ApplicationBrief(receipt))
        )
    }
}


/// `launch completed com.x`: the operation and the application it named. A
/// receipt that came back means it completed.
private func applicationBriefDescription(_ brief: ApplicationBrief) -> String {
    [brief.operation.rawValue, "completed", brief.app].compactMap { $0 }.joined(separator: " ")
}

private func selectedDevice(
    _ explicitDeviceID: String?,
    environment: TrailCommandEnvironment,
    output: TrailCommandOutput
) async throws -> String {
    let selected = try await selectDevice(
        explicitDeviceID: explicitDeviceID,
        environment: environment,
        output: output
    )
    return selected.deviceID
}

struct ApplicationClearDataCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear-data",
        abstract: "Quit the application and erase its data; it stays installed and closed."
    )
    @Argument(help: "Application identifier. Omit to use the selected application.") var applicationID: String?
    @OptionGroup var options: ApplicationDeviceOptions
    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        let confirm = confirmation.confirm
        try await applicationReceiptCommand("app.clear-data", options: options) { environment, deviceID in
            try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
                try await environment.applications.clearData(deviceID, applicationID)
            }
        }
    }
}

struct ApplicationInfoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "info",
        abstract: "Show an installed application's details: dates, technology, minimum OS, sizes."
    )
    @Argument(help: "Application identifier. Omit to use the selected application.") var applicationID: String?
    @Flag(name: .long, help: "Also measure the application's data (walks every file).") var dataSize = false
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        let dataSize = self.dataSize
        try await runCommand(command: "app.info", json: options.json) { environment, output in
            let deviceID = try await selectedDevice(options.device, environment: environment, output: output)
            let result = try await environment.applications.details(deviceID, applicationID, dataSize)
            try output.result(
                command: "app.info",
                json: options.json,
                brief: ApplicationInfoBrief(result),
                human: applicationDetailsText(result)
            )
        }
    }
}

struct ApplicationExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Copy the installed application to a folder on this Mac (.app on iOS, APKs on Android)."
    )
    @Argument(help: "Application identifier.") var applicationID: String
    @Argument(help: "Destination folder on this Mac; created when missing.") var destination: String
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        let destination = URL(
            fileURLWithPath: (destination as NSString).expandingTildeInPath,
            relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        ).standardizedFileURL
        try await runCommand(command: "app.export", json: options.json) { environment, output in
            let deviceID = try await selectedDevice(options.device, environment: environment, output: output)
            let result = try await environment.applications.export(deviceID, applicationID, destination)
            try output.success(
                command: "app.export",
                payload: result,
                json: options.json,
                human: result.files.joined(separator: "\n")
            )
        }
    }
}

/// Opens the app's data folder in Finder, as the Desktop does. Only an iOS Simulator app keeps
/// its data on this Mac.
struct ApplicationOpenDataCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "open-data",
        abstract: "Open the application's data folder in Finder (iOS Simulator)."
    )
    @Argument(help: "Application identifier. Omit to use the selected application.") var applicationID: String?
    @OptionGroup var options: ApplicationDeviceOptions

    mutating func run() async throws {
        let applicationID = self.applicationID
        try await runCommand(command: "app.open_data", json: options.json) { environment, output in
            let deviceID = try await selectedDevice(options.device, environment: environment, output: output)
            let result = try await environment.applications.details(deviceID, applicationID, false)
            guard let path = result.dataContainerPath else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "This application's data is not on this Mac; only iOS Simulator apps keep it here."
                )
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = [path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Finder could not open the data folder at \(path)."
                )
            }
            try output.success(command: "app.open_data", payload: result, json: options.json, human: path)
        }
    }
}

func applicationDetailsText(_ details: ApplicationDetails) -> String {
    let application = details.application
    var lines = ["\(application.name)\t\(application.applicationID)"]
    let version = [application.version, application.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
    if !version.isEmpty { lines.append("Version:\t\(version)") }
    if let installedAt = details.installedAt { lines.append("Installed:\t\(installedAt.formatted(date: .abbreviated, time: .shortened))") }
    if let updatedAt = details.updatedAt { lines.append("Updated:\t\(updatedAt.formatted(date: .abbreviated, time: .shortened))") }
    if let minimum = details.minimumOSVersion { lines.append("Minimum OS:\t\(minimum)") }
    if let target = details.targetSDKVersion { lines.append("Target SDK:\t\(target)") }
    if let compile = details.compileSDKVersion { lines.append("Compile SDK:\t\(compile)") }
    if let xcode = details.xcodeVersion {
        lines.append("Xcode:\t\(xcode)\(details.xcodeBuild.map { " (\($0))" } ?? "")")
    }
    if let buildType = details.buildType { lines.append("Build type:\t\(buildType.rawValue.capitalized)") }
    if !details.urlSchemes.isEmpty { lines.append("URL schemes:\t\(details.urlSchemes.joined(separator: ", "))") }
    if !details.linkDomains.isEmpty { lines.append("Link domains:\t\(details.linkDomains.joined(separator: ", "))") }
    if let size = details.bundleSizeBytes { lines.append("App size:\t\(size.formatted(.byteCount(style: .file)))") }
    if let size = details.dataSizeBytes { lines.append("Data size:\t\(size.formatted(.byteCount(style: .file)))") }
    if let path = details.dataContainerPath { lines.append("Data folder:\t\(path)") }
    return lines.joined(separator: "\n")
}

/// One app of `trail app list --details`: its details, or why they could not be read.
struct ApplicationListDetailsEntry: Codable, Sendable {
    let applicationID: String
    let details: ApplicationDetails?
    let error: String?
}

import Foundation
import TrailLogging
import TrailRuntime

/// One small command-line tool that runs inside a booted Simulator (`simctl spawn`), built on the
/// host from a source bundled with Trail and kept in the data directory.
///
/// A guest tool reaches what the host cannot: process-local settings (accessibility) and system
/// services that answer only a guest client (BulletinBoard). In a Simulator a guest process gets
/// its entitlements from its `__TEXT,__entitlements` section, so a tool that needs one embeds it
/// at link time.
public struct IOSSimulatorGuestHelperRecipe: Sendable, Equatable {
    /// The executable's name; its bundled source is `<name>.m`.
    public let name: String
    /// The bundled source, resolved by the module that ships it (`Bundle.module`); `nil` when the
    /// bundle lost it, which fails the build with a clear error.
    public let source: URL?
    /// Cache directory suffix; bump it when the source or the recipe changes.
    public let version: String
    public let frameworks: [String]
    /// Entitlement keys set to true in the tool's `__TEXT,__entitlements` section.
    public let entitlements: [String]
    public let deploymentTarget: String

    public init(
        name: String,
        source: URL?,
        version: String,
        frameworks: [String],
        entitlements: [String] = [],
        deploymentTarget: String = "15.0"
    ) {
        self.name = name
        self.source = source
        self.version = version
        self.frameworks = frameworks
        self.entitlements = entitlements
        self.deploymentTarget = deploymentTarget
    }

    /// The `__TEXT,__entitlements` payload, an XML property list.
    var entitlementsPropertyList: String {
        let keys = entitlements.map { "<key>\($0)</key><true/>" }.joined()
        return #"<?xml version="1.0" encoding="UTF-8"?>"#
            + #"<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">"#
            + #"<plist version="1.0"><dict>\#(keys)</dict></plist>"#
    }
}

/// What one guest tool run answered.
public struct IOSSimulatorGuestHelperResult: Sendable, Equatable {
    public let exitCode: Int32?
    public let standardOutput: String
    public let standardError: String

    public var succeeded: Bool { exitCode == 0 }

    public init(exitCode: Int32?, standardOutput: String, standardError: String) {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

/// Builds a guest tool once (per recipe, per data directory) and runs it in a Simulator.
public actor IOSSimulatorGuestHelper {
    let recipe: IOSSimulatorGuestHelperRecipe
    private let configuration: IOSSimulatorConfiguration
    private let commandExecutor: any SimulatorCommandExecuting
    private let runTimeoutNanoseconds: UInt64
    private var helperPath: String?
    private var buildTask: Task<String, any Error>?
    private static let logger = TrailLogger(.ios, "guest-helper")

    public init(
        recipe: IOSSimulatorGuestHelperRecipe,
        configuration: IOSSimulatorConfiguration,
        commandExecutor: any SimulatorCommandExecuting,
        runTimeoutNanoseconds: UInt64 = 10_000_000_000
    ) {
        self.recipe = recipe
        self.configuration = configuration
        self.commandExecutor = commandExecutor
        self.runTimeoutNanoseconds = runTimeoutNanoseconds
    }

    /// Runs the tool in the Simulator; a non-zero exit is returned, not thrown, so each caller
    /// says what that exit means for its domain.
    public func run(deviceUDID: String, arguments: [String]) async throws -> IOSSimulatorGuestHelperResult {
        let helper = try await ensureBuilt()
        let result = try await commandExecutor.run(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: ["simctl", "spawn", deviceUDID, helper] + arguments,
                outputLimitBytes: 1_024 * 1_024
            ),
            timeoutNanoseconds: runTimeoutNanoseconds
        )
        let exitCode: Int32? = if case let .exited(code) = result.termination { code } else { nil }
        return IOSSimulatorGuestHelperResult(
            exitCode: exitCode,
            standardOutput: result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines),
            standardError: result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// The built executable's path in the data directory, building it on first use.
    public func ensureBuilt() async throws -> String {
        if let helperPath, FileManager.default.isExecutableFile(atPath: helperPath) {
            return helperPath
        }
        if let buildTask { return try await buildTask.value }
        let task = Task { try await build() }
        buildTask = task
        defer { buildTask = nil }
        let path = try await task.value
        helperPath = path
        return path
    }

    private func build() async throws -> String {
        let directory = configuration.dataDirectory
            .appendingPathComponent("helpers", isDirectory: true)
            .appendingPathComponent("\(recipe.name)-\(recipe.version)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent(recipe.name)
        if FileManager.default.isExecutableFile(atPath: output.path) {
            return output.path
        }
        guard let source = recipe.source, FileManager.default.fileExists(atPath: source.path) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The bundled iOS Simulator helper source \(recipe.name).m is missing."
            )
        }
        let token = UUID().uuidString
        let staging = directory.appendingPathComponent(".\(recipe.name)-\(token)")
        let entitlements = directory.appendingPathComponent(".\(recipe.name)-\(token).entitlements")
        defer {
            for leftover in [staging, entitlements]
                where FileManager.default.fileExists(atPath: leftover.path)
            {
                do {
                    try FileManager.default.removeItem(at: leftover)
                } catch {
                    Self.logger.debug(
                        "Guest helper staging cleanup failed path=\(leftover.path, privacy: .private) cause=\(error: error)"
                    )
                }
            }
        }

        let sdk = try await successfulOutput(
            executable: configuration.xcrunPath,
            arguments: ["--sdk", "iphonesimulator", "--show-sdk-path"]
        )
        let clang = try await successfulOutput(
            executable: configuration.xcrunPath,
            arguments: ["--sdk", "iphonesimulator", "--find", "clang"]
        )
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        var arguments = [
            "-isysroot", sdk,
            "-arch", architecture,
            "-target", "\(architecture)-apple-ios\(recipe.deploymentTarget)-simulator",
        ]
        if source.pathExtension == "m" { arguments.append("-fobjc-arc") }
        arguments += recipe.frameworks.flatMap { ["-framework", $0] }
        if !recipe.entitlements.isEmpty {
            try Data(recipe.entitlementsPropertyList.utf8).write(to: entitlements, options: .atomic)
            arguments += [
                "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__entitlements",
                "-Xlinker", entitlements.path,
            ]
        }
        arguments += ["-o", staging.path, source.path]
        _ = try await successfulOutput(executable: clang, arguments: arguments)
        _ = try await successfulOutput(
            executable: "/usr/bin/codesign",
            arguments: ["-s", "-", "-f", staging.path]
        )
        guard FileManager.default.isExecutableFile(atPath: staging.path) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator helper \(recipe.name) build produced no executable."
            )
        }
        do {
            try FileManager.default.moveItem(at: staging, to: output)
        } catch {
            // Another daemon published the same build first; theirs is as good as ours.
            guard FileManager.default.isExecutableFile(atPath: output.path) else { throw error }
            Self.logger.debug(
                "Guest helper \(self.recipe.name, privacy: .private) was published concurrently; cause=\(error: error)"
            )
        }
        return output.path
    }

    private func successfulOutput(executable: String, arguments: [String]) async throws -> String {
        let result = try await commandExecutor.run(
            SimulatorCommand(
                executable: executable,
                arguments: arguments,
                outputLimitBytes: 4 * 1_024 * 1_024
            ),
            timeoutNanoseconds: 30_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator helper \(recipe.name) could not be built.",
                details: [.init(key: "cause", value: result.standardError)]
            )
        }
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

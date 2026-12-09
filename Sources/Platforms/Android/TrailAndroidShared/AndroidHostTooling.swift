import Foundation
import Subprocess
import TrailRuntime

public enum AndroidHostPlatform: Sendable, Hashable {
    case posix
    case windows

    public static var current: Self {
        #if os(Windows)
        .windows
        #else
        .posix
        #endif
    }

    fileprivate var executableSuffix: String {
        switch self {
        case .posix: ""
        case .windows: ".exe"
        }
    }

    fileprivate var pathListSeparator: Character {
        switch self {
        case .posix: ":"
        case .windows: ";"
        }
    }

    fileprivate var directorySeparator: Character {
        switch self {
        case .posix: "/"
        case .windows: "\\"
        }
    }
}

public struct AndroidHostEnvironment: Sendable, Hashable {
    public let variables: [String: String]
    public let platform: AndroidHostPlatform
    /// Package managers' bin folders searched for adb after the PATH (macOS/Linux only).
    public let packageManagerDirectories: [String]

    public static let defaultPackageManagerDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

    public init(
        variables: [String: String],
        platform: AndroidHostPlatform = .current,
        packageManagerDirectories: [String] = AndroidHostEnvironment.defaultPackageManagerDirectories
    ) {
        self.variables = variables
        self.platform = platform
        self.packageManagerDirectories = packageManagerDirectories
    }

    public static var process: Self {
        Self(variables: ProcessInfo.processInfo.environment)
    }

    /// Android Studio's default SDK roots for this host: macOS `~/Library/Android/sdk`, Linux
    /// `~/Android/Sdk` (both POSIX, tried in that order), Windows `%LOCALAPPDATA%\Android\Sdk`.
    var knownSDKRoots: [String] {
        switch platform {
        case .posix:
            guard let home = value(for: "HOME"), !home.isEmpty else { return [] }
            let base = home.hasSuffix("/") ? String(home.dropLast()) : home
            return [base + "/Library/Android/sdk", base + "/Android/Sdk"]
        case .windows:
            guard let local = value(for: "LOCALAPPDATA"), !local.isEmpty else { return [] }
            let base = local.hasSuffix("\\") ? String(local.dropLast()) : local
            return [base + "\\Android\\Sdk"]
        }
    }

    fileprivate func value(for name: String) -> String? {
        if let value = variables[name] {
            return value
        }
        guard platform == .windows else {
            return nil
        }
        return variables.first { key, _ in
            key.caseInsensitiveCompare(name) == .orderedSame
        }?.value
    }
}

public struct AndroidHostToolOverrides: Sendable, Hashable {
    public let adbPath: String?
    public let emulatorPath: String?

    public init(
        adbPath: String? = nil,
        emulatorPath: String? = nil
    ) {
        self.adbPath = adbPath
        self.emulatorPath = emulatorPath
    }
}

public enum AndroidHostTool: String, Sendable, Hashable, CaseIterable {
    case adb
    case emulator

    fileprivate func executableName(for platform: AndroidHostPlatform) -> String {
        rawValue + platform.executableSuffix
    }

    fileprivate var sdkDirectory: String {
        switch self {
        case .adb: "platform-tools"
        case .emulator: "emulator"
        }
    }
}

public enum AndroidHostToolSource: Sendable, Hashable {
    case explicitOverride
    case androidHome
    case androidSDKRoot
    case path(index: Int)
    /// A package manager's bin folder (`/opt/homebrew/bin`, `/usr/local/bin`) when the PATH did not list it:
    /// an app opened from the Dock inherits launchd's minimal PATH, so this is how it sees Homebrew's adb.
    case packageManager(index: Int)
    /// Android Studio's default SDK location, tried last. An app opened from the Dock inherits
    /// launchd's environment (no ANDROID_HOME, minimal PATH), so this is how it finds the SDK.
    case knownLocation
}

public struct AndroidHostToolSearchAttempt: Sendable, Hashable {
    public let path: String
    public let source: AndroidHostToolSource

    public init(path: String, source: AndroidHostToolSource) {
        self.path = path
        self.source = source
    }
}

public struct AndroidResolvedHostTool: Sendable, Hashable {
    public let tool: AndroidHostTool
    public let executablePath: String
    public let source: AndroidHostToolSource
    public let searchAttempts: [AndroidHostToolSearchAttempt]

    public init(
        tool: AndroidHostTool,
        executablePath: String,
        source: AndroidHostToolSource,
        searchAttempts: [AndroidHostToolSearchAttempt]
    ) {
        self.tool = tool
        self.executablePath = executablePath
        self.source = source
        self.searchAttempts = searchAttempts
    }
}

public struct AndroidHostToolResolution: Sendable, Hashable {
    public let adb: AndroidResolvedHostTool
    public let emulator: AndroidResolvedHostTool

    public init(adb: AndroidResolvedHostTool, emulator: AndroidResolvedHostTool) {
        self.adb = adb
        self.emulator = emulator
    }
}

public struct AndroidHostToolResolutionDiagnostic: Sendable, Hashable {
    public let code: String
    public let tool: AndroidHostTool
    public let message: String
    public let searchAttempts: [AndroidHostToolSearchAttempt]

    public init(
        code: String,
        tool: AndroidHostTool,
        message: String,
        searchAttempts: [AndroidHostToolSearchAttempt]
    ) {
        self.code = code
        self.tool = tool
        self.message = message
        self.searchAttempts = searchAttempts
    }
}

public enum AndroidHostToolResolutionError: Error, Sendable, Hashable {
    case explicitOverrideUnavailable(AndroidHostToolResolutionDiagnostic)
    case toolNotFound(AndroidHostToolResolutionDiagnostic)

    public var diagnostic: AndroidHostToolResolutionDiagnostic {
        switch self {
        case let .explicitOverrideUnavailable(diagnostic): diagnostic
        case let .toolNotFound(diagnostic): diagnostic
        }
    }

    /// Evidence that no Android SDK exists on the host (optional platform), as opposed to an SDK
    /// that is configured but broken: no explicit override, adb or the emulator was not found
    /// through any search location, and neither ANDROID_HOME, ANDROID_SDK_ROOT nor a known SDK
    /// location names an existing directory. adb alone on the PATH (Homebrew's `android-platform-tools`, for
    /// physical devices) is no emulator SDK; a missing emulator inside an existing SDK root is a
    /// partial (broken) SDK.
    public func indicatesAbsentSDK(
        environment: AndroidHostEnvironment,
        directoryExists: (String) -> Bool = { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
    ) -> Bool {
        guard case let .toolNotFound(diagnostic) = self else {
            return false
        }
        let configuredRoots = ["ANDROID_HOME", "ANDROID_SDK_ROOT"].compactMap { name in
            environment.value(for: name).flatMap { $0.isEmpty ? nil : $0 }
        }
        return (configuredRoots + environment.knownSDKRoots).allSatisfy { !directoryExists($0) }
    }
}

extension AndroidHostToolResolutionError: CustomStringConvertible {
    public var description: String {
        let attemptedPaths = diagnostic.searchAttempts.map(\.path).joined(separator: ", ")
        return "\(diagnostic.message) Searched: \(attemptedPaths)"
    }
}

public protocol AndroidHostToolFileSystem: Sendable {
    func isExecutableFile(
        atPath path: String,
        platform: AndroidHostPlatform
    ) -> Bool

    /// Whether the adb at `path` lives in a real `platform-tools` folder. Default: loose.
    func adbInstallation(atPath path: String) -> AndroidAdbInstallation
}

extension AndroidHostToolFileSystem {
    public func adbInstallation(atPath path: String) -> AndroidAdbInstallation { .loose }
}

public struct LocalAndroidHostToolFileSystem: AndroidHostToolFileSystem {
    public init() {}

    public func adbInstallation(atPath path: String) -> AndroidAdbInstallation {
        AndroidAdbInstallation.inspect(executablePath: path)
    }

    public func isExecutableFile(
        atPath path: String,
        platform: AndroidHostPlatform
    ) -> Bool {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else {
            return false
        }
        switch platform {
        case .posix:
            return FileManager.default.isExecutableFile(atPath: path)
        case .windows:
            // Windows does not use the POSIX executable bit. The `.exe` suffix is
            // selected by the resolver, so an existing non-directory is runnable.
            return true
        }
    }
}

public struct AndroidHostToolResolver: Sendable {
    private let fileSystem: any AndroidHostToolFileSystem

    public init(
        fileSystem: any AndroidHostToolFileSystem = LocalAndroidHostToolFileSystem()
    ) {
        self.fileSystem = fileSystem
    }

    public func resolve(
        overrides: AndroidHostToolOverrides = AndroidHostToolOverrides(),
        environment: AndroidHostEnvironment = .process
    ) throws -> AndroidHostToolResolution {
        let adb = try resolve(
            .adb,
            explicitOverride: overrides.adbPath,
            environment: environment
        )
        let emulator = try resolve(
            .emulator,
            explicitOverride: overrides.emulatorPath,
            environment: environment
        )
        return AndroidHostToolResolution(adb: adb, emulator: emulator)
    }

    public func resolve(
        _ tool: AndroidHostTool,
        explicitOverride: String? = nil,
        environment: AndroidHostEnvironment = .process
    ) throws -> AndroidResolvedHostTool {
        if let explicitOverride {
            let attempt = AndroidHostToolSearchAttempt(
                path: explicitOverride,
                source: .explicitOverride
            )
            guard fileSystem.isExecutableFile(
                atPath: explicitOverride,
                platform: environment.platform
            ) else {
                throw AndroidHostToolResolutionError.explicitOverrideUnavailable(
                    AndroidHostToolResolutionDiagnostic(
                        code: "android_host_tool_override_unavailable",
                        tool: tool,
                        message: "The explicit \(tool.rawValue) executable is unavailable.",
                        searchAttempts: [attempt]
                    )
                )
            }
            return AndroidResolvedHostTool(
                tool: tool,
                executablePath: explicitOverride,
                source: .explicitOverride,
                searchAttempts: [attempt]
            )
        }

        let attempts = searchAttempts(for: tool, environment: environment)
        var inspectedAttempts: [AndroidHostToolSearchAttempt] = []
        inspectedAttempts.reserveCapacity(attempts.count)
        // One adb in use: among the implicit locations (PATH, package manager, known SDK), an adb in a
        // real `platform-tools` folder beats a loose binary, so the platform-tools Trail downloads wins
        // over a stray copy. ANDROID_HOME / ANDROID_SDK_ROOT keep their place (explicit choices).
        var firstLoose: (attempt: AndroidHostToolSearchAttempt, inspected: Int)?
        for attempt in attempts {
            inspectedAttempts.append(attempt)
            guard fileSystem.isExecutableFile(
                atPath: attempt.path,
                platform: environment.platform
            ) else { continue }
            let explicitSDK = attempt.source == .androidHome || attempt.source == .androidSDKRoot
            if tool == .adb, !explicitSDK, case .loose = fileSystem.adbInstallation(atPath: attempt.path) {
                if firstLoose == nil { firstLoose = (attempt, inspectedAttempts.count) }
                continue
            }
            return AndroidResolvedHostTool(
                tool: tool,
                executablePath: attempt.path,
                source: attempt.source,
                searchAttempts: inspectedAttempts
            )
        }
        if let firstLoose {
            return AndroidResolvedHostTool(
                tool: tool,
                executablePath: firstLoose.attempt.path,
                source: firstLoose.attempt.source,
                searchAttempts: Array(inspectedAttempts.prefix(firstLoose.inspected))
            )
        }

        throw AndroidHostToolResolutionError.toolNotFound(
            AndroidHostToolResolutionDiagnostic(
                code: "android_host_tool_not_found",
                tool: tool,
                message: "The \(tool.rawValue) executable could not be resolved.",
                searchAttempts: inspectedAttempts
            )
        )
    }

    private func searchAttempts(
        for tool: AndroidHostTool,
        environment: AndroidHostEnvironment
    ) -> [AndroidHostToolSearchAttempt] {
        let platform = environment.platform
        let executableName = tool.executableName(for: platform)
        var attempts: [AndroidHostToolSearchAttempt] = []

        if let root = nonEmpty(environment.value(for: "ANDROID_HOME")) {
            attempts.append(
                AndroidHostToolSearchAttempt(
                    path: join(
                        root,
                        components: [tool.sdkDirectory, executableName],
                        platform: platform
                    ),
                    source: .androidHome
                )
            )
        }
        if let root = nonEmpty(environment.value(for: "ANDROID_SDK_ROOT")) {
            attempts.append(
                AndroidHostToolSearchAttempt(
                    path: join(
                        root,
                        components: [tool.sdkDirectory, executableName],
                        platform: platform
                    ),
                    source: .androidSDKRoot
                )
            )
        }
        if let path = environment.value(for: "PATH") {
            for (index, directory) in path.split(
                separator: platform.pathListSeparator,
                omittingEmptySubsequences: true
            ).enumerated() {
                attempts.append(
                    AndroidHostToolSearchAttempt(
                        path: join(
                            String(directory),
                            components: [executableName],
                            platform: platform
                        ),
                        source: .path(index: index)
                    )
                )
            }
        }
        if tool == .adb, platform == .posix {
            for (index, directory) in environment.packageManagerDirectories.enumerated() {
                attempts.append(
                    AndroidHostToolSearchAttempt(
                        path: join(directory, components: [executableName], platform: platform),
                        source: .packageManager(index: index)
                    )
                )
            }
        }
        for root in environment.knownSDKRoots {
            attempts.append(
                AndroidHostToolSearchAttempt(
                    path: join(root, components: [tool.sdkDirectory, executableName], platform: platform),
                    source: .knownLocation
                )
            )
        }
        return deduplicating(attempts, platform: platform)
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private func join(
        _ root: String,
        components: [String],
        platform: AndroidHostPlatform
    ) -> String {
        let separator = platform.directorySeparator
        var result = root
        while result.last == separator {
            result.removeLast()
        }
        for component in components {
            result.append(separator)
            result.append(component)
        }
        return result
    }

    private func deduplicating(
        _ attempts: [AndroidHostToolSearchAttempt],
        platform: AndroidHostPlatform
    ) -> [AndroidHostToolSearchAttempt] {
        var seen: Set<String> = []
        return attempts.filter { attempt in
            let key = platform == .windows ? attempt.path.lowercased() : attempt.path
            return seen.insert(key).inserted
        }
    }
}

public struct AndroidCommand: Sendable, Hashable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let outputLimitBytes: Int

    public init(
        executable: String,
        arguments: [String],
        environment: [String: String] = [:],
        outputLimitBytes: Int = 16 * 1_024 * 1_024
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.outputLimitBytes = outputLimitBytes
    }
}

public enum AndroidCommandTermination: Sendable, Hashable {
    case exited(Int32)
    case signaled(Int32)

    public var succeeded: Bool {
        if case .exited(0) = self { return true }
        return false
    }
}

public struct AndroidCommandResult: Sendable, Hashable {
    public let termination: AndroidCommandTermination
    public let standardOutput: String
    public let standardError: String

    public init(
        termination: AndroidCommandTermination,
        standardOutput: String,
        standardError: String
    ) {
        self.termination = termination
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

public protocol AndroidCommandExecuting: Sendable {
    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult
}

public struct AndroidCommandExecutionDiagnostic: Sendable, Hashable {
    public let code: String
    public let executable: String
    public let message: String
    public let cause: String?

    public init(
        code: String,
        executable: String,
        message: String,
        cause: String? = nil
    ) {
        self.code = code
        self.executable = executable
        self.message = message
        self.cause = cause
    }
}

public enum AndroidCommandExecutionError: Error, Sendable, Hashable {
    case invalidOutputLimit(AndroidCommandExecutionDiagnostic)
    case invalidEnvironmentKey(AndroidCommandExecutionDiagnostic)
    case timedOut(AndroidCommandExecutionDiagnostic)
    case subprocessFailed(AndroidCommandExecutionDiagnostic)

    public var diagnostic: AndroidCommandExecutionDiagnostic {
        switch self {
        case let .invalidOutputLimit(diagnostic): diagnostic
        case let .invalidEnvironmentKey(diagnostic): diagnostic
        case let .timedOut(diagnostic): diagnostic
        case let .subprocessFailed(diagnostic): diagnostic
        }
    }
}

extension AndroidCommandExecutionError: CustomStringConvertible {
    public var description: String {
        if let cause = diagnostic.cause {
            return "\(diagnostic.message) Cause: \(cause)"
        }
        return diagnostic.message
    }
}

public struct AndroidSubprocessCommandExecutor: AndroidCommandExecuting {
    public init() {}

    public func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        guard command.outputLimitBytes > 0 else {
            throw AndroidCommandExecutionError.invalidOutputLimit(
                AndroidCommandExecutionDiagnostic(
                    code: "android_command_invalid_output_limit",
                    executable: command.executable,
                    message: "The Android host command output limit must be positive."
                )
            )
        }
        return try await withThrowingTaskGroup(of: AndroidCommandResult.self) { group in
            group.addTask {
                try await Self.execute(command)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw AndroidCommandExecutionError.timedOut(
                    AndroidCommandExecutionDiagnostic(
                        code: "android_command_timed_out",
                        executable: command.executable,
                        message: "The Android host command timed out."
                    )
                )
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            return result
        }
    }

    private static func execute(_ command: AndroidCommand) async throws
        -> AndroidCommandResult
    {
        try await SpawnLedger.shared.measure(
            executable: command.executable,
            arguments: command.arguments
        ) {
            try await spawn(command)
        }
    }

    private static func spawn(_ command: AndroidCommand) async throws
        -> AndroidCommandResult
    {
        var environmentOverrides: [Environment.Key: String?] = [:]
        // The command's own environment wins over the Local Network default.
        let environment = ADBLocalNetworkEnvironment.overrides.merging(command.environment) { _, own in own }
        for (name, value) in environment {
            guard let key = Environment.Key(rawValue: name) else {
                throw AndroidCommandExecutionError.invalidEnvironmentKey(
                    AndroidCommandExecutionDiagnostic(
                        code: "android_command_invalid_environment_key",
                        executable: command.executable,
                        message: "An Android host command environment key is invalid.",
                        cause: name
                    )
                )
            }
            environmentOverrides[key] = value
        }

        do {
            let record = try await Subprocess.run(
                .name(command.executable),
                arguments: Arguments(command.arguments),
                environment: Environment.inherit.updating(environmentOverrides),
                output: .string(limit: command.outputLimitBytes),
                error: .string(limit: command.outputLimitBytes)
            )
            let termination: AndroidCommandTermination
            switch record.terminationStatus {
            case let .exited(code):
                termination = .exited(code)
            case let .signaled(signal):
                termination = .signaled(signal)
            }
            return AndroidCommandResult(
                termination: termination,
                standardOutput: record.standardOutput ?? "",
                standardError: record.standardError ?? ""
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AndroidCommandExecutionError {
            throw error
        } catch {
            throw AndroidCommandExecutionError.subprocessFailed(
                AndroidCommandExecutionDiagnostic(
                    code: "android_command_subprocess_failed",
                    executable: command.executable,
                    message: "The Android host command could not be executed.",
                    cause: String(describing: error)
                )
            )
        }
    }
}

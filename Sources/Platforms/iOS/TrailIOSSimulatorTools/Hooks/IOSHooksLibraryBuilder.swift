import Crypto
import Darwin
import Foundation
import TrailIOSSimulator
import TrailRuntime

/// Builds `TrailHooks.dylib` (network, camera and microphone hooks) straight from `ios/TrailHooks` and
/// keeps it in the data directory's cache.
///
/// The hooks are injected into the app under test with `DYLD_INSERT_LIBRARIES`. A cache entry is keyed by the hook sources, the Simulator SDK, the
/// architecture and the deployment target; it is published by rename, so a reader never sees a
/// partial build and two daemons building at once both end with a valid entry.
public actor IOSHooksLibraryBuilder {
    /// The iOS version the hooks are built for.
    static let deploymentTarget = "17.0"
    static let sourceFiles = [
        "TrailHooks.m", "TrailHooksGate.m", "TrailCameraHook.m", "TrailCameraFrame.c",
        "TrailMicrophoneInput.m", "TrailMicrophoneRecorder.m", "TrailMicrophoneEngine.m",
    ]
    static let frameworks = [
        "Foundation", "CFNetwork", "AVFoundation", "CoreMedia", "CoreVideo",
        "CoreImage", "CoreGraphics", "ImageIO", "QuartzCore",
    ]
    /// Bumped when the build recipe changes without a source change.
    private static let recipeVersion = "1"

    private static let logger = TrailLogger(.ios, "hooks.builder")

    private let sourceDirectory: URL
    private let cacheDirectory: URL
    private let xcrunPath: String
    private let codesignPath: String
    private let commandExecutor: any SimulatorCommandExecuting
    private let timeoutNanoseconds: UInt64
    private var flight: Task<URL, any Error>?

    public init(
        sourceDirectory: URL,
        cacheDirectory: URL,
        xcrunPath: String = "/usr/bin/xcrun",
        codesignPath: String = "/usr/bin/codesign",
        commandExecutor: any SimulatorCommandExecuting,
        timeoutNanoseconds: UInt64 = 180_000_000_000
    ) {
        self.sourceDirectory = sourceDirectory.standardizedFileURL
        self.cacheDirectory = cacheDirectory.standardizedFileURL
        self.xcrunPath = xcrunPath
        self.codesignPath = codesignPath
        self.commandExecutor = commandExecutor
        self.timeoutNanoseconds = timeoutNanoseconds
    }

    /// Cheap, for capability discovery: the sources travel with Trail and the toolchain is there.
    /// The build itself happens on first use (or the daemon's warm-up).
    public nonisolated func canProvide() -> Bool {
        let fileManager = FileManager.default
        return fileManager.isExecutableFile(atPath: xcrunPath)
            && Self.sourceFiles.allSatisfy {
                fileManager.fileExists(atPath: sourceDirectory.appendingPathComponent($0).path)
            }
    }

    /// The cached library for the current sources and SDK, built once when missing.
    public func library() async throws -> URL {
        if let flight { return try await flight.value }
        let task = Task { try await self.resolve() }
        flight = task
        defer { flight = nil }
        return try await task.value
    }

    private func resolve() async throws -> URL {
        let sdk = try await sdkIdentity()
        let key = try cacheKey(sdk: sdk)
        let entry = cacheDirectory.appendingPathComponent(key, isDirectory: true)
        let library = entry.appendingPathComponent("TrailHooks.dylib")
        if FileManager.default.fileExists(atPath: library.path) {
            return library
        }
        try FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let staging = cacheDirectory.appendingPathComponent(".build-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer {
            do {
                if FileManager.default.fileExists(atPath: staging.path) {
                    try FileManager.default.removeItem(at: staging)
                }
            } catch {
                Self.logger.debug(
                    "Could not remove the iOS hooks staging directory",
                    ["error.type": .type(of: error)]
                )
            }
        }
        let output = staging.appendingPathComponent("TrailHooks.dylib")
        try await run(compileCommand(sdkPath: sdk.path, output: output), what: "compile")
        try await run(
            SimulatorCommand(
                executable: codesignPath,
                arguments: ["--force", "--sign", "-", "--timestamp=none", output.path]
            ),
            what: "sign"
        )
        do {
            try FileManager.default.moveItem(at: staging, to: entry)
        } catch {
            // Another daemon published the same key first: its entry is complete by construction.
            guard FileManager.default.fileExists(atPath: library.path) else { throw error }
            Self.logger.debug("iOS hooks entry already published by another builder")
        }
        Self.logger.debug("Built the iOS hooks library", ["cache.key": .private(key)])
        return library
    }

    func compileCommand(sdkPath: String, output: URL) -> SimulatorCommand {
        var arguments = [
            "--sdk", "iphonesimulator", "clang",
            "-fobjc-arc", "-fPIC", "-dynamiclib",
            "-isysroot", sdkPath,
            "-arch", Self.hostArchitecture,
            "-mios-simulator-version-min=\(Self.deploymentTarget)",
            "-I", sourceDirectory.path,
        ]
        arguments += Self.sourceFiles.map { sourceDirectory.appendingPathComponent($0).path }
        arguments += Self.frameworks.flatMap { ["-framework", $0] }
        arguments += ["-lobjc", "-Wl,-install_name,@rpath/TrailHooks.dylib", "-o", output.path]
        return SimulatorCommand(executable: xcrunPath, arguments: arguments, outputLimitBytes: 1_024 * 1_024)
    }

    static var hostArchitecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    private struct SDKIdentity {
        let path: String
        let version: String
    }

    private func sdkIdentity() async throws -> SDKIdentity {
        async let path = output(["--sdk", "iphonesimulator", "--show-sdk-path"])
        async let version = output(["--sdk", "iphonesimulator", "--show-sdk-build-version"])
        return try await SDKIdentity(path: path, version: version)
    }

    private func output(_ arguments: [String]) async throws -> String {
        let result = try await commandExecutor.run(
            SimulatorCommand(executable: xcrunPath, arguments: arguments, outputLimitBytes: 64 * 1_024),
            timeoutNanoseconds: timeoutNanoseconds
        )
        let value = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.termination.succeeded, !value.isEmpty else {
            throw Self.unavailable("The iOS Simulator SDK is unavailable to build the hooks.")
        }
        return value
    }

    private func cacheKey(sdk: SDKIdentity) throws -> String {
        var hasher = SHA256()
        for part in [Self.recipeVersion, sdk.version, Self.hostArchitecture, Self.deploymentTarget] {
            hasher.update(data: Data(part.utf8))
            hasher.update(data: Data([0]))
        }
        let headers = try FileManager.default.contentsOfDirectory(atPath: sourceDirectory.path)
            .filter { $0.hasSuffix(".h") }
        for name in (Self.sourceFiles + headers).sorted() {
            hasher.update(data: Data(name.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: try Data(contentsOf: sourceDirectory.appendingPathComponent(name)))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func run(_ command: SimulatorCommand, what: String) async throws {
        let result = try await commandExecutor.run(command, timeoutNanoseconds: timeoutNanoseconds)
        guard result.termination.succeeded else {
            Self.logger.debug(
                "iOS hooks build step failed",
                ["step": .private(what), "stderr": .private(result.standardError.suffix(2_000))]
            )
            throw Self.unavailable("The iOS hooks library could not be built (\(what) failed).")
        }
    }

    private static func unavailable(_ message: String) -> TrailError {
        TrailError(code: .capabilityUnavailable, message: message)
    }
}

/// Simulator apps are processes of the host: the handshake's pid is checked here, not with a
/// command spawned inside the Simulator (its runtime has no `/bin/kill` or `/bin/sh`), and the
/// executable must live in this Simulator's data so a reused pid cannot pass.
public enum IOSSimulatorHostProcess {
    private static let logger = TrailLogger(.ios, "process")

    public static func isAlive(_ processID: Int, nativeIdentifier: String) -> Bool {
        guard processID > 0, processID <= Int(Int32.max) else { return false }
        let pid = pid_t(processID)
        guard Darwin.kill(pid, 0) == 0 || errno == EPERM else { return false }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else {
            logger.debug(
                "Simulator process path unavailable; liveness from kill only",
                ["pid": .id(processID), "errno": .public(errno)]
            )
            return true
        }
        let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return path.contains("/\(nativeIdentifier)/")
    }
}

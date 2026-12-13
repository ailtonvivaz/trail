import CoreAudio
import Crypto
import Foundation
import TrailIOSSimulator
import TrailLogging
import TrailRuntime

/// Trail Microphone, the virtual audio device a simulator reads to receive a file or speech.
///
/// The driver is built on this Mac from `ios/TrailMicrophone`, like the iOS hooks, and Core Audio
/// loads it from `/Library/Audio/Plug-Ins/HAL`. Installing and removing it need an administrator,
/// so both run only on an explicit request and show the macOS authorization prompt. Reading the
/// status never prompts.
public actor TrailMicrophoneDriver {
    public enum Status: String, Sendable, Equatable {
        /// Core Audio lists the device, built from the current sources.
        case installed
        /// The driver is not installed.
        case missing
        /// An older driver is installed. Install again to update it.
        case outdated
        /// The current driver is installed, but Core Audio does not list it yet.
        case notLoaded = "not_loaded"
    }

    public static let deviceUID = "app.vivaz.trail.microphone"
    static let bundleName = "TrailMicrophone.driver"
    static let executableName = "TrailMicrophone"
    static let sourceFiles = ["TrailMicrophone.c", "Info.plist"]
    static let pluginDirectory = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL", isDirectory: true)
    private static let logger = TrailLogger(.ios, "microphone.driver")

    private let sourceDirectory: URL
    private let cacheDirectory: URL
    private let installDirectory: URL
    private let xcrunPath: String
    private let codesignPath: String
    private let osascriptPath: String
    private let commandExecutor: any SimulatorCommandExecuting
    private let findDevice: @Sendable () -> AudioDeviceID?
    private let sleep: @Sendable (UInt64) async throws -> Void

    public init(
        sourceDirectory: URL,
        cacheDirectory: URL,
        commandExecutor: any SimulatorCommandExecuting
    ) {
        self.init(
            sourceDirectory: sourceDirectory,
            cacheDirectory: cacheDirectory,
            installDirectory: Self.pluginDirectory,
            commandExecutor: commandExecutor,
            findDevice: { Self.device() },
            sleep: { try await Task.sleep(nanoseconds: $0) }
        )
    }

    init(
        sourceDirectory: URL,
        cacheDirectory: URL,
        installDirectory: URL,
        xcrunPath: String = "/usr/bin/xcrun",
        codesignPath: String = "/usr/bin/codesign",
        osascriptPath: String = "/usr/bin/osascript",
        commandExecutor: any SimulatorCommandExecuting,
        findDevice: @escaping @Sendable () -> AudioDeviceID?,
        sleep: @escaping @Sendable (UInt64) async throws -> Void
    ) {
        self.sourceDirectory = sourceDirectory.standardizedFileURL
        self.cacheDirectory = cacheDirectory.standardizedFileURL
        self.installDirectory = installDirectory.standardizedFileURL
        self.xcrunPath = xcrunPath
        self.codesignPath = codesignPath
        self.osascriptPath = osascriptPath
        self.commandExecutor = commandExecutor
        self.findDevice = findDevice
        self.sleep = sleep
    }

    /// The Core Audio device for Trail Microphone, when it is loaded.
    public static func device() -> AudioDeviceID? {
        var uid = deviceUID as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), pointer, &size, &device
            )
        }
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    public nonisolated func canProvide() -> Bool {
        Self.sourceFiles.allSatisfy {
            FileManager.default.fileExists(atPath: sourceDirectory.appendingPathComponent($0).path)
        }
    }

    public func status() -> Status {
        let installed = installDirectory.appendingPathComponent(Self.bundleName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: installed.path) else { return .missing }
        guard let current = try? sourceVersion(), Self.version(ofBundle: installed) == current else {
            return .outdated
        }
        return findDevice() == nil ? .notLoaded : .installed
    }

    /// Builds the driver, asks for an administrator to install it and restarts Core Audio,
    /// which interrupts sound on the Mac for a moment.
    public func install() async throws -> Status {
        guard canProvide() else {
            throw TrailError(code: .capabilityUnavailable, message: "The Trail Microphone sources are missing.")
        }
        let bundle = try await build()
        let destination = installDirectory.appendingPathComponent(Self.bundleName, isDirectory: true)
        try await runAsAdministrator(
            [
                "/bin/mkdir -p \(Self.quoted(installDirectory.path))",
                "/bin/rm -rf \(Self.quoted(destination.path))",
                "/usr/bin/ditto \(Self.quoted(bundle.path)) \(Self.quoted(destination.path))",
                "/usr/sbin/chown -R root:wheel \(Self.quoted(destination.path))",
                Self.restartCoreAudio,
            ],
            prompt: "Trail wants to install Trail Microphone, a virtual audio input for simulators."
        )
        return try await settle(expectingDevice: true)
    }

    /// Removes the driver and restarts Core Audio.
    public func remove() async throws -> Status {
        let destination = installDirectory.appendingPathComponent(Self.bundleName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: destination.path) else { return .missing }
        try await runAsAdministrator(
            ["/bin/rm -rf \(Self.quoted(destination.path))", Self.restartCoreAudio],
            prompt: "Trail wants to remove Trail Microphone."
        )
        return try await settle(expectingDevice: false)
    }

    private static let restartCoreAudio = "/bin/launchctl kickstart -k system/com.apple.audio.coreaudiod"

    /// Core Audio restarts in the background. Wait briefly for the device list to follow.
    private func settle(expectingDevice: Bool) async throws -> Status {
        for _ in 0..<40 {
            if (findDevice() != nil) == expectingDevice { break }
            try await sleep(250_000_000)
        }
        return status()
    }

    private func runAsAdministrator(_ commands: [String], prompt: String) async throws {
        let shell = commands.joined(separator: " && ")
        let script = "do shell script \(Self.appleScriptString(shell)) with prompt \(Self.appleScriptString(prompt)) "
            + "with administrator privileges"
        // The person types the password, so allow them time.
        let result = try await commandExecutor.run(
            SimulatorCommand(executable: osascriptPath, arguments: ["-e", script], outputLimitBytes: 64 * 1_024),
            timeoutNanoseconds: 300_000_000_000
        )
        guard result.termination.succeeded else {
            if result.standardError.contains("-128") {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The administrator authorization was cancelled.",
                    retryable: true
                )
            }
            Self.logger.debug("Trail Microphone installation step failed", ["stderr": .private(result.standardError.suffix(2_000))])
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail Microphone could not be changed. Check the administrator account and try again.",
                retryable: true
            )
        }
    }

    /// The cached bundle for the current sources, built once when missing.
    private func build() async throws -> URL {
        let key = try cacheKey()
        let entry = cacheDirectory.appendingPathComponent(key, isDirectory: true)
        let bundle = entry.appendingPathComponent(Self.bundleName, isDirectory: true)
        if FileManager.default.fileExists(atPath: bundle.path) { return bundle }
        try FileManager.default.createDirectory(
            at: cacheDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755]
        )
        let staging = cacheDirectory.appendingPathComponent(".build-\(UUID().uuidString)", isDirectory: true)
        defer {
            do {
                if FileManager.default.fileExists(atPath: staging.path) {
                    try FileManager.default.removeItem(at: staging)
                }
            } catch {
                Self.logger.debug("Could not remove the Trail Microphone staging directory: \(error: error)")
            }
        }
        let contents = staging.appendingPathComponent(Self.bundleName, isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
        let executable = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: executable, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: sourceDirectory.appendingPathComponent("Info.plist"),
            to: contents.appendingPathComponent("Info.plist")
        )
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data(key.utf8).write(to: resources.appendingPathComponent(Self.versionFile))
        try await run(compileCommand(output: executable.appendingPathComponent(Self.executableName)), what: "compile")
        try await run(
            SimulatorCommand(
                executable: codesignPath,
                arguments: [
                    "--force", "--sign", "-", "--timestamp=none",
                    staging.appendingPathComponent(Self.bundleName).path,
                ]
            ),
            what: "sign"
        )
        do {
            try FileManager.default.moveItem(at: staging, to: entry)
        } catch {
            guard FileManager.default.fileExists(atPath: bundle.path) else { throw error }
            Self.logger.debug("Trail Microphone build already published by another builder")
        }
        return bundle
    }

    func compileCommand(output: URL) -> SimulatorCommand {
        SimulatorCommand(
            executable: xcrunPath,
            arguments: [
                "--sdk", "macosx", "clang",
                "-std=c17", "-O2", "-Wall", "-Werror", "-fblocks", "-bundle", "-fvisibility=hidden",
                "-arch", "arm64", "-arch", "x86_64",
                sourceDirectory.appendingPathComponent("TrailMicrophone.c").path,
                "-framework", "CoreAudio", "-framework", "CoreFoundation",
                "-o", output.path,
            ],
            outputLimitBytes: 1_024 * 1_024
        )
    }

    private func run(_ command: SimulatorCommand, what: String) async throws {
        let result = try await commandExecutor.run(command, timeoutNanoseconds: 180_000_000_000)
        guard result.termination.succeeded else {
            Self.logger.debug(
                "Trail Microphone build step failed",
                ["step": .private(what), "stderr": .private(result.standardError.suffix(2_000))]
            )
            throw TrailError(code: .capabilityUnavailable, message: "Trail Microphone could not be built (\(what) failed).")
        }
    }

    /// The installed driver's version must match the sources: a changed driver needs a reinstall.
    private func sourceVersion() throws -> String {
        try cacheKey()
    }
    private func cacheKey() throws -> String {
        var hasher = SHA256()
        for name in Self.sourceFiles {
            hasher.update(data: Data(name.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: try Data(contentsOf: sourceDirectory.appendingPathComponent(name)))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static let versionFile = "TrailSourceVersion"

    /// The hash of the sources a bundle was built from, recorded beside it at build time.
    static func version(ofBundle bundle: URL) -> String? {
        let marker = bundle.appendingPathComponent("Contents/Resources/\(versionFile)")
        guard let data = try? Data(contentsOf: marker) else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

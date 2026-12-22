import CoreAudio
import Crypto
import Foundation
import Security
import TrailIOSSimulator
import TrailLogging
import TrailRuntime

/// Trail Microphone, the virtual audio device a simulator reads to receive a file or speech.
///
/// The app ships the driver built and signed. Without that copy (a daemon run from a build folder)
/// it is built on this Mac from `ios/TrailMicrophone` for each install. Core Audio loads it from
/// `/Library/Audio/Plug-Ins/HAL`. Installing and removing it need an administrator,
/// so both run only on an explicit request and show the macOS authorization prompt. Reading the
/// status never prompts.
public actor TrailMicrophoneDriver {
    /// The `reason` of the error when the person dismisses the administrator prompt: not a failure.
    public static let authorizationCancelled = "authorization_cancelled"

    public enum Status: String, Sendable, Equatable {
        /// Core Audio lists the device, and it is the version this Trail carries.
        case installed
        /// The driver is not installed.
        case missing
        /// An older driver is installed. Install again to update it.
        case outdated
        /// The current driver is installed, but Core Audio does not list it yet.
        case notLoaded = "not_loaded"
    }

    public static let deviceUID = "app.vivaz.trail.microphone"
    /// The hidden, output-only device Trail plays into; what it gets comes back on Trail Microphone.
    public static let feedUID = "app.vivaz.trail.microphone.feed"
    /// The output that discards what it gets: a simulator routed to it is silent on the Mac.
    public static let silentUID = "app.vivaz.trail.no-sound"
    static let bundleName = "TrailMicrophone.driver"
    static let executableName = "TrailMicrophone"
    static let sourceFiles = ["TrailMicrophone.c", "Info.plist"]
    static let pluginDirectory = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL", isDirectory: true)
    private static let logger = TrailLogger(.ios, "microphone.driver")

    private let sourceDirectory: URL
    private let prebuiltBundle: URL?
    private let cacheDirectory: URL
    private let installDirectory: URL
    private let xcrunPath: String
    private let codesignPath: String
    private let osascriptPath: String
    private let commandExecutor: any SimulatorCommandExecuting
    private let findDevice: @Sendable () -> AudioDeviceID?
    private let verifySignature: @Sendable (URL) throws -> Void
    private let sleep: @Sendable (UInt64) async throws -> Void

    public init(
        sourceDirectory: URL,
        prebuiltBundle: URL? = nil,
        cacheDirectory: URL,
        commandExecutor: any SimulatorCommandExecuting
    ) {
        self.init(
            sourceDirectory: sourceDirectory,
            prebuiltBundle: prebuiltBundle,
            cacheDirectory: cacheDirectory,
            installDirectory: Self.pluginDirectory,
            commandExecutor: commandExecutor,
            findDevice: { Self.device() },
            verifySignature: { try Self.verifySignature(of: $0) },
            sleep: { try await Task.sleep(nanoseconds: $0) }
        )
    }

    init(
        sourceDirectory: URL,
        prebuiltBundle: URL? = nil,
        cacheDirectory: URL,
        installDirectory: URL,
        xcrunPath: String = "/usr/bin/xcrun",
        codesignPath: String = "/usr/bin/codesign",
        osascriptPath: String = "/usr/bin/osascript",
        commandExecutor: any SimulatorCommandExecuting,
        findDevice: @escaping @Sendable () -> AudioDeviceID?,
        verifySignature: @escaping @Sendable (URL) throws -> Void,
        sleep: @escaping @Sendable (UInt64) async throws -> Void
    ) {
        self.sourceDirectory = sourceDirectory.standardizedFileURL
        self.prebuiltBundle = prebuiltBundle?.standardizedFileURL
        self.cacheDirectory = cacheDirectory.standardizedFileURL
        self.installDirectory = installDirectory.standardizedFileURL
        self.xcrunPath = xcrunPath
        self.codesignPath = codesignPath
        self.osascriptPath = osascriptPath
        self.commandExecutor = commandExecutor
        self.findDevice = findDevice
        self.verifySignature = verifySignature
        self.sleep = sleep
    }

    /// The Core Audio device for Trail Microphone, when it is loaded.
    public static func device() -> AudioDeviceID? { device(uid: deviceUID) }

    /// The feed Trail plays into, when a driver that has it is loaded. Playing into a device without
    /// input never counts as using a microphone.
    public static func feedDevice() -> AudioDeviceID? { device(uid: feedUID) }

    /// The output nobody hears, when a driver that also reports what each process plays into it is loaded.
    static func silentDevice() -> AudioDeviceID? {
        guard let device = device(uid: silentUID) else { return nil }
        var address = levelsAddress
        return AudioObjectHasProperty(device, &address) ? device : nil
    }

    /// The driver's `tlvl` property (see `TrailMicrophone.c`).
    private static let levelsAddress = AudioObjectPropertyAddress(
        mSelector: 0x746C_766C, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
    )

    /// What each of the Mac's processes plays into the silent output. Reading it needs no permission.
    static func silentLevels() -> [SilentOutputLevel] {
        guard let device = silentDevice() else { return [] }
        var address = levelsAddress
        var list: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &list)
        guard status == noErr, let clients = list?.takeRetainedValue() as? [[String: Double]] else {
            logger.debug("Could not read the silent output's levels", ["status": .public(Int(status))])
            return []
        }
        return SilentOutputLevel.byProcess(clients)
    }

    private static func device(uid deviceUID: String) -> AudioDeviceID? {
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
        shippedBundle() != nil || canBuild()
    }

    private nonisolated func canBuild() -> Bool {
        Self.sourceFiles.allSatisfy {
            FileManager.default.fileExists(atPath: sourceDirectory.appendingPathComponent($0).path)
        }
    }

    /// The driver the app ships, when this Trail carries one.
    private nonisolated func shippedBundle() -> URL? {
        guard let prebuiltBundle,
              FileManager.default.fileExists(
                  atPath: prebuiltBundle.appendingPathComponent("Contents/MacOS/\(Self.executableName)").path
              )
        else { return nil }
        return prebuiltBundle
    }

    public func status() -> Status {
        let installed = installDirectory.appendingPathComponent(Self.bundleName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: installed.path) else { return .missing }
        guard let current = expectedVersion(), Self.version(ofBundle: installed) == current else {
            return .outdated
        }
        return findDevice() == nil ? .notLoaded : .installed
    }

    /// The version this Trail installs: the shipped driver's, or the sources' when it builds one.
    private func expectedVersion() -> String? {
        if let shipped = shippedBundle() { return Self.version(ofBundle: shipped) }
        return try? cacheKey()
    }

    /// Installs the driver after an administrator approves, then restarts Core Audio, which
    /// interrupts sound on the Mac for a moment.
    public func install() async throws -> Status {
        guard canProvide() else {
            throw TrailError(code: .capabilityUnavailable, message: "The Trail Microphone driver is missing from this Trail.")
        }
        // Stage a private copy on every install: the shipped driver, checked to be signed like
        // this Trail, or one built from the sources. The administrator step copies it to a
        // directory only root can write and installs it only if every file still has the hash
        // recorded here, so nothing can swap it in between.
        let staging = try makeStagingDirectory()
        defer { removeStaging(staging) }
        let bundle = try await stage(in: staging)
        let manifest = try Self.manifest(of: bundle)
        let destination = installDirectory.appendingPathComponent(Self.bundleName, isDirectory: true)
        let incoming = installDirectory.appendingPathComponent(".\(Self.bundleName).incoming", isDirectory: true)
        try await runAsAdministrator(
            [
                "T=$(/usr/bin/mktemp -d /private/var/tmp/trail-microphone.XXXXXX)",
                "/usr/bin/ditto --noqtn \(Self.quoted(bundle.path)) \"$T/b\"",
                "[ -z \"$(/usr/bin/find \"$T/b\" ! -type f ! -type d)\" ]",
                "[ \"$(cd \"$T/b\" && /usr/bin/find . -type f -exec /usr/bin/shasum -a 256 {} + | LC_ALL=C /usr/bin/sort -k2)\" = \(Self.quoted(manifest)) ]",
                "/usr/sbin/chown -R root:wheel \"$T/b\"",
                // A private build may be owner-only. Core Audio must load the root-owned copy,
                // and clients need to read its version after installation.
                "/bin/chmod -R u=rwX,go=rX \"$T/b\"",
                "/bin/chmod 755 \"$T/b/Contents/MacOS/\(Self.executableName)\"",
                "/bin/mkdir -p \(Self.quoted(installDirectory.path))",
                // Copy beside the installed driver first, so a failed copy keeps the old one.
                "/bin/rm -rf \(Self.quoted(incoming.path))",
                "/usr/bin/ditto \"$T/b\" \(Self.quoted(incoming.path))",
                "/bin/rm -rf \(Self.quoted(destination.path))",
                "/bin/mv \(Self.quoted(incoming.path)) \(Self.quoted(destination.path))",
                "/bin/rm -rf \"$T\"",
                Self.restartCoreAudio,
            ],
            prompt: "Trail wants to install Trail Microphone, a virtual audio input for simulators."
        )
        return try await settle(expectingDevice: true)
    }

    /// `shasum -a 256` lines for every file of the bundle, sorted by path as `sort -k2` does in the C locale.
    static func manifest(of bundle: URL) throws -> String {
        let root = bundle.standardizedFileURL.resolvingSymlinksInPath()
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey]
        ) else { throw CocoaError(.fileReadUnknown) }
        var lines: [(path: String, line: String)] = []
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else { throw CocoaError(.fileReadInvalidFileName) }
            let relative = "." + url.resolvingSymlinksInPath().path.dropFirst(root.path.count)
            let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            lines.append((relative, "\(digest)  \(relative)"))
        }
        return lines.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }.map(\.line).joined(separator: "\n")
    }

    private func makeStagingDirectory() throws -> URL {
        try FileManager.default.createDirectory(
            at: cacheDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var template = Array(cacheDirectory.appendingPathComponent("build.XXXXXX").path.utf8CString)
        guard let created = mkdtemp(&template) else {
            throw TrailError(code: .capabilityUnavailable, message: "Trail Microphone could not prepare its build folder.")
        }
        return URL(fileURLWithPath: String(cString: created), isDirectory: true)
    }

    private func removeStaging(_ staging: URL) {
        do {
            try FileManager.default.removeItem(at: staging)
        } catch {
            Self.logger.debug("Could not remove the Trail Microphone build folder: \(error: error)")
        }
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

    // `launchctl kickstart` is refused while System Integrity Protection is on; launchd starts
    // coreaudiod again right after it exits.
    private static let restartCoreAudio = "/usr/bin/killall coreaudiod"

    /// Core Audio restarts in the background. Wait briefly for the device list to follow.
    private func settle(expectingDevice: Bool) async throws -> Status {
        var polls = 0
        for _ in 0..<40 {
            polls += 1
            if (findDevice() != nil) == expectingDevice { break }
            try await sleep(250_000_000)
        }
        let status = status()
        Self.logger.debug("Trail Microphone settled after Core Audio restarted", ["polls": .public(polls)])
        return status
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
                    retryable: true,
                    details: [.init(key: "reason", value: Self.authorizationCancelled)]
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

    private func stage(in staging: URL) async throws -> URL {
        guard let shipped = shippedBundle() else { return try await build(in: staging) }
        let bundle = staging.appendingPathComponent(Self.bundleName, isDirectory: true)
        try FileManager.default.copyItem(at: shipped, to: bundle)
        do {
            try verifySignature(bundle)
        } catch {
            Self.logger.debug("Trail Microphone signature check failed: \(error: error)")
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Trail Microphone driver in this Trail is not signed by Trail. Reinstall Trail."
            )
        }
        return bundle
    }

    /// Checks the code signature of `bundle`. When this process is signed by a team, the driver must
    /// be signed by the same team with a certificate Apple issued; an unsigned or ad-hoc process
    /// (a development build) only requires a valid signature.
    static func verifySignature(of bundle: URL) throws {
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(bundle as CFURL, [], &code)
        guard status == errSecSuccess, let code else { throw signatureError(status) }
        var requirement: SecRequirement?
        if let team = currentTeamIdentifier() {
            status = SecRequirementCreateWithString(
                "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"" as CFString, [], &requirement
            )
            guard status == errSecSuccess else { throw signatureError(status) }
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else { throw signatureError(status) }
    }

    private static func signatureError(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }

    /// The team that signed this process, `nil` for an ad-hoc or unsigned build.
    static func currentTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information
        ) == errSecSuccess,
            let information = information as? [String: Any]
        else { return nil }
        return information[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Builds the bundle for the current sources inside `staging`.
    private func build(in staging: URL) async throws -> URL {
        let key = try cacheKey()
        let bundle = staging.appendingPathComponent(Self.bundleName, isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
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
                arguments: ["--force", "--sign", "-", "--timestamp=none", bundle.path]
            ),
            what: "sign"
        )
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

    /// The sources' version: SHA-256 over each file's name, a NUL and its bytes. The app's build
    /// script (`bundle-microphone-driver.sh`) records the same value in the driver it ships.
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

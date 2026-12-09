import Darwin
import Foundation
import TrailRuntime

/// A dotted toolchain version, compared major first and then minor.
///
/// Trail's minimums are point releases (Xcode 26.2, macOS 26.3), so a major-only comparison is
/// not enough: 26.1 and 26.2 differ in what the simulator guest ships.
public struct IOSSimulatorVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int

    public init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }

    /// Reads `26`, `26.2` or `26.4.1`; anything the first two fields cannot be read from is `nil`.
    public init?(_ text: String) {
        let fields = text.split(separator: ".", omittingEmptySubsequences: false)
        guard let first = fields.first, let major = Int(first) else { return nil }
        guard fields.count > 1 else {
            self.init(major: major, minor: 0)
            return
        }
        guard let minor = Int(fields[1]) else { return nil }
        self.init(major: major, minor: minor)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
    }

    public var description: String { "\(major).\(minor)" }
}

/// How the resolver arrived at the Xcode it uses. Every choice is observable: without this a
/// toolchain bug turns into a ghost hunt.
public enum IOSSimulatorToolchainSelection: String, Codable, Sendable, Hashable, CaseIterable {
    /// `DEVELOPER_DIR` named it.
    case developerDir = "developer_dir"
    /// `xcode-select -p` named it.
    case xcodeSelect = "xcode_select"
    /// Neither named an Xcode that can drive this Mac's simulator, so Trail picked the installed
    /// Xcode that matches it, for itself only.
    case matchedSimulator = "matched_simulator"
}

/// An Xcode the resolver looked at and turned down, kept so the error can name it.
public struct IOSSimulatorXcodeCandidate: Sendable, Hashable {
    public enum Rejection: String, Sendable, Hashable {
        case notAnXcodeInstallation = "not_an_xcode_installation"
        case versionUnreadable = "version_unreadable"
        case tooOld = "too_old"
        case simulatorKitMissing = "simulator_kit_missing"
    }

    public let developerDirectory: String
    public let xcodeVersion: String?
    public let rejection: Rejection

    public init(developerDirectory: String, xcodeVersion: String?, rejection: Rejection) {
        self.developerDirectory = developerDirectory
        self.xcodeVersion = xcodeVersion
        self.rejection = rejection
    }

    /// `/Applications/Xcode.app/Contents/Developer (Xcode 26.1): too_old`.
    public var summary: String {
        let version = xcodeVersion.map { " (Xcode \($0))" } ?? ""
        return "\(developerDirectory)\(version): \(rejection.rawValue)"
    }
}

/// The Xcode the user selected that Trail did not use because it cannot drive this Mac's simulator.
public struct IOSSimulatorSteppedOverXcode: Sendable, Hashable {
    public let version: String
    public let developerDirectory: String

    public init(version: String, developerDirectory: String) {
        self.version = version
        self.developerDirectory = developerDirectory
    }
}

/// The single, resolved Xcode toolchain every in-process iOS Simulator integration uses.
///
/// Trail runs on Xcode 26.2 and newer. The two layouts differ: Xcode 27 ships
/// `SimulatorKit.framework` in `<Xcode>/Contents/SharedFrameworks` and carries
/// `Contents/Applications/DeviceHub.app`, while Xcode 26 keeps SimulatorKit under
/// `<Xcode>/Contents/Developer/Library/PrivateFrameworks` and has no Device Hub at all. HID input,
/// the framebuffer stream and the host-side Accessibility bridge all resolve through this type so
/// they can never disagree about which Xcode is active.
public struct IOSSimulatorToolchain: Sendable, Hashable {
    /// The oldest Xcode Trail was verified against, symbol by symbol. Building Trail still needs
    /// Xcode 27 — this is the running minimum.
    public static let minimumXcodeVersion = IOSSimulatorVersion(major: 26, minor: 2)
    /// The oldest host Trail runs on.
    public static let minimumMacOSVersion = IOSSimulatorVersion(major: 26, minor: 3)
    public static let coreSimulatorPath =
        "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"
    /// Where `SimulatorKit.framework` can live inside `<Xcode>/Contents`, newest layout first.
    public static let simulatorKitRelativePaths = [
        "SharedFrameworks/SimulatorKit.framework/SimulatorKit",
        "Developer/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit",
    ]

    /// `<Xcode>/Contents/Developer`, as `xcode-select -p` reports it.
    public let developerDirectory: String
    /// `CFBundleShortVersionString` of the selected Xcode, e.g. `27.2`.
    public let xcodeVersion: String
    /// `ProductBuildVersion` of the selected Xcode, e.g. `27B48`, when published.
    public let xcodeBuildVersion: String?
    /// `xcodeVersion` already read, so no consumer parses it again.
    public let version: IOSSimulatorVersion
    /// This Xcode's `SimulatorKit.framework` binary, in whichever layout it ships.
    public let simulatorKitPath: String
    /// How this Xcode was picked.
    public let selection: IOSSimulatorToolchainSelection
    /// The Xcode `xcode-select` / `DEVELOPER_DIR` named that Trail stepped over; present only with
    /// `selection == .matchedSimulator`.
    public let steppedOver: IOSSimulatorSteppedOverXcode?

    public init(
        developerDirectory: String,
        xcodeVersion: String,
        xcodeBuildVersion: String?,
        version: IOSSimulatorVersion,
        simulatorKitPath: String,
        selection: IOSSimulatorToolchainSelection,
        steppedOver: IOSSimulatorSteppedOverXcode? = nil
    ) {
        self.steppedOver = steppedOver
        self.developerDirectory = developerDirectory
        self.xcodeVersion = xcodeVersion
        self.xcodeBuildVersion = xcodeBuildVersion
        self.version = version
        self.simulatorKitPath = simulatorKitPath
        self.selection = selection
    }

    /// `<Xcode>/Contents`.
    public var contentsDirectory: String {
        (developerDirectory as NSString).deletingLastPathComponent
    }

    /// Only Xcode 26 ships Simulator; Xcode 27 replaced it with Device Hub and this path does
    /// not exist there. Note the different parent: Simulator lives under the developer directory.
    public var simulatorApplicationPath: String {
        (developerDirectory as NSString).appendingPathComponent("Applications/Simulator.app")
    }
}

/// Typed toolchain failure. Consumers project it into the `TrailError` code their own public
/// contract uses (`input_unsupported` for HID, `capability_unavailable` for the stream).
public enum IOSSimulatorToolchainError: Error, Sendable, Hashable {
    case developerDirectoryUnavailable
    case notAnXcodeInstallation(developerDirectory: String)
    case xcodeVersionUnreadable(developerDirectory: String)
    case xcodeTooOld(version: String, developerDirectory: String)
    case macOSTooOld(version: String)
    case simulatorKitMissing(path: String)
    case frameworkLoadFailed(framework: String, path: String)

    public var reason: String {
        switch self {
        case .developerDirectoryUnavailable: "developer_directory_unavailable"
        case .notAnXcodeInstallation: "not_an_xcode_installation"
        case .xcodeVersionUnreadable: "xcode_version_unreadable"
        case .xcodeTooOld: "xcode_unsupported"
        case .macOSTooOld: "macos_unsupported"
        case .simulatorKitMissing: "simulator_kit_missing"
        case .frameworkLoadFailed: "framework_load_failed"
        }
    }

    public var message: String {
        let minimumXcode = IOSSimulatorToolchain.minimumXcodeVersion
        return switch self {
        case .developerDirectoryUnavailable:
            "No active Xcode could be found; install Xcode \(minimumXcode) or newer and select it with xcode-select."
        case .notAnXcodeInstallation:
            "The active developer directory is not an Xcode installation."
        case .xcodeVersionUnreadable:
            "The active Xcode version could not be read."
        case let .xcodeTooOld(version, _):
            "Trail requires Xcode \(minimumXcode) or later; the active Xcode is \(version). Select a newer one with xcode-select, or point DEVELOPER_DIR at it."
        case let .macOSTooOld(version):
            "Trail requires macOS \(IOSSimulatorToolchain.minimumMacOSVersion) or later (found \(version))."
        case .simulatorKitMissing:
            "The selected Xcode does not ship SimulatorKit.framework in either known layout."
        case let .frameworkLoadFailed(framework, _):
            "The private \(framework) framework could not be loaded."
        }
    }

    public var details: [TrailErrorDetail] {
        var details = [TrailErrorDetail(key: "reason", value: reason)]
        switch self {
        case .developerDirectoryUnavailable:
            break
        case let .notAnXcodeInstallation(directory), let .xcodeVersionUnreadable(directory):
            details.append(.init(key: "developerDirectory", value: directory))
        case let .xcodeTooOld(version, directory):
            details.append(.init(key: "xcodeVersion", value: version))
            details.append(.init(
                key: "requiredXcodeVersion",
                value: String(describing: IOSSimulatorToolchain.minimumXcodeVersion)
            ))
            details.append(.init(key: "developerDirectory", value: directory))
        case let .macOSTooOld(version):
            details.append(.init(key: "macOSVersion", value: version))
            details.append(.init(
                key: "requiredMacOSVersion",
                value: String(describing: IOSSimulatorToolchain.minimumMacOSVersion)
            ))
        case let .simulatorKitMissing(path):
            details.append(.init(key: "path", value: path))
        case let .frameworkLoadFailed(framework, path):
            details.append(.init(key: "framework", value: framework))
            details.append(.init(key: "path", value: path))
        }
        return details
    }

    public func trailError(code: TrailErrorCode) -> TrailError {
        TrailError(code: code, message: message, details: details)
    }
}

/// Resolves the Xcode Trail drives the simulator with: **the active one, and only the active
/// one**. `DEVELOPER_DIR` when it is set, otherwise whatever `xcode-select -p` reports.
///
/// Trail does not scan for installed Xcodes and take the highest: the active toolchain is a
/// statement the user already made, and every other Apple tool obeys it. Not scanning also avoids
/// a hole — Trail `dlopen`s SimulatorKit out of whatever it resolves, so a *found* bundle
/// claiming `com.apple.dt.Xcode` and version 99 would have to be ruled out by location and code
/// signature. A bundle nobody selected is never looked at, so there is nothing to rule out.
///
/// Picking Xcode 26 does **not** bring the Xcode 26 guest back: CoreSimulator is global and is the
/// newest one the machine has ever had. On a host with Xcode 27 installed, selecting 26 still
/// leaves `dtuhidd`, `devicectl pasteboard` and the rest of the `dt*` family in place. Which input
/// transport Trail uses is decided from the guest, not from this version: see
/// `IOSSimulatorGuestServices`.
public struct IOSSimulatorToolchainResolver: Sendable {
    public typealias SelectDeveloperDirectory = @Sendable () throws -> String
    public typealias FileExists = @Sendable (String) -> Bool
    public typealias ReadPropertyList = @Sendable (String) -> [String: Any]?

    private let environment: [String: String]
    private let selectDeveloperDirectory: SelectDeveloperDirectory
    private let fileExists: FileExists
    private let readPropertyList: ReadPropertyList
    private let operatingSystemVersion: OperatingSystemVersion
    private let discovery: IOSSimulatorXcodeDiscovery

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        selectDeveloperDirectory: @escaping SelectDeveloperDirectory = Self.runXcodeSelect,
        fileExists: @escaping FileExists = { FileManager.default.fileExists(atPath: $0) },
        readPropertyList: @escaping ReadPropertyList = Self.readPropertyListFile,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo
            .operatingSystemVersion,
        discovery: IOSSimulatorXcodeDiscovery = IOSSimulatorXcodeDiscovery()
    ) {
        self.discovery = discovery
        self.operatingSystemVersion = operatingSystemVersion
        self.environment = environment
        self.selectDeveloperDirectory = selectDeveloperDirectory
        self.fileExists = fileExists
        self.readPropertyList = readPropertyList
    }

    public func resolve() throws(IOSSimulatorToolchainError) -> IOSSimulatorToolchain {
        try requireSupportedHost()
        let active: (directory: String, selection: IOSSimulatorToolchainSelection)
        if let override = developerDirectoryOverride() {
            active = (override, .developerDir)
        } else if let selected = selectedDeveloperDirectory() {
            active = (selected, .xcodeSelect)
        } else {
            throw .developerDirectoryUnavailable
        }
        switch inspect(developerDirectory: active.directory, selection: active.selection) {
        case let .accepted(toolchain):
            return matchedToSimulator(from: toolchain) ?? toolchain
        case let .rejected(candidate):
            throw Self.rejection(candidate)
        }
    }

    /// `CoreSimulator.framework` is one per Mac and comes from whichever Xcode ran its first
    /// launch last, not from the selected one, so the two can be generations apart. Measured:
    /// with Xcode 26.2 selected against a CoreSimulator 27 guest, the selected
    /// Xcode's frameworks cannot drive the simulator. Nothing the person can do about
    /// it is cheap: `xcode-select -s` needs `sudo` and changes the Mac for every tool, and
    /// installing the older package does nothing because PackageKit refuses to downgrade.
    ///
    /// So Trail fixes it for itself and says nothing: `DEVELOPER_DIR` inside this process costs the person
    /// nothing, touches no other tool, and leaves their `xcode-select` exactly as they left it.
    /// It only ever substitutes UPWARD, only when the active Xcode genuinely cannot drive the
    /// simulator, and never when the two already agree.
    ///
    /// Trail `dlopen`s
    /// SimulatorKit out of whatever this returns, so a bundle nobody selected must be ruled in
    /// rather than merely found. `IOSSimulatorXcodeDiscovery` takes only `/Applications`, only a
    /// bundle whose identifier is `com.apple.dt.Xcode`, and only one whose code signature chains
    /// to Apple — then the candidate still goes through the same `inspect` as a selected one.
    func matchedToSimulator(from active: IOSSimulatorToolchain) -> IOSSimulatorToolchain? {
        guard let required = simulatorXcodeVersion(), active.version < required else { return nil }
        guard let directory = discovery.developerDirectory(
            atLeast: required,
            excluding: active.developerDirectory
        ) else {
            IOSSimulatorLog.runtime.debug(
                """
                Xcode \(active.xcodeVersion, privacy: .private) cannot drive a simulator from \
                Xcode \(required.description, privacy: .private), and no installed Xcode matches it.
                """
            )
            return nil
        }
        guard case let .accepted(matched) = inspect(
            developerDirectory: directory,
            selection: .matchedSimulator
        ) else { return nil }
        IOSSimulatorLog.runtime.notice(
            """
            Driving Xcode \(matched.xcodeVersion, privacy: .private) instead of the selected \
            \(active.xcodeVersion, privacy: .private): this Mac's simulator is from Xcode \
            \(required.description, privacy: .private). Only this process is affected.
            """
        )
        return IOSSimulatorToolchain(
            developerDirectory: matched.developerDirectory,
            xcodeVersion: matched.xcodeVersion,
            xcodeBuildVersion: matched.xcodeBuildVersion,
            version: matched.version,
            simulatorKitPath: matched.simulatorKitPath,
            selection: matched.selection,
            steppedOver: IOSSimulatorSteppedOverXcode(
                version: active.xcodeVersion,
                developerDirectory: active.developerDirectory
            )
        )
    }

    /// The Xcode generation the installed CoreSimulator came from, read from the framework.
    private func simulatorXcodeVersion() -> IOSSimulatorVersion? {
        guard let text = readPropertyList(
            IOSSimulatorGuestServices.coreSimulatorInfoPath
        )?["DTPlatformVersion"] as? String else { return nil }
        return IOSSimulatorVersion(text)
    }

    /// Fails with `.macOSTooOld` on a host below the minimum.
    public func requireSupportedHost() throws(IOSSimulatorToolchainError) {
        let host = IOSSimulatorVersion(
            major: operatingSystemVersion.majorVersion,
            minor: operatingSystemVersion.minorVersion
        )
        guard host >= IOSSimulatorToolchain.minimumMacOSVersion else {
            let version = operatingSystemVersion
            throw .macOSTooOld(
                version: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            )
        }
    }

    /// Validates `xcodebuild -version` output (`Xcode 27.2\nBuild version 27B48`) against the
    /// minimum and returns the reported version.
    public static func requireSupportedXcode(
        xcodebuildVersionOutput output: String,
        developerDirectory: String
    ) throws(IOSSimulatorToolchainError) -> String {
        let firstLine = output.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let tokens = firstLine.split(separator: " ")
        guard tokens.count >= 2, tokens[0] == "Xcode",
              let version = IOSSimulatorVersion(String(tokens[1]))
        else {
            throw .xcodeVersionUnreadable(developerDirectory: developerDirectory)
        }
        let reported = String(tokens[1])
        guard version >= IOSSimulatorToolchain.minimumXcodeVersion else {
            throw .xcodeTooOld(version: reported, developerDirectory: developerDirectory)
        }
        return reported
    }

    // MARK: Candidates

    private enum Inspection {
        case accepted(IOSSimulatorToolchain)
        case rejected(IOSSimulatorXcodeCandidate)
    }

    private func inspect(
        developerDirectory: String,
        selection: IOSSimulatorToolchainSelection
    ) -> Inspection {
        let contents = (developerDirectory as NSString).deletingLastPathComponent
        // A selected directory can still name something that is not an Xcode — the Xcodes
        // installer, a stale path — so it has to carry Xcode's own `xcodebuild`.
        guard (developerDirectory as NSString).lastPathComponent == "Developer",
              (contents as NSString).lastPathComponent == "Contents",
              fileExists((developerDirectory as NSString).appendingPathComponent("usr/bin/xcodebuild"))
        else {
            return .rejected(.init(
                developerDirectory: developerDirectory,
                xcodeVersion: nil,
                rejection: .notAnXcodeInstallation
            ))
        }
        let versionPath = (contents as NSString).appendingPathComponent("version.plist")
        guard let plist = readPropertyList(versionPath),
              let reported = plist["CFBundleShortVersionString"] as? String,
              let version = IOSSimulatorVersion(reported)
        else {
            return .rejected(.init(
                developerDirectory: developerDirectory,
                xcodeVersion: nil,
                rejection: .versionUnreadable
            ))
        }
        guard version >= IOSSimulatorToolchain.minimumXcodeVersion else {
            return .rejected(.init(
                developerDirectory: developerDirectory,
                xcodeVersion: reported,
                rejection: .tooOld
            ))
        }
        guard let simulatorKitPath = IOSSimulatorToolchain.simulatorKitRelativePaths
            .lazy
            .map({ (contents as NSString).appendingPathComponent($0) })
            .first(where: fileExists)
        else {
            return .rejected(.init(
                developerDirectory: developerDirectory,
                xcodeVersion: reported,
                rejection: .simulatorKitMissing
            ))
        }
        return .accepted(IOSSimulatorToolchain(
            developerDirectory: developerDirectory,
            xcodeVersion: reported,
            xcodeBuildVersion: plist["ProductBuildVersion"] as? String,
            version: version,
            simulatorKitPath: simulatorKitPath,
            selection: selection
        ))
    }

    /// Projects a turned-down candidate onto the typed error, naming the directory it came from.
    private static func rejection(
        _ candidate: IOSSimulatorXcodeCandidate
    ) -> IOSSimulatorToolchainError {
        switch candidate.rejection {
        case .notAnXcodeInstallation:
            .notAnXcodeInstallation(developerDirectory: candidate.developerDirectory)
        case .versionUnreadable:
            .xcodeVersionUnreadable(developerDirectory: candidate.developerDirectory)
        case .tooOld:
            .xcodeTooOld(
                version: candidate.xcodeVersion ?? "",
                developerDirectory: candidate.developerDirectory
            )
        case .simulatorKitMissing:
            .simulatorKitMissing(
                path: (
                    (candidate.developerDirectory as NSString).deletingLastPathComponent
                        as NSString
                ).appendingPathComponent(IOSSimulatorToolchain.simulatorKitRelativePaths[0])
            )
        }
    }

    private func developerDirectoryOverride() -> String? {
        guard let override = environment["DEVELOPER_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !override.isEmpty
        else { return nil }
        return Self.normalized(override)
    }

    private func selectedDeveloperDirectory() -> String? {
        do {
            let raw = try selectDeveloperDirectory()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            return Self.normalized(raw)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "xcode-select could not report the developer directory: \(error: error)"
            )
            return nil
        }
    }

    /// `DEVELOPER_DIR` accepts the bundle itself, exactly like `xcrun`.
    private static func normalized(_ path: String) -> String {
        var path = (path as NSString).standardizingPath
        if path.hasSuffix(".app") {
            path = (path as NSString).appendingPathComponent("Contents/Developer")
        }
        return path
    }

    public static func runXcodeSelect() throws -> String {
        try runTool(at: "/usr/bin/xcode-select", arguments: ["-p"])
    }

    static func runTool(at executable: String, arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "\(executable) failed.",
                details: [.init(key: "status", value: String(process.terminationStatus))]
            )
        }
        return String(decoding: data, as: UTF8.self)
    }

    public static func readPropertyListFile(_ path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        do {
            return try PropertyListSerialization.propertyList(
                from: data,
                format: nil
            ) as? [String: Any]
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not parse Xcode property list at \(path, privacy: .private): \(error: error)"
            )
            return nil
        }
    }
}

/// Process-loaded private Simulator frameworks for one resolved toolchain.
///
/// `dlopen` is reference counted by dyld, so each consumer owns its handles and the frameworks
/// stay mapped for as long as any consumer needs them.
public struct IOSSimulatorPrivateFrameworks: @unchecked Sendable {
    public let toolchain: IOSSimulatorToolchain
    public let coreSimulatorHandle: UnsafeMutableRawPointer
    public let simulatorKitHandle: UnsafeMutableRawPointer?

    /// Loads CoreSimulator and, when requested, the toolchain's SimulatorKit.
    public static func load(
        toolchain: IOSSimulatorToolchain,
        includingSimulatorKit: Bool
    ) throws(IOSSimulatorToolchainError) -> IOSSimulatorPrivateFrameworks {
        guard let core = dlopen(IOSSimulatorToolchain.coreSimulatorPath, RTLD_NOW | RTLD_GLOBAL)
        else {
            logLoadFailure(IOSSimulatorToolchain.coreSimulatorPath)
            throw .frameworkLoadFailed(
                framework: "CoreSimulator",
                path: IOSSimulatorToolchain.coreSimulatorPath
            )
        }
        var kit: UnsafeMutableRawPointer?
        if includingSimulatorKit {
            guard let loaded = dlopen(toolchain.simulatorKitPath, RTLD_NOW | RTLD_GLOBAL) else {
                logLoadFailure(toolchain.simulatorKitPath)
                dlclose(core)
                throw .frameworkLoadFailed(
                    framework: "SimulatorKit",
                    path: toolchain.simulatorKitPath
                )
            }
            kit = loaded
        }
        return IOSSimulatorPrivateFrameworks(
            toolchain: toolchain,
            coreSimulatorHandle: core,
            simulatorKitHandle: kit
        )
    }

    /// Resolves the active toolchain and loads its frameworks in one step.
    public static func loadActive(
        includingSimulatorKit: Bool,
        resolver: IOSSimulatorToolchainResolver = .init()
    ) throws(IOSSimulatorToolchainError) -> IOSSimulatorPrivateFrameworks {
        try load(toolchain: resolver.resolve(), includingSimulatorKit: includingSimulatorKit)
    }

    public func close() {
        if let simulatorKitHandle { dlclose(simulatorKitHandle) }
        dlclose(coreSimulatorHandle)
    }

    private static func logLoadFailure(_ path: String) {
        let reason = dlerror().map { String(cString: $0) } ?? "unknown"
        IOSSimulatorLog.runtime.debug(
            "dlopen failed for \(path, privacy: .private): \(reason, privacy: .private)"
        )
    }
}

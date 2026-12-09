import Foundation
import TrailRuntime

/// Which CoreDevice services the host's CoreSimulator puts inside the simulator guest.
///
/// This is the one observed fact several decisions hang on. It does not ask which Xcode is
/// selected: `CoreSimulator.framework` is global and comes from the newest Xcode the machine has
/// ever had, so selecting Xcode 26 on a machine that also has 27 does **not** take the `dt*`
/// family away. Measured: Xcode 26.2's payload puts only `CoreSimulatorBridge` in
/// the guest, while the whole `dt*` family (`dtuhidd`, `dtpasteboardd`, …) is Xcode 27's.
/// CoreSimulator reads 1051.17.7 under 26.2 and 1174.20 under 27.2, on either side of idb's own
/// 1155.4 gate, so the version corroborates the files rather than replacing them.
public struct IOSSimulatorGuestServices: Sendable {
    /// A guest service Trail depends on, by the name of its executable.
    public enum Service: String, Sendable, Hashable, CaseIterable {
        /// Touch, keys and buttons.
        case digitizer = "dtuhidd"
        /// The device pasteboard behind `devicectl device pasteboard`.
        case pasteboard = "dtpasteboardd"
    }

    public enum Availability: Sendable, Hashable {
        case available
        /// This CoreSimulator does not ship the service at all: an Xcode 26-only host.
        case missing
        /// The service is on disk under a CoreSimulator that predates the one that drives it.
        case coreSimulatorTooOld
    }

    public static let guestExecutableDirectory =
        "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/Platforms/iphoneos/usr/libexec"
    public static let coreSimulatorInfoPath =
        "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/Info.plist"
    /// idb's gate for the same decision.
    public static let minimumCoreSimulatorVersion = IOSSimulatorVersion(major: 1155, minor: 4)

    public var fileExists: @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    public var readPropertyList: @Sendable (String) -> [String: Any]? =
        IOSSimulatorToolchainResolver.readPropertyListFile

    public init(
        fileExists: @escaping @Sendable (String) -> Bool = {
            FileManager.default.fileExists(atPath: $0)
        },
        readPropertyList: @escaping @Sendable (String) -> [String: Any]? =
            IOSSimulatorToolchainResolver.readPropertyListFile
    ) {
        self.fileExists = fileExists
        self.readPropertyList = readPropertyList
    }

    public static func path(of service: Service) -> String {
        (guestExecutableDirectory as NSString).appendingPathComponent(service.rawValue)
    }

    /// The host CoreSimulator's version as it reports it, e.g. `1174.20`.
    public var coreSimulatorVersionText: String? {
        readPropertyList(Self.coreSimulatorInfoPath)?["CFBundleShortVersionString"] as? String
    }

    /// Whether this CoreSimulator puts CoreDevice services in the guest at all.
    ///
    /// The `dt*` family travels together: Xcode 27 installs all of it and Xcode 26 none of it, so
    /// any one of them answers for the rest. Everything Trail drives through CoreDevice — the
    /// hinge, motion, per-panel touchscreens, display info — needs this.
    public var hasCoreDeviceServices: Bool {
        Service.allCases.contains { availability(of: $0) == .available }
    }

    public func availability(of service: Service) -> Availability {
        guard fileExists(Self.path(of: service)) else { return .missing }
        guard let text = coreSimulatorVersionText,
              let version = IOSSimulatorVersion(text),
              version >= Self.minimumCoreSimulatorVersion
        else {
            // The two facts disagree, which is worth saying out loud rather than trusting the
            // file alone.
            IOSSimulatorLog.runtime.debug(
                "\(service, privacy: .public) is installed but CoreSimulator reads \(coreSimulatorVersionText ?? "unknown", privacy: .private)."
            )
            return .coreSimulatorTooOld
        }
        return .available
    }
}

/// Who owns the global CoreSimulator, and whether it is in step with the active Xcode.
///
/// `CoreSimulator.framework` lives in `/Library`, not inside any Xcode, and is installed by the
/// `XcodeSystemResources` package. Every Xcode carries its own copy of that package, so which
/// Xcode ran its first launch last decides the simulator every tool on the machine gets.
///
/// **The installed version is read from the framework, never from the package receipt.** Measured
/// running Xcode 26.2's `XcodeSystemResources.pkg` on a machine that already had
/// Xcode 27.2's finishes successfully, writes a 26.2 receipt, and installs nothing —
/// `/var/log/install.log` says `Skipping component "com.apple.CoreSimulator" (1051.17.7) because
/// the version 1174.20.0 is already installed`, and the same for CoreDevice, DVTDownloads and
/// ROCKit. PackageKit does not downgrade a component. So `pkgutil` reports which package ran
/// last, not what is installed, and trusting it made Trail announce a skew that did not exist.
/// The framework's own `Info.plist` carries `DTPlatformVersion` — the Xcode generation it came
/// from — and that is the fact.
///
/// A consequence worth keeping in mind wherever this is used: because PackageKit refuses to go
/// backwards, the repair command only works in the direction that installs something NEWER. A
/// machine whose CoreSimulator is ahead of the selected Xcode cannot be fixed by installing the
/// older package; the way out is to select the matching Xcode.
///
/// Trail reports the skew and hands over the exact command. It never repairs on its own: the cure
/// needs `sudo`, writes to `/Library`, and changes the simulator for every tool on the machine.
public struct IOSSimulatorSystemResources: Sendable {
    public static let packageIdentifier = "com.apple.pkg.XcodeSystemResources"
    /// Where each Xcode keeps its own copy, relative to `<Xcode>/Contents`.
    public static let packageRelativePath = "Resources/Packages/XcodeSystemResources.pkg"

    /// The installed simulator payload is older than the Xcode Trail is driving.
    public struct Skew: Sendable, Hashable {
        /// The payload's own version, as the package records it, e.g. `26.2.0.0.1792148317`.
        public let installedVersion: String
        /// The active Xcode, e.g. `27.2`.
        public let activeXcodeVersion: String
        /// What the user can run to put the active Xcode's payload back.
        public let repairCommand: String
    }

    public var readInstalledVersion: @Sendable () -> String?

    public init(
        readInstalledVersion: @escaping @Sendable () -> String? = Self.installedVersion
    ) {
        self.readInstalledVersion = readInstalledVersion
    }

    /// `nil` when the payload matches or is newer, or when the framework cannot be read at all —
    /// an unreadable framework is not evidence of skew.
    public func skew(against toolchain: IOSSimulatorToolchain) -> Skew? {
        guard let reported = readInstalledVersion(),
              let installed = IOSSimulatorVersion(reported)
        else {
            IOSSimulatorLog.runtime.debug(
                "CoreSimulator did not report the Xcode it came from; not claiming skew."
            )
            return nil
        }
        guard installed < toolchain.version else { return nil }
        return Skew(
            installedVersion: reported,
            activeXcodeVersion: toolchain.xcodeVersion,
            repairCommand: Self.repairCommand(for: toolchain)
        )
    }

    public static func repairCommand(for toolchain: IOSSimulatorToolchain) -> String {
        let package = (toolchain.contentsDirectory as NSString)
            .appendingPathComponent(packageRelativePath)
        return "sudo installer -pkg \"\(package)\" -target /"
    }

    /// The Xcode generation the installed CoreSimulator came from, e.g. `27.2`, read from the
    /// framework itself. One plist read, no subprocess.
    public static func installedVersion() -> String? {
        let value = IOSSimulatorToolchainResolver.readPropertyListFile(
            IOSSimulatorGuestServices.coreSimulatorInfoPath
        )?["DTPlatformVersion"] as? String
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// What the receipt claims, which is NOT what is installed when PackageKit skipped the
    /// components. Kept for diagnostics only: a receipt that disagrees with the framework is
    /// worth printing, never worth acting on.
    public static func receiptVersion() -> String? {
        guard let output = try? IOSSimulatorToolchainResolver.runTool(
            at: "/usr/sbin/pkgutil",
            arguments: ["--pkg-info", packageIdentifier]
        ) else { return nil }
        for line in output.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("version:") else { continue }
            let value = line.dropFirst("version:".count)
                .trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }
}

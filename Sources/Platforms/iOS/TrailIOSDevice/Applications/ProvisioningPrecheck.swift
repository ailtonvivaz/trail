import Foundation
import TrailLogging
import TrailRuntime

/// What the precheck needs from the artifact, already read (so the decision is a pure function, tested with
/// fixtures). `profile` is nil when the artifact carries no `embedded.mobileprovision`.
public struct ProvisioningArtifact: Sendable {
    public let profileData: Data?
    /// The first bytes of the main executable (load commands), for the simulator check.
    public let executableHeader: Data?
    /// `CFBundleSupportedPlatforms` from `Info.plist`, used when the header is unavailable.
    public let supportedPlatforms: [String]

    public init(profileData: Data?, executableHeader: Data? = nil, supportedPlatforms: [String] = []) {
        self.profileData = profileData
        self.executableHeader = executableHeader
        self.supportedPlatforms = supportedPlatforms
    }
}

public enum ProvisioningPrecheckResult: Sendable, Hashable {
    /// Safe to upload. `profile` is nil for an artifact without an embedded profile (the device decides);
    /// `warning` is a `profile_expiring` diagnostic when the profile is close to the end.
    case allowed(profile: ProvisioningProfile?, warning: SafeDiagnostic?)
    case refused(SafeDiagnostic)

    public var diagnostic: SafeDiagnostic? {
        switch self {
        case let .allowed(_, warning): warning
        case let .refused(diagnostic): diagnostic
        }
    }
}

/// Host-side check before an install uploads any byte (T1-a3): the build is not for the simulator, its profile
/// has not expired and covers the device's UDID. Trail never signs; a refusal here only spares a failed upload.
public struct ProvisioningPrecheck: Sendable {
    public let expiryPolicy: ProfileExpiryPolicy

    public init(expiryPolicy: ProfileExpiryPolicy = .default) {
        self.expiryPolicy = expiryPolicy
    }

    public func evaluate(
        _ artifact: ProvisioningArtifact,
        deviceUDID: String,
        at now: Date = Date()
    ) -> ProvisioningPrecheckResult {
        if isSimulatorBuild(artifact) {
            return .refused(PhysicalDeviceDiagnostic.simulatorBuild.diagnostic())
        }
        guard let profileData = artifact.profileData else {
            // App Store style artifacts carry no profile; the device's `installd` is the authority.
            return .allowed(profile: nil, warning: nil)
        }
        let profile: ProvisioningProfile
        do {
            profile = try ProvisioningProfileDecoder.decode(profileData)
        } catch {
            // An unreadable profile is not proof of a bad build: let the device decide, with a trace in the field.
            return .allowed(profile: nil, warning: nil)
        }
        let profileFields = [DiagnosticField(key: "profileName", value: profile.name)]
        if profile.hasExpired(at: now) {
            return .refused(expiryPolicy.diagnostic(for: profile, at: now)
                ?? PhysicalDeviceDiagnostic.profileExpired.diagnostic(fields: profileFields))
        }
        // No device list and no `ProvisionsAllDevices` is an App Store profile: `installd` refuses it on every
        // device (0xe8008015), only the App Store or TestFlight installs that build.
        if profile.distribution == .store {
            return .refused(PhysicalDeviceDiagnostic.storeBuild.diagnostic(fields: profileFields))
        }
        if !profile.covers(udid: deviceUDID) {
            return .refused(PhysicalDeviceDiagnostic.signatureInvalidForUDID.diagnostic(fields: profileFields))
        }
        return .allowed(profile: profile, warning: expiryPolicy.diagnostic(for: profile, at: now))
    }

    private func isSimulatorBuild(_ artifact: ProvisioningArtifact) -> Bool {
        if let header = artifact.executableHeader, !MachOPlatform.platforms(inHeader: header).isEmpty {
            return MachOPlatform.isSimulatorOnly(header: header)
        }
        return artifact.supportedPlatforms.contains("iPhoneSimulator")
            && !artifact.supportedPlatforms.contains("iPhoneOS")
    }
}

/// Reads a `.app` bundle directory into a `ProvisioningArtifact`. An `.ipa` is unpacked by the caller (the
/// install path already needs the bundle on disk); this stays free of subprocesses.
public enum ProvisioningArtifactReader {
    /// Enough for the header and every load command of an arm64 executable.
    static let headerByteLimit = 64 * 1024

    private static let logger = TrailLogger(.ios, "device-provisioning-artifact")

    /// The file's bytes, nil when absent; an unreadable one is nil too, with the cause logged.
    private static func optionalFile(_ url: URL) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do { return try Data(contentsOf: url) } catch {
            logger.debug("bundle file not read", ["error.type": .type(of: error), "error": .error(error)])
            return nil
        }
    }

    public static func read(appBundle: URL) -> ProvisioningArtifact {
        let profile = optionalFile(appBundle.appendingPathComponent("embedded.mobileprovision"))
        var platforms: [String] = []
        var header: Data?
        if let infoData = optionalFile(appBundle.appendingPathComponent("Info.plist")) {
            do {
                if let info = try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)
                    as? [String: Any]
                {
                    platforms = info["CFBundleSupportedPlatforms"] as? [String] ?? []
                    if let executable = info["CFBundleExecutable"] as? String {
                        header = executableHeader(in: appBundle, named: executable)
                    }
                }
            } catch {
                logger.debug("bundle Info.plist not parsed", ["error.type": .type(of: error), "error": .error(error)])
            }
        }
        return ProvisioningArtifact(profileData: profile, executableHeader: header, supportedPlatforms: platforms)
    }

    /// The head of the executable; nil (logged) when `CFBundleExecutable` leaves the bundle or cannot be read.
    private static func executableHeader(in bundle: URL, named executable: String) -> Data? {
        let root = bundle.resolvingSymlinksInPath().standardizedFileURL
        let candidate = bundle.appendingPathComponent(executable).resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/") else {
            logger.debug("bundle executable skipped: it resolves outside the .app")
            return nil
        }
        do {
            let handle = try FileHandle(forReadingFrom: candidate)
            defer {
                do { try handle.close() } catch {
                    logger.debug("bundle executable close failed", ["error": .error(error)])
                }
            }
            return try handle.read(upToCount: headerByteLimit)
        } catch {
            logger.debug("bundle executable header not read", ["error.type": .type(of: error), "error": .error(error)])
            return nil
        }
    }
}

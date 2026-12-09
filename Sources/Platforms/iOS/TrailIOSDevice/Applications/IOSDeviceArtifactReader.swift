import CryptoKit
import Foundation
import TrailLogging
import TrailRuntime

/// What the host reads of an `.ipa` or `.app` before an install uploads a byte: the inputs of
/// `ProvisioningPrecheck` plus the bundle identifier (the install answers it) and the artifact's hash.
public struct IOSDeviceArtifactInfo: Sendable {
    public let artifact: ProvisioningArtifact
    public let bundleIdentifier: String?
    /// SHA-256 of an `.ipa` file; nil for an `.app` folder.
    public let sha256: String?
}

/// Reads an iOS artifact on the Mac. Read-only: nothing is unpacked to disk and nothing is signed or changed.
///
/// An `.app` folder is read in place, including the head of the executable (the simulator check by Mach-O load
/// command). An `.ipa` is a zip: `/usr/bin/unzip -p` streams the two small entries (`Info.plist`,
/// `embedded.mobileprovision`); the executable is not extracted (it can be hundreds of MB), so the simulator check
/// falls back to `CFBundleSupportedPlatforms`.
public enum IOSDeviceArtifactReader {
    /// How many bytes of the executable's head hold the Mach-O header and its load commands.
    static let executableHeaderLength = 64 * 1024
    /// Ceiling for what one `unzip` call may print. `Info.plist` and the profile are a few KB to a few hundred KB;
    /// the entry listing of a large `.ipa` is a few MB. A hostile archive must not grow the daemon without bound.
    static let maximumEntryBytes = 16 * 1024 * 1024
    static let maximumListingBytes = 64 * 1024 * 1024

    /// `reason` values of the `invalid_argument` errors, the names the simulator and Android use for the same
    /// failures (the Desktop maps them to the install error copy).
    enum Reason {
        static let unsupportedArtifact = "unsupported_artifact"
        static let unreadableArchive = "unreadable_archive"
        static let artifactMissing = "artifact_missing"
    }

    private static let logger = TrailLogger(.ios, "device-artifact")

    public static func read(at url: URL) throws -> IOSDeviceArtifactInfo {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw invalid("The artifact does not exist.", reason: Reason.artifactMissing)
        }
        if isDirectory.boolValue {
            return try readBundle(at: url)
        }
        guard url.pathExtension.lowercased() == "ipa" else {
            throw invalid("An iOS artifact is an .ipa file or an .app folder.", reason: Reason.unsupportedArtifact)
        }
        return try readIPA(at: url)
    }

    // MARK: Folder

    private static func readBundle(at url: URL) throws -> IOSDeviceArtifactInfo {
        guard url.pathExtension.lowercased() == "app" else {
            throw invalid("An iOS artifact is an .ipa file or an .app folder.", reason: Reason.unsupportedArtifact)
        }
        let plist = try infoPlist(from: optionalFile(url.appending(path: "Info.plist")))
        let profile = optionalFile(url.appending(path: "embedded.mobileprovision"))
        let header = executableHeader(of: url, named: plist.executable)
        return IOSDeviceArtifactInfo(
            artifact: ProvisioningArtifact(
                profileData: profile,
                executableHeader: header,
                supportedPlatforms: plist.supportedPlatforms
            ),
            bundleIdentifier: plist.bundleIdentifier,
            sha256: nil
        )
    }

    /// The head of the bundle's executable, nil (logged) when it is not readable or `CFBundleExecutable` points
    /// outside the `.app` (a `../` or an absolute path, or a symlink out of it): the name comes from the artifact.
    private static func executableHeader(of bundle: URL, named executable: String?) -> Data? {
        guard let executable else { return nil }
        let root = bundle.resolvingSymlinksInPath().standardizedFileURL
        let candidate = bundle.appending(path: executable).resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/") else {
            logger.debug("artifact executable skipped: it resolves outside the .app")
            return nil
        }
        do {
            let handle = try FileHandle(forReadingFrom: candidate)
            defer { closeLogged(handle) }
            return try handle.read(upToCount: executableHeaderLength)
        } catch {
            logger.debug(
                "artifact executable header not read",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }

    /// The file's bytes, nil when it is absent or unreadable (the latter logged).
    private static func optionalFile(_ url: URL) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do { return try Data(contentsOf: url) } catch {
            logger.debug("artifact file not read", ["error.type": .type(of: error), "error": .error(error)])
            return nil
        }
    }

    private static func closeLogged(_ handle: FileHandle) {
        do { try handle.close() } catch {
            logger.debug("artifact executable close failed", ["error": .error(error)])
        }
    }

    // MARK: .ipa

    private static func readIPA(at url: URL) throws -> IOSDeviceArtifactInfo {
        let names = try unzip(["-Z1", url.path], maximumBytes: maximumListingBytes)
        let entries = String(decoding: names, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        guard let app = entries.compactMap(appFolder(of:)).first else {
            throw invalid("The .ipa has no app in its Payload folder.", reason: Reason.unsupportedArtifact)
        }
        let plist = try infoPlist(
            from: unzip(["-p", url.path, member("\(app)/Info.plist")], maximumBytes: maximumEntryBytes))
        var profile: Data?
        if entries.contains("\(app)/embedded.mobileprovision") {
            do {
                profile = try unzip(
                    ["-p", url.path, member("\(app)/embedded.mobileprovision")], maximumBytes: maximumEntryBytes)
            } catch {
                // The pre-check then reports the missing profile; the cause is kept for the log.
                logger.debug("embedded profile not read", ["error.type": .type(of: error), "error": .error(error)])
            }
        }
        return IOSDeviceArtifactInfo(
            artifact: ProvisioningArtifact(
                profileData: profile,
                executableHeader: nil,
                supportedPlatforms: plist.supportedPlatforms
            ),
            bundleIdentifier: plist.bundleIdentifier,
            sha256: try sha256(of: url)
        )
    }

    /// `Payload/Name.app` for an entry inside it, nil for anything else.
    private static func appFolder(of entry: String) -> String? {
        let parts = entry.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "Payload", parts[1].hasSuffix(".app") else { return nil }
        return "Payload/\(parts[1])"
    }

    /// `unzip` reads member names as wildcard patterns (`*`, `?`, `[...]`); a name taken from the archive
    /// listing must match exactly that member, so the pattern characters (and the escape) are backslash-escaped.
    static func member(_ name: String) -> String {
        var escaped = ""
        for character in name {
            if "\\*?[]".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    /// Runs `/usr/bin/unzip` and returns its standard output, at most `maximumBytes` of it: past that the child is
    /// terminated and the archive is refused. Arguments are passed as an array (no shell).
    static func unzip(_ arguments: [String], maximumBytes: Int) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Drain while the child runs (a full pipe would block it), counting against the ceiling.
        var data = Data()
        var exceeded = false
        do {
            while let chunk = try output.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
                data.append(chunk)
                if data.count > maximumBytes {
                    exceeded = true
                    break
                }
            }
        } catch {
            process.terminate()
            process.waitUntilExit()
            logger.debug("unzip output not read", ["error.type": .type(of: error), "error": .error(error)])
            throw invalid("The .ipa could not be read.", reason: Reason.unreadableArchive)
        }
        if exceeded { process.terminate() }
        process.waitUntilExit()
        guard !exceeded else {
            logger.debug("unzip output exceeded the ceiling", ["limit": .public(maximumBytes)])
            throw invalid("The .ipa has an entry larger than the limit.", reason: Reason.unreadableArchive)
        }
        guard process.terminationStatus == 0 else {
            throw invalid("The .ipa could not be read.", reason: Reason.unreadableArchive)
        }
        return data
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Info.plist

    private struct InfoPlist {
        var bundleIdentifier: String?
        var executable: String?
        var supportedPlatforms: [String]
    }

    private static func infoPlist(from data: Data?) throws -> InfoPlist {
        guard let data,
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            throw invalid("The artifact has no readable Info.plist.", reason: Reason.unreadableArchive)
        }
        return InfoPlist(
            bundleIdentifier: object["CFBundleIdentifier"] as? String,
            executable: object["CFBundleExecutable"] as? String,
            supportedPlatforms: object["CFBundleSupportedPlatforms"] as? [String] ?? []
        )
    }

    private static func invalid(_ message: String, reason: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: message,
            details: [.init(key: "reason", value: reason)]
        )
    }
}

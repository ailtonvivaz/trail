import Foundation
import TrailRuntime

/// What the iOS Simulator accepts to install: a simulator `.app`, or an `.ipa` whose
/// `Payload/` holds one. Each rejection carries a `reason` detail so every client (CLI,
/// desktop, MCP) can say what is wrong with the file, not just that simctl failed.
enum IOSSimulatorApplicationArtifact {
    enum Kind: Equatable {
        case applicationBundle
        case archive
    }

    /// Stable `reason` detail values; clients map them to their own copy.
    enum Reason: String {
        case unsupportedArtifact = "unsupported_artifact"
        case artifactMissing = "artifact_missing"
        case unreadableArchive = "unreadable_archive"
        case archiveWithoutApplication = "archive_without_application"
        case deviceBuild = "device_build"
    }

    static func kind(of url: URL) throws -> Kind {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        switch url.pathExtension.lowercased() {
        case "app":
            guard values?.isDirectory == true else {
                throw rejection(.artifactMissing, url, "The .app bundle does not exist or is not a directory.")
            }
            return .applicationBundle
        case "ipa":
            guard values?.isRegularFile == true else {
                throw rejection(.artifactMissing, url, "The .ipa does not exist or is not a regular file.")
            }
            return .archive
        default:
            throw rejection(.unsupportedArtifact, url, "The iOS Simulator installs a .app bundle or an .ipa.")
        }
    }

    /// Refuses a build made for a physical device. Xcode stamps the platform in Info.plist;
    /// a bundle without that stamp is left to simctl.
    static func validateSimulatorBundle(_ bundleURL: URL) throws {
        let platforms = supportedPlatforms(of: bundleURL)
        guard !platforms.isEmpty,
              !platforms.contains("iphonesimulator"),
              platforms.contains("iphoneos")
        else {
            return
        }
        throw rejection(
            .deviceBuild,
            bundleURL,
            "The app was built for a physical device; the iOS Simulator needs a simulator build."
        )
    }

    /// The single `.app` an extracted `.ipa` carries under `Payload/`.
    static func payloadApplication(in extraction: URL, archive: URL) throws -> URL {
        let payload = extraction.appendingPathComponent("Payload", isDirectory: true)
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: payload,
                includingPropertiesForKeys: [.isDirectoryKey]
            )
        } catch {
            throw rejection(.archiveWithoutApplication, archive, "The .ipa has no Payload folder.")
        }
        let applications = entries.filter { $0.pathExtension.lowercased() == "app" }
        guard applications.count == 1, let application = applications.first else {
            throw rejection(
                .archiveWithoutApplication,
                archive,
                "The .ipa must hold exactly one .app under Payload/."
            )
        }
        return application
    }

    static func unreadableArchive(_ archive: URL, nativeError: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The .ipa could not be extracted.",
            details: [
                .init(key: "reason", value: Reason.unreadableArchive.rawValue),
                .init(key: "bundlePath", value: archive.path),
                .init(key: "nativeError", value: String(nativeError.prefix(4_096))),
            ]
        )
    }

    static func makeExtractionDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-ipa-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    static func removeExtractionDirectory(_ directory: URL) {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "IPA extraction cleanup failed path=\(directory.path, privacy: .private) error=\(error: error)"
            )
        }
    }

    /// The bundle's `CFBundleIdentifier`, or nil when Info.plist cannot say.
    static func bundleIdentifier(of bundleURL: URL) -> String? {
        guard let identifier = info(of: bundleURL)?["CFBundleIdentifier"] as? String,
              !identifier.isEmpty
        else { return nil }
        return identifier
    }

    private static func info(of bundleURL: URL) -> [String: Any]? {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        do {
            let data = try Data(contentsOf: plistURL)
            return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        } catch {
            IOSSimulatorLog.runtime.debug(
                "App Info.plist unreadable path=\(plistURL.path, privacy: .private) error=\(error: error)"
            )
            return nil
        }
    }

    private static func supportedPlatforms(of bundleURL: URL) -> Set<String> {
        // Without Info.plist the platform check is left to simctl.
        guard let info = info(of: bundleURL) else { return [] }
        var platforms = Set(((info["CFBundleSupportedPlatforms"] as? [String]) ?? []).map { $0.lowercased() })
        if let platform = info["DTPlatformName"] as? String {
            platforms.insert(platform.lowercased())
        }
        return platforms
    }

    private static func rejection(_ reason: Reason, _ url: URL, _ message: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: message,
            details: [
                .init(key: "reason", value: reason.rawValue),
                .init(key: "bundlePath", value: url.path),
            ]
        )
    }
}

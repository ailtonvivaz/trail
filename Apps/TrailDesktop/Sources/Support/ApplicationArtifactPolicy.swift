import Foundation
import UniformTypeIdentifiers

enum ApplicationArtifactPolicyError: Error, Sendable {
    case invalidSelectionCount(Int)
    case metadataUnavailable(URL)
    case unsupportedExtension(URL, expectedExtension: String)
    case expectedDirectory(URL)
    case expectedRegularFile(URL)

    var localizationKey: LocalizedStringResource {
        switch self {
        case .invalidSelectionCount:
            "application.install.error.single_artifact"
        case .metadataUnavailable:
            "application.install.error.artifact_unavailable"
        case .unsupportedExtension:
            "application.install.error.unsupported_artifact"
        case .expectedDirectory:
            "application.install.error.expected_app_bundle"
        case let .expectedRegularFile(url):
            url.pathExtension.caseInsensitiveCompare("ipa") == .orderedSame
                ? "application.install.error.expected_ipa_file"
                : "application.install.error.expected_apk_file"
        }
    }

    var technicalCode: String {
        switch self {
        case .invalidSelectionCount:
            "application_artifact_selection_count"
        case .metadataUnavailable:
            "application_artifact_metadata_unavailable"
        case .unsupportedExtension:
            "application_artifact_extension_unsupported"
        case .expectedDirectory:
            "application_artifact_expected_directory"
        case .expectedRegularFile:
            "application_artifact_expected_regular_file"
        }
    }
}

enum ApplicationArtifactPolicy {
    static func resolve(
        _ candidates: [URL],
        for platform: DesktopDevicePlatform
    ) throws -> URL {
        guard candidates.count == 1, let candidate = candidates.first else {
            throw ApplicationArtifactPolicyError.invalidSelectionCount(candidates.count)
        }

        return try validate(candidate, for: platform)
    }

    static func validate(
        _ candidate: URL,
        for platform: DesktopDevicePlatform
    ) throws -> URL {
        let rules = rules(for: platform)
        guard let rule = rules.first(where: {
            candidate.pathExtension.caseInsensitiveCompare($0.pathExtension) == .orderedSame
        }) else {
            throw ApplicationArtifactPolicyError.unsupportedExtension(
                candidate,
                expectedExtension: rules.map(\.pathExtension).joined(separator: ", ")
            )
        }

        let values: URLResourceValues
        do {
            values = try candidate.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        } catch {
            throw ApplicationArtifactPolicyError.metadataUnavailable(candidate)
        }

        switch rule.kind {
        case .directory:
            guard values.isDirectory == true else {
                throw ApplicationArtifactPolicyError.expectedDirectory(candidate)
            }
        case .regularFile:
            guard values.isRegularFile == true else {
                throw ApplicationArtifactPolicyError.expectedRegularFile(candidate)
            }
        }

        return candidate.standardizedFileURL
    }

    /// What the file picker offers: a `.app` is a package, so it needs its own type.
    static func contentTypes(for platform: DesktopDevicePlatform) -> [UTType] {
        rules(for: platform).map { rule in
            switch rule.kind {
            case .directory: .applicationBundle
            case .regularFile: UTType(filenameExtension: rule.pathExtension) ?? .data
            }
        }
    }

    /// The extensions a device takes, as the drop hint shows them (".app, .ipa").
    static func displayExtensions(for platform: DesktopDevicePlatform) -> String {
        rules(for: platform).map { ".\($0.pathExtension)" }.joined(separator: ", ")
    }
}

private extension ApplicationArtifactPolicy {
    enum ArtifactKind {
        case directory
        case regularFile
    }

    struct ArtifactRule {
        let pathExtension: String
        let kind: ArtifactKind
    }

    /// The daemon unpacks an `.ipa` and refuses a device-only build with its own reason.
    static func rules(for platform: DesktopDevicePlatform) -> [ArtifactRule] {
        switch platform {
        case .iOS:
            [
                ArtifactRule(pathExtension: "app", kind: .directory),
                ArtifactRule(pathExtension: "ipa", kind: .regularFile),
            ]
        case .android:
            [ArtifactRule(pathExtension: "apk", kind: .regularFile)]
        }
    }
}

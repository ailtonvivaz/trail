import Foundation
import TrailRuntime

public struct AndroidRunnerArtifactIdentities: Codable, Sendable, Hashable {
    public static let approved = Self(
        applicationID: "app.vivaz.trail.runner",
        instrumentationRunner: "app.vivaz.trail.runner.TrailRunnerInstrumentation",
        metadataProviderAuthority: "app.vivaz.trail.runner.metadata",
        protocolMajor: Int(AndroidRunnerPrivateProtocol.version.major),
        protocolMinor: Int(AndroidRunnerPrivateProtocol.version.minor),
    )

    public let applicationID: String
    public let instrumentationRunner: String
    public let metadataProviderAuthority: String
    public let protocolMajor: Int
    public let protocolMinor: Int

    public init(
        applicationID: String,
        instrumentationRunner: String,
        metadataProviderAuthority: String,
        protocolMajor: Int,
        protocolMinor: Int,
    ) {
        self.applicationID = applicationID
        self.instrumentationRunner = instrumentationRunner
        self.metadataProviderAuthority = metadataProviderAuthority
        self.protocolMajor = protocolMajor
        self.protocolMinor = protocolMinor
    }
}

/// Sidecar emitted by the explicit Android Runner packaging task.
///
/// It belongs beside the APK and is consumed by Swift; building it is never a side effect of
/// `swift build` or Session creation.
public struct AndroidRunnerArtifactManifest: Codable, Sendable, Hashable {
    public static let currentFormatVersion = 1

    public let formatVersion: Int
    public let artifactGeneration: String
    public let buildIdentity: String
    public let applicationID: String
    public let instrumentationRunner: String
    public let metadataProviderAuthority: String
    public let protocolMajor: Int
    public let protocolMinor: Int
    public let versionCode: Int
    public let versionName: String
    public let apk: String
    public let apkSHA256: String

    public init(
        formatVersion: Int = AndroidRunnerArtifactManifest.currentFormatVersion,
        artifactGeneration: String,
        buildIdentity: String,
        applicationID: String,
        instrumentationRunner: String,
        metadataProviderAuthority: String,
        protocolMajor: Int,
        protocolMinor: Int,
        versionCode: Int,
        versionName: String,
        apk: String,
        apkSHA256: String,
    ) {
        self.formatVersion = formatVersion
        self.artifactGeneration = artifactGeneration
        self.buildIdentity = buildIdentity
        self.applicationID = applicationID
        self.instrumentationRunner = instrumentationRunner
        self.metadataProviderAuthority = metadataProviderAuthority
        self.protocolMajor = protocolMajor
        self.protocolMinor = protocolMinor
        self.versionCode = versionCode
        self.versionName = versionName
        self.apk = apk
        self.apkSHA256 = apkSHA256
    }
}

public enum AndroidRunnerArtifactSourceKind: String, Sendable, Hashable {
    case explicitDevelopment
    case packaged
}

public struct AndroidRunnerArtifactSource: Sendable, Hashable {
    public let rootDirectory: URL
    public let kind: AndroidRunnerArtifactSourceKind
    /// The Gradle project that produced a development artifact. When set, an artifact older than
    /// any of the project's build inputs is stale and is never installed or reused: the daemon
    /// does not run Gradle, so a Kotlin change without `packageRunnerArtifact` used to ship the
    /// previous APK under the previous identity, and the device kept the old Runner.
    public let sourceProject: URL?

    public init(
        rootDirectory: URL,
        kind: AndroidRunnerArtifactSourceKind,
        sourceProject: URL? = nil
    ) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.kind = kind
        self.sourceProject = sourceProject?.standardizedFileURL
    }
}

public struct AndroidRunnerArtifactInputs: Sendable, Hashable {
    public let cacheDirectory: URL
    public let sources: [AndroidRunnerArtifactSource]
    public let identities: AndroidRunnerArtifactIdentities

    public init(
        cacheDirectory: URL,
        sources: [AndroidRunnerArtifactSource],
        identities: AndroidRunnerArtifactIdentities = .approved,
    ) {
        self.cacheDirectory = cacheDirectory.standardizedFileURL
        self.sources = sources
        self.identities = identities
    }
}

public struct AndroidRunnerArtifact: Sendable, Hashable {
    public let rootDirectory: URL
    public let manifest: AndroidRunnerArtifactManifest
    public let cacheIdentity: String
    public let diagnostics: [SafeDiagnostic]

    public init(
        rootDirectory: URL,
        manifest: AndroidRunnerArtifactManifest,
        cacheIdentity: String,
        diagnostics: [SafeDiagnostic] = [],
    ) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.manifest = manifest
        self.cacheIdentity = cacheIdentity
        self.diagnostics = diagnostics
    }

    public var apkURL: URL {
        rootDirectory.appendingPathComponent(manifest.apk)
    }
}

public enum AndroidRunnerArtifactError: Error, Sendable, Hashable {
    case noUsableArtifact(SafeDiagnostic, rejected: [SafeDiagnostic])
    case cacheAdmissionFailed(SafeDiagnostic)

    public var diagnostic: SafeDiagnostic {
        switch self {
        case let .noUsableArtifact(diagnostic, _): diagnostic
        case let .cacheAdmissionFailed(diagnostic): diagnostic
        }
    }

    public var trailError: TrailError {
        TrailError(
            code: .runnerBuildFailed,
            message: diagnostic.message,
            details: diagnostic.fields.map {
                TrailErrorDetail(key: $0.key, value: $0.value)
            }
        )
    }
}

extension AndroidRunnerArtifactError: CustomStringConvertible {
    public var description: String { diagnostic.message }
}

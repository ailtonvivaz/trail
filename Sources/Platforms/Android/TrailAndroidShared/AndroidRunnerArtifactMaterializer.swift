import Foundation
import TrailRuntime

public protocol AndroidRunnerArtifactMaterializing: Sendable {
    func materialize(inputs: AndroidRunnerArtifactInputs) async throws -> AndroidRunnerArtifact
}

/// Admits an explicitly produced Runner APK into an immutable, content-addressed local cache.
///
/// Selection and publication are intentionally independent of Gradle. Release packaging supplies
/// a packaged source; development tooling may supply an explicit build output after invoking the
/// wrapper itself.
public actor AndroidRunnerArtifactMaterializer: AndroidRunnerArtifactMaterializing {
    private var flights: [String: Task<AndroidRunnerArtifact, any Error>] = [:]

    public init() {}

    public func materialize(inputs: AndroidRunnerArtifactInputs) async throws
        -> AndroidRunnerArtifact
    {
        let selection = try Self.selectCandidate(inputs: inputs)
        let cacheIdentity = Self.cacheIdentity(for: selection.manifest)
        if let flight = flights[cacheIdentity] {
            return try await flight.value
        }

        let task = Task {
            try Self.publish(
                selection: selection,
                cacheDirectory: inputs.cacheDirectory,
                cacheIdentity: cacheIdentity,
                identities: inputs.identities
            )
        }
        flights[cacheIdentity] = task
        defer { flights.removeValue(forKey: cacheIdentity) }
        return try await task.value
    }

    private struct Candidate: Sendable {
        let root: URL
        let manifestURL: URL
        let manifest: AndroidRunnerArtifactManifest
        let priority: Int
        let diagnostics: [SafeDiagnostic]
    }

    private static func selectCandidate(inputs: AndroidRunnerArtifactInputs) throws -> Candidate {
        var valid: [Candidate] = []
        var diagnostics: [SafeDiagnostic] = []
        var staleDiagnostic: SafeDiagnostic?
        let decoder = JSONDecoder()

        for (priority, source) in inputs.sources.enumerated() {
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(
                atPath: source.rootDirectory.path,
                isDirectory: &isDirectory
            ) else {
                continue
            }
            guard isDirectory.boolValue else {
                diagnostics.append(
                    SafeDiagnostic(
                        code: "android_runner_artifact_source_not_directory",
                        message: "An Android Runner artifact source is not a directory.",
                        fields: [.init(key: "sourceKind", value: source.kind.rawValue)]
                    )
                )
                continue
            }

            let entries: [URL]
            do {
                entries = try FileManager.default.contentsOfDirectory(
                    at: source.rootDirectory,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                diagnostics.append(
                    SafeDiagnostic(
                        code: "android_runner_artifact_source_unreadable",
                        message: "An Android Runner artifact source could not be read.",
                        fields: [.init(key: "sourceKind", value: source.kind.rawValue)]
                    )
                )
                continue
            }

            for manifestURL in entries
                .filter({ $0.lastPathComponent.hasSuffix(".manifest.json") })
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            {
                do {
                    let manifest = try decoder.decode(
                        AndroidRunnerArtifactManifest.self,
                        from: Data(contentsOf: manifestURL)
                    )
                    let apkURL = try validate(
                        manifest: manifest,
                        root: source.rootDirectory,
                        identities: inputs.identities
                    )
                    let actualDigest = try AndroidRunnerArtifactDigest.hexDigest(ofFile: apkURL)
                    guard actualDigest == manifest.apkSHA256.lowercased() else {
                        throw CandidateValidationError.checksumMismatch
                    }
                    if let project = source.sourceProject,
                       let builtAt = try? manifestURL.resourceValues(
                           forKeys: [.contentModificationDateKey]
                       ).contentModificationDate,
                       let newer = AndroidRunnerSourceFreshness.staleInput(
                           in: project,
                           builtAt: builtAt,
                           artifactGeneration: manifest.artifactGeneration
                       )
                    {
                        // Not a broken candidate: an honest one for sources that moved on.
                        // Installing it would reuse the Runner the device already has.
                        let stale = SafeDiagnostic(
                            code: "android_runner_artifact_stale",
                            message: "The Android Runner APK is older than its sources; rebuild it before Trail installs it.",
                            fields: [
                                .init(key: "reason", value: "artifact_stale"),
                                .init(key: "sourceKind", value: source.kind.rawValue),
                                .init(key: "changedInput", value: newer.relativePath),
                                .init(key: "remediation", value: AndroidRunnerSourceFreshness.remediation),
                            ]
                        )
                        diagnostics.append(stale)
                        staleDiagnostic = staleDiagnostic ?? stale
                        continue
                    }
                    valid.append(
                        Candidate(
                            root: source.rootDirectory,
                            manifestURL: manifestURL,
                            manifest: manifest,
                            priority: priority,
                            diagnostics: []
                        )
                    )
                } catch {
                    diagnostics.append(
                        SafeDiagnostic(
                            code: "android_runner_artifact_candidate_rejected",
                            message: "An Android Runner artifact candidate was rejected.",
                            fields: [
                                .init(key: "sourceKind", value: source.kind.rawValue),
                                .init(key: "manifest", value: manifestURL.lastPathComponent),
                                .init(key: "causeType", value: String(reflecting: type(of: error))),
                            ]
                        )
                    )
                }
            }
        }

        guard let selected = valid.sorted(by: candidatePreferred).first else {
            if let staleDiagnostic {
                throw AndroidRunnerArtifactError.noUsableArtifact(staleDiagnostic, rejected: diagnostics)
            }
            throw AndroidRunnerArtifactError.noUsableArtifact(
                SafeDiagnostic(
                    code: "android_runner_artifact_unavailable",
                    message: "No usable packaged or explicitly built Android Runner APK was found.",
                    fields: [.init(key: "sourceCount", value: String(inputs.sources.count))]
                ),
                rejected: diagnostics
            )
        }
        return Candidate(
            root: selected.root,
            manifestURL: selected.manifestURL,
            manifest: selected.manifest,
            priority: selected.priority,
            diagnostics: diagnostics
        )
    }

    private static func candidatePreferred(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        if lhs.manifest.versionCode != rhs.manifest.versionCode {
            return lhs.manifest.versionCode > rhs.manifest.versionCode
        }
        if lhs.priority != rhs.priority {
            return lhs.priority < rhs.priority
        }
        return lhs.manifest.buildIdentity < rhs.manifest.buildIdentity
    }

    private enum CandidateValidationError: Error {
        case invalidManifest
        case invalidIdentity
        case unsafeAPKPath
        case missingAPK
        case checksumMismatch
    }

    @discardableResult
    private static func validate(
        manifest: AndroidRunnerArtifactManifest,
        root: URL,
        identities: AndroidRunnerArtifactIdentities
    ) throws -> URL {
        guard manifest.formatVersion == AndroidRunnerArtifactManifest.currentFormatVersion,
              manifest.versionCode > 0,
              !manifest.versionName.isEmpty,
              !manifest.artifactGeneration.isEmpty,
              !manifest.buildIdentity.isEmpty,
              manifest.apkSHA256.count == 64,
              manifest.apkSHA256.allSatisfy({ $0.isHexDigit })
        else {
            throw CandidateValidationError.invalidManifest
        }
        guard manifest.applicationID == identities.applicationID,
              manifest.instrumentationRunner == identities.instrumentationRunner,
              manifest.metadataProviderAuthority == identities.metadataProviderAuthority,
              manifest.protocolMajor == identities.protocolMajor,
              manifest.protocolMinor == identities.protocolMinor
        else {
            throw CandidateValidationError.invalidIdentity
        }

        let standardizedRoot = root.standardizedFileURL
        let apk = standardizedRoot.appendingPathComponent(manifest.apk).standardizedFileURL
        let rootPrefix = standardizedRoot.path.hasSuffix("/")
            ? standardizedRoot.path
            : standardizedRoot.path + "/"
        guard !manifest.apk.isEmpty,
              !manifest.apk.hasPrefix("/"),
              apk.path.hasPrefix(rootPrefix)
        else {
            throw CandidateValidationError.unsafeAPKPath
        }
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: apk.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else {
            throw CandidateValidationError.missingAPK
        }
        return apk
    }

    private static func cacheIdentity(for manifest: AndroidRunnerArtifactManifest) -> String {
        let canonical = [
            "android-runner-v1",
            manifest.apkSHA256.lowercased(),
            manifest.applicationID,
            manifest.instrumentationRunner,
            manifest.metadataProviderAuthority,
            String(manifest.protocolMajor),
            String(manifest.protocolMinor),
            String(manifest.versionCode),
            manifest.artifactGeneration,
            manifest.buildIdentity,
        ].joined(separator: "\u{0}")
        return AndroidRunnerArtifactDigest.hexDigest(of: Data(canonical.utf8))
    }

    private static func publish(
        selection: Candidate,
        cacheDirectory: URL,
        cacheIdentity: String,
        identities: AndroidRunnerArtifactIdentities
    ) throws -> AndroidRunnerArtifact {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: cacheDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let destination = cacheDirectory.appendingPathComponent(cacheIdentity, isDirectory: true)
            let publishedManifest = canonicalManifest(selection.manifest)
            if fileManager.fileExists(atPath: destination.path) {
                return try validatePublished(
                    at: destination,
                    expectedManifest: publishedManifest,
                    cacheIdentity: cacheIdentity,
                    identities: identities,
                    diagnostics: selection.diagnostics
                )
            }

            let stagingRoot = cacheDirectory.appendingPathComponent(".staging", isDirectory: true)
            try fileManager.createDirectory(
                at: stagingRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let staging = stagingRoot.appendingPathComponent(
                "\(cacheIdentity)-\(UUID().uuidString.lowercased())",
                isDirectory: true
            )
            try fileManager.createDirectory(
                at: staging,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            defer {
                if fileManager.fileExists(atPath: staging.path) {
                    do {
                        try fileManager.removeItem(at: staging)
                    } catch {
                        debugLog(
                            "Android Runner artifact staging cleanup failed; causeType=\(String(reflecting: type(of: error)))"
                        )
                    }
                }
            }

            let sourceAPK = selection.root.appendingPathComponent(selection.manifest.apk)
            let stagedAPK = staging.appendingPathComponent("runner.apk")
            try fileManager.copyItem(at: sourceAPK, to: stagedAPK)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(publishedManifest).write(
                to: staging.appendingPathComponent("manifest.json"),
                options: .atomic
            )

            _ = try validatePublished(
                at: staging,
                expectedManifest: publishedManifest,
                cacheIdentity: cacheIdentity,
                identities: identities,
                diagnostics: selection.diagnostics
            )
            do {
                try fileManager.moveItem(at: staging, to: destination)
            } catch {
                // Another process may have won publication. Its immutable entry must validate.
                if fileManager.fileExists(atPath: destination.path) {
                    return try validatePublished(
                        at: destination,
                        expectedManifest: publishedManifest,
                        cacheIdentity: cacheIdentity,
                        identities: identities,
                        diagnostics: selection.diagnostics
                    )
                }
                throw error
            }
            return try validatePublished(
                at: destination,
                expectedManifest: publishedManifest,
                cacheIdentity: cacheIdentity,
                identities: identities,
                diagnostics: selection.diagnostics
            )
        } catch let error as AndroidRunnerArtifactError {
            throw error
        } catch {
            throw AndroidRunnerArtifactError.cacheAdmissionFailed(
                SafeDiagnostic(
                    code: "android_runner_artifact_cache_admission_failed",
                    message: "The Android Runner APK could not be admitted to the local cache.",
                    fields: [.init(key: "causeType", value: String(reflecting: type(of: error)))]
                )
            )
        }
    }

    private static func canonicalManifest(
        _ manifest: AndroidRunnerArtifactManifest
    ) -> AndroidRunnerArtifactManifest {
        AndroidRunnerArtifactManifest(
            formatVersion: manifest.formatVersion,
            artifactGeneration: manifest.artifactGeneration,
            buildIdentity: manifest.buildIdentity,
            applicationID: manifest.applicationID,
            instrumentationRunner: manifest.instrumentationRunner,
            metadataProviderAuthority: manifest.metadataProviderAuthority,
            protocolMajor: manifest.protocolMajor,
            protocolMinor: manifest.protocolMinor,
            versionCode: manifest.versionCode,
            versionName: manifest.versionName,
            apk: "runner.apk",
            apkSHA256: manifest.apkSHA256.lowercased()
        )
    }

    private static func debugLog(_ message: String) {
        AndroidLog.runnerArtifact.debug("\(message, privacy: .private)")
    }

    private static func validatePublished(
        at root: URL,
        expectedManifest: AndroidRunnerArtifactManifest,
        cacheIdentity: String,
        identities: AndroidRunnerArtifactIdentities,
        diagnostics: [SafeDiagnostic]
    ) throws -> AndroidRunnerArtifact {
        let manifestURL = root.appendingPathComponent("manifest.json")
        let manifest = try JSONDecoder().decode(
            AndroidRunnerArtifactManifest.self,
            from: Data(contentsOf: manifestURL)
        )
        guard manifest == expectedManifest else {
            throw AndroidRunnerArtifactError.cacheAdmissionFailed(
                SafeDiagnostic(
                    code: "android_runner_artifact_cache_identity_conflict",
                    message: "An Android Runner cache entry has conflicting metadata."
                )
            )
        }
        let apk = try validate(manifest: manifest, root: root, identities: identities)
        guard try AndroidRunnerArtifactDigest.hexDigest(ofFile: apk) == manifest.apkSHA256 else {
            throw AndroidRunnerArtifactError.cacheAdmissionFailed(
                SafeDiagnostic(
                    code: "android_runner_artifact_cache_integrity_failed",
                    message: "An Android Runner cache entry failed integrity validation."
                )
            )
        }
        return AndroidRunnerArtifact(
            rootDirectory: root,
            manifest: manifest,
            cacheIdentity: cacheIdentity,
            diagnostics: diagnostics
        )
    }
}

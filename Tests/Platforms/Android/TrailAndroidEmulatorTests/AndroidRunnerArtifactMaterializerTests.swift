import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Runner artifact materializer")
struct AndroidRunnerArtifactMaterializerTests {
    @Test("SHA-256 implementation matches standard vectors")
    func digestVectors() {
        #expect(
            AndroidRunnerArtifactDigest.hexDigest(of: Data())
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        #expect(
            AndroidRunnerArtifactDigest.hexDigest(of: Data("abc".utf8))
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    @Test("A packaged APK is copied to an immutable content-addressed cache")
    func publishesPackagedArtifact() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let packaged = fixture.root.appendingPathComponent("packaged", isDirectory: true)
        try fixture.writeArtifact(root: packaged, versionCode: 4, payload: "release-apk")

        let materializer = AndroidRunnerArtifactMaterializer()
        let inputs = AndroidRunnerArtifactInputs(
            cacheDirectory: fixture.cache,
            sources: [.init(rootDirectory: packaged, kind: .packaged)]
        )
        let first = try await materializer.materialize(inputs: inputs)
        let second = try await materializer.materialize(inputs: inputs)

        #expect(first == second)
        #expect(first.rootDirectory.deletingLastPathComponent() == fixture.cache)
        #expect(first.rootDirectory.lastPathComponent == first.cacheIdentity)
        #expect(first.apkURL.lastPathComponent == "runner.apk")
        #expect(try Data(contentsOf: first.apkURL) == Data("release-apk".utf8))
        #expect(first.manifest.versionCode == 4)
        #expect(FileManager.default.fileExists(atPath: first.rootDirectory.appendingPathComponent("manifest.json").path))
    }

    @Test("The highest version wins and equal versions prefer the explicit dev source")
    func deterministicSelection() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let development = fixture.root.appendingPathComponent("development", isDirectory: true)
        let packaged = fixture.root.appendingPathComponent("packaged", isDirectory: true)
        try fixture.writeArtifact(
            root: development,
            versionCode: 7,
            buildIdentity: "dev-build",
            payload: "dev"
        )
        try fixture.writeArtifact(
            root: packaged,
            versionCode: 7,
            buildIdentity: "packaged-build",
            payload: "packaged"
        )

        let artifact = try await AndroidRunnerArtifactMaterializer().materialize(
            inputs: AndroidRunnerArtifactInputs(
                cacheDirectory: fixture.cache,
                sources: [
                    .init(rootDirectory: development, kind: .explicitDevelopment),
                    .init(rootDirectory: packaged, kind: .packaged),
                ]
            )
        )

        #expect(artifact.manifest.buildIdentity == "dev-build")
        #expect(try Data(contentsOf: artifact.apkURL) == Data("dev".utf8))
    }

    @Test("Rejected sidecars remain safe diagnostics when another candidate is usable")
    func rejectedCandidateIsDiagnostic() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let source = fixture.root.appendingPathComponent("source", isDirectory: true)
        try fixture.writeArtifact(root: source, versionCode: 1, payload: "valid")
        try Data("not-json".utf8).write(
            to: source.appendingPathComponent("broken.manifest.json")
        )

        let artifact = try await AndroidRunnerArtifactMaterializer().materialize(
            inputs: AndroidRunnerArtifactInputs(
                cacheDirectory: fixture.cache,
                sources: [.init(rootDirectory: source, kind: .packaged)]
            )
        )

        #expect(artifact.diagnostics.map(\.code) == ["android_runner_artifact_candidate_rejected"])
        #expect(artifact.diagnostics[0].fields.contains { $0.key == "manifest" && $0.value == "broken.manifest.json" })
        #expect(!artifact.diagnostics[0].fields.contains { $0.value.contains(fixture.root.path) })
    }

    @Test("Checksum mismatch is rejected before cache admission")
    func rejectsChecksumMismatch() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let source = fixture.root.appendingPathComponent("source", isDirectory: true)
        try fixture.writeArtifact(
            root: source,
            versionCode: 1,
            payload: "bytes",
            digestOverride: String(repeating: "0", count: 64)
        )

        do {
            _ = try await AndroidRunnerArtifactMaterializer().materialize(
                inputs: AndroidRunnerArtifactInputs(
                    cacheDirectory: fixture.cache,
                    sources: [.init(rootDirectory: source, kind: .packaged)]
                )
            )
            Issue.record("Expected checksum mismatch to reject the artifact")
        } catch let error as AndroidRunnerArtifactError {
            #expect(error.diagnostic.code == "android_runner_artifact_unavailable")
            guard case let .noUsableArtifact(_, rejected) = error else {
                Issue.record("Expected unavailable artifact error")
                return
            }
            #expect(rejected.count == 1)
            #expect(rejected[0].code == "android_runner_artifact_candidate_rejected")
        }
    }

    @Test("A development APK older than a Runner source is stale and never installed")
    func staleDevelopmentArtifactIsRefused() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let project = fixture.root.appendingPathComponent("runner-project", isDirectory: true)
        let artifacts = project.appendingPathComponent("app/build/trail-artifacts", isDirectory: true)
        try fixture.writeArtifact(root: artifacts, versionCode: 1, payload: "old-apk")
        let manifest = artifacts.appendingPathComponent("trail-runner.manifest.json")
        try fixture.setModified(manifest, secondsAgo: 60)
        let kotlin = project.appendingPathComponent("app/src/main/kotlin/Runner.kt")
        try fixture.writeFile(kotlin, contents: "changed after the last package")

        do {
            _ = try await AndroidRunnerArtifactMaterializer().materialize(
                inputs: AndroidRunnerArtifactInputs(
                    cacheDirectory: fixture.cache,
                    sources: [
                        .init(rootDirectory: artifacts, kind: .explicitDevelopment, sourceProject: project),
                    ]
                )
            )
            Issue.record("Expected the stale development APK to be refused")
        } catch let error as AndroidRunnerArtifactError {
            #expect(error.diagnostic.code == "android_runner_artifact_stale")
            let trail = error.trailError
            #expect(trail.code == .runnerBuildFailed)
            #expect(trail.details.contains { $0.key == "changedInput" && $0.value == "app/src/main/kotlin/Runner.kt" })
            #expect(trail.details.contains { $0.key == "reason" && $0.value == "artifact_stale" })
            #expect(trail.details.contains { $0.key == "remediation" && $0.value.contains("packageRunnerArtifact") })
            #expect(!trail.details.contains { $0.value.contains(fixture.root.path) })
        }
    }

    @Test("A development APK packaged after its last source change is admitted")
    func freshDevelopmentArtifactIsAdmitted() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let project = fixture.root.appendingPathComponent("runner-project", isDirectory: true)
        let kotlin = project.appendingPathComponent("app/src/main/kotlin/Runner.kt")
        try fixture.writeFile(kotlin, contents: "source")
        try fixture.setModified(kotlin, secondsAgo: 60)
        let gradle = project.appendingPathComponent("app/build.gradle.kts")
        try fixture.writeFile(gradle, contents: "plugins {}")
        try fixture.setModified(gradle, secondsAgo: 60)
        let artifacts = project.appendingPathComponent("app/build/trail-artifacts", isDirectory: true)
        try fixture.writeArtifact(root: artifacts, versionCode: 1, payload: "fresh-apk")

        let artifact = try await AndroidRunnerArtifactMaterializer().materialize(
            inputs: AndroidRunnerArtifactInputs(
                cacheDirectory: fixture.cache,
                sources: [
                    .init(rootDirectory: artifacts, kind: .explicitDevelopment, sourceProject: project),
                ]
            )
        )
        #expect(try Data(contentsOf: artifact.apkURL) == Data("fresh-apk".utf8))
    }

    @Test("A touched source with the same content is not stale: Gradle would not rebuild it")
    func touchedButUnchangedIsFresh() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let project = fixture.root.appendingPathComponent("runner-project", isDirectory: true)
        try fixture.writeFile(project.appendingPathComponent("app/src/main/kotlin/Runner.kt"), contents: "source")
        try fixture.writeFile(project.appendingPathComponent("app/build.gradle.kts"), contents: "plugins {}")
        // Gradle hashes the sorted UTF-8 paths and contents with big-endian length prefixes.
        // Keep this vector independent of the Swift implementation that checks freshness.
        let generation = "sha256-fdc60ffae34bbc6fab28c835cb2f5fe0ebe6731f7d9c08b6f6b9aeb3cdf3cff8"
        let fingerprint = try #require(AndroidRunnerSourceFreshness.fingerprint(
            of: AndroidRunnerSourceFreshness.inputFiles(in: project)
        ))
        #expect("sha256-\(fingerprint)" == generation)
        let artifacts = project.appendingPathComponent("app/build/trail-artifacts", isDirectory: true)
        try fixture.writeArtifact(root: artifacts, versionCode: 1, payload: "apk", artifactGeneration: generation)
        try fixture.setModified(artifacts.appendingPathComponent("trail-runner.manifest.json"), secondsAgo: 60)
        // A checkout or `touch`: newer time, same bytes.
        try fixture.writeFile(project.appendingPathComponent("app/src/main/kotlin/Runner.kt"), contents: "source")

        let artifact = try await AndroidRunnerArtifactMaterializer().materialize(
            inputs: AndroidRunnerArtifactInputs(
                cacheDirectory: fixture.cache,
                sources: [.init(rootDirectory: artifacts, kind: .explicitDevelopment, sourceProject: project)]
            )
        )
        #expect(try Data(contentsOf: artifact.apkURL) == Data("apk".utf8))
    }

    private static let project = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("android", isDirectory: true)
    private static let manifestURL = project.appendingPathComponent("app/build/trail-artifacts/trail-runner-android.manifest.json")

    @Test("The fingerprint matches the APK built from this tree",
          .enabled(if: FileManager.default.fileExists(atPath: AndroidRunnerArtifactMaterializerTests.manifestURL.path)))
    func fingerprintMatchesGradle() throws {
        let project = Self.project
        let manifestURL = Self.manifestURL
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(AndroidRunnerArtifactManifest.self, from: data)
        // An untracked local build made before the sources last changed says nothing about the algorithm:
        // the product reports it stale (`staleInput`) and the fix is a rebuild, not this test.
        let builtAt = (try? manifestURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast
        guard AndroidRunnerSourceFreshness.staleInput(
            in: project, builtAt: builtAt, artifactGeneration: manifest.artifactGeneration
        ) == nil else { return }
        let fingerprint = try #require(AndroidRunnerSourceFreshness.fingerprint(
            of: AndroidRunnerSourceFreshness.inputFiles(in: project)
        ))
        #expect("sha256-\(fingerprint)" == manifest.artifactGeneration)
    }

    @Test("A stale development APK yields to a usable packaged one, and says why")
    func staleDevelopmentArtifactFallsBackToPackaged() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let project = fixture.root.appendingPathComponent("runner-project", isDirectory: true)
        let artifacts = project.appendingPathComponent("app/build/trail-artifacts", isDirectory: true)
        try fixture.writeArtifact(root: artifacts, versionCode: 1, buildIdentity: "dev", payload: "dev")
        try fixture.setModified(artifacts.appendingPathComponent("trail-runner.manifest.json"), secondsAgo: 60)
        try fixture.writeFile(project.appendingPathComponent("build.gradle.kts"), contents: "changed")
        let packaged = fixture.root.appendingPathComponent("packaged", isDirectory: true)
        try fixture.writeArtifact(root: packaged, versionCode: 1, buildIdentity: "packaged", payload: "packaged")

        let artifact = try await AndroidRunnerArtifactMaterializer().materialize(
            inputs: AndroidRunnerArtifactInputs(
                cacheDirectory: fixture.cache,
                sources: [
                    .init(rootDirectory: artifacts, kind: .explicitDevelopment, sourceProject: project),
                    .init(rootDirectory: packaged, kind: .packaged),
                ]
            )
        )
        #expect(artifact.manifest.buildIdentity == "packaged")
        #expect(artifact.diagnostics.map(\.code) == ["android_runner_artifact_stale"])
    }

    @Test("Only the conventional Gradle output has known sources")
    func developmentSourceProjectFollowsGradleLayout() {
        let home = URL(fileURLWithPath: "/tmp/trail-home", isDirectory: true)
        let conventional = AndroidEmulatorConfiguration(
            dataDirectory: home,
            developmentArtifactDirectory: URL(fileURLWithPath: "/src/runners/android/app/build/trail-artifacts"),
            packagedArtifactDirectory: URL(fileURLWithPath: "/src/runners/android/Artifacts")
        )
        #expect(conventional.developmentSourceProject?.path == "/src/runners/android")
        let elsewhere = AndroidEmulatorConfiguration(
            dataDirectory: home,
            developmentArtifactDirectory: URL(fileURLWithPath: "/somewhere/apks"),
            packagedArtifactDirectory: URL(fileURLWithPath: "/src/runners/android/Artifacts")
        )
        #expect(elsewhere.developmentSourceProject == nil)
    }

    @Test("Artifact failures preserve their safe diagnostic at the Trail boundary")
    func artifactFailurePreservesDiagnostic() {
        let error = AndroidRunnerArtifactError.noUsableArtifact(
            SafeDiagnostic(
                code: "android_runner_artifact_unavailable",
                message: "No usable Android Runner artifact was found.",
                fields: [.init(key: "sourceCount", value: "2")]
            ),
            rejected: []
        ).trailError

        #expect(error.code == .runnerBuildFailed)
        #expect(!error.retryable)
        #expect(error.message == "No usable Android Runner artifact was found.")
        #expect(error.details == [.init(key: "sourceCount", value: "2")])
    }
}

private final class ArtifactFixture: @unchecked Sendable {
    let root: URL
    let cache: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-artifact-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        cache = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func writeArtifact(
        root: URL,
        versionCode: Int,
        buildIdentity: String = "build",
        payload: String,
        digestOverride: String? = nil,
        artifactGeneration: String? = nil
    ) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let apk = root.appendingPathComponent("trail-runner.apk")
        let bytes = Data(payload.utf8)
        try bytes.write(to: apk)
        let manifest = AndroidRunnerArtifactManifest(
            artifactGeneration: artifactGeneration ?? "generation-\(versionCode)-\(buildIdentity)",
            buildIdentity: buildIdentity,
            applicationID: AndroidRunnerArtifactIdentities.approved.applicationID,
            instrumentationRunner: AndroidRunnerArtifactIdentities.approved.instrumentationRunner,
            metadataProviderAuthority: AndroidRunnerArtifactIdentities.approved.metadataProviderAuthority,
            protocolMajor: AndroidRunnerArtifactIdentities.approved.protocolMajor,
            protocolMinor: AndroidRunnerArtifactIdentities.approved.protocolMinor,
            versionCode: versionCode,
            versionName: "1.0.\(versionCode)",
            apk: apk.lastPathComponent,
            apkSHA256: digestOverride ?? AndroidRunnerArtifactDigest.hexDigest(of: bytes)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(
            to: root.appendingPathComponent("trail-runner.manifest.json")
        )
    }

    func writeFile(_ url: URL, contents: String) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url)
    }

    func setModified(_ url: URL, secondsAgo: TimeInterval) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-secondsAgo)],
            ofItemAtPath: url.path
        )
    }

    func remove() {
        do {
            try FileManager.default.removeItem(at: root)
        } catch {
            Issue.record("Could not remove Android Runner artifact fixture: \(error)")
        }
    }
}

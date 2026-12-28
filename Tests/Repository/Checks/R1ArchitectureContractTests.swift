import Foundation
import Testing

@Suite("Foundation architecture contracts")
struct R1ArchitectureContractTests {
    @Test("Android R6-E owns authenticated Runtime Output and Input through one Kotlin Runner")
    func androidRunnerSessionBoundary() throws {
        let repository = ContractRepository(testFilePath: #filePath)
        let contract = try repository.read("Contracts/platforms/android-runner.yaml")
        let package = "app.vivaz.trail.runner"

        #expect(
            try capture(#"(?m)^status:\s*(\S+)\s*$"#, in: contract)
                == "runtime-input"
        )
        #expect(try capture(#"(?m)^platform:\s*(\S+)\s*$"#, in: contract) == "android")
        #expect(
            try capture(#"(?m)^implementationLanguage:\s*(\S+)\s*$"#, in: contract)
                == "kotlin",
            "The future Trail Runner Android must remain Kotlin-first."
        )
        #expect(contract.contains("visibleApplication:\n  name: Trail Helper\n  package: \(package)"))
        #expect(
            contract.contains(
                "instrumentation:\n    package: \(package)\n    visibility: internal"
            ),
            "Instrumentation must remain internal to the single Trail Runner application."
        )
        #expect(
            contract.contains(
                "metadataProvider:\n    authority: \(package).metadata\n    process: \":metadata\"\n    visibility: internal"
            ),
            "Metadata must remain an internal provider/process of Trail Runner."
        )
        let packages = captures(#"(?m)^\s+package:\s*(\S+)\s*$"#, in: contract)
            .compactMap(\.first)
        #expect(packages == [package, package], "Android must reserve one package identity.")
        #expect(contract.contains("publicOwner: trail-android-runner"))
        #expect(contract.contains("forbiddenInR6E:"))
        #expect(contract.contains("- placeholder-adapter"))
        #expect(contract.contains("- placeholder-apk"))
        #expect(contract.contains("- screen-geometry-over-authenticated-runner"))
        #expect(contract.contains("- binary-screenshot-over-adb-exec-out"))
        #expect(contract.contains("- app-scoped-perception-over-authenticated-runner"))
        #expect(contract.contains("- sensitive-content-redaction-before-serialization"))
        #expect(contract.contains("- bounded-deterministic-perception"))
        #expect(contract.contains("- complete-r3-input-union-over-authenticated-runner"))
        #expect(contract.contains("- action-ack-after-successful-dispatch"))
        #expect(contract.contains("- no-action-retry-or-runner-deduplication-cache"))
        #expect(contract.contains("- stream"))
        #expect(contract.contains("- android-tools"))
        #expect(contract.contains("source: android/Protocol/runner-protocol.yaml"))

        let adapter = try repository.read("rust/crates/trail-android-emulator/src/lib.rs")
        #expect(!adapter.isEmpty, "The Android provider owns the Runner's Session.")

        let runnerDirectory = repository.url("android")
        #expect(
            FileManager.default.fileExists(atPath: runnerDirectory.path),
            "R6-E must contain the Android Runner project."
        )
        for requiredPath in [
            "android/gradlew",
            "android/app/build.gradle.kts",
            "android/app/src/main/AndroidManifest.xml",
            "android/Protocol/runner-protocol.yaml",
        ] {
            #expect(
                FileManager.default.fileExists(atPath: repository.url(requiredPath).path),
                "Android Runner is missing required path \(requiredPath)."
            )
        }
        let runnerSources = try repository.swiftFiles(under: runnerDirectory)
        #expect(
            runnerSources.isEmpty,
            "The Android Runner is Kotlin/Gradle and must not contain a parallel Swift target."
        )
    }

    @Test("Public protocol agrees across REST, WebSocket, the daemon, clients and conformance checks")
    func publicProtocolDoesNotDrift() throws {
        let repository = ContractRepository(testFilePath: #filePath)
        let openAPI = try repository.read("Contracts/openapi.yaml")
        let webSocket = try repository.read("Contracts/websocket.yaml")
        let runtime = try repository.read("rust/crates/trail-api/src/version.rs")
        let rustClient = try repository.read("rust/crates/trail-client-models/src/basics/trail_client_models.rs")
        let client = try repository.read("Sources/Client/TrailClient/Models/TrailClientModels.swift")
        let infoVersion = #"(?m)^\s+version:\s*([0-9_]+)\.([0-9_]+)\.[0-9_]+\s*$"#
        let openAPIVersion = try version(pattern: infoVersion, in: openAPI)
        let webSocketVersion = try version(pattern: infoVersion, in: webSocket)
        let webSocketProtocol = try version(
            pattern: #"(?m)^\s+protocolVersion:\s*"([0-9_]+)\.([0-9_]+)"\s*$"#,
            in: webSocket
        )
        let runtimeVersion = try version(
            pattern: #"const CURRENT: Self = Self \{ major: ([0-9_]+), minor: ([0-9_]+) \}"#,
            in: runtime
        )
        let conformanceVersion = try version(
            pattern: #"const PROTOCOL_VERSION: &str = "([0-9_]+)\.([0-9_]+)";"#,
            in: try repository.read("rust/crates/trail-conformance/src/http.rs")
        )
        let clientVersion = try version(
            pattern: #"static let current = TrailProtocolVersion\s*\(major:\s*([0-9_]+),\s*minor:\s*([0-9_]+)\)"#,
            in: client
        )

        #expect(webSocketVersion == openAPIVersion)
        #expect(webSocketProtocol == openAPIVersion)
        #expect(runtimeVersion == openAPIVersion)
        // The Rust client takes its version from the daemon's instead of repeating the number.
        #expect(captures(
            #"const CURRENT: Self =\s*Self \{ major: trail_api::ProtocolVersion::CURRENT\.major, minor: trail_api::ProtocolVersion::CURRENT\.minor \}"#,
            in: rustClient
        ).count == 1)
        #expect(conformanceVersion == openAPIVersion)
        #expect(clientVersion == openAPIVersion)

        let minimum = try version(
            pattern: #"const MINIMUM: Self = Self \{ major: ([0-9_]+), minor: ([0-9_]+) \}"#,
            in: runtime
        )
        let contractMinimum = try version(
            pattern: #"(?m)^\s+remoteMinimumProtocolVersion:\s*"([0-9_]+)\.([0-9_]+)"\s*$"#,
            in: webSocket
        )
        let clientMinimum = try version(
            pattern: #"static let minimum = TrailProtocolVersion\s*\(major:\s*([0-9_]+),\s*minor:\s*([0-9_]+)\)"#,
            in: client
        )
        #expect(minimum == contractMinimum)
        #expect(clientMinimum == contractMinimum)
    }

    @Test("The daemon, the command line and the apps carry the version in VERSION")
    func oneProductVersion() throws {
        let repository = ContractRepository(testFilePath: #filePath)
        let version = try repository.read("VERSION").trimmingCharacters(in: .whitespacesAndNewlines)
        let hint: Comment = "Run scripts/sync-version.sh."
        #expect(try capture(#"(?m)^version = "([^"]+)"$"#, in: repository.read("rust/Cargo.toml")) == version, hint)
        #expect(try capture(#"name = "trail-cli"\nversion = "([^"]+)""#, in: repository.read("rust/Cargo.lock")) == version, hint)
        let swift = try repository.read("Sources/Core/TrailInstallation/TrailProductVersion+Current.swift")
        #expect(try capture(#"TrailProductVersion\("([^"]+)"\)"#, in: swift) == version, hint)
    }
}

private struct ContractRepository {
    let root: URL

    init(testFilePath: String) {
        root = URL(fileURLWithPath: testFilePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
    }

    func url(_ path: String) -> URL { root.appendingPathComponent(path).standardizedFileURL }

    func read(_ path: String) throws -> String {
        try String(contentsOf: url(path), encoding: .utf8)
    }

    func swiftFiles(under directory: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { throw ContractTestError.missing(directory.path) }
        return try enumerator.compactMap { entry in
            guard let url = entry as? URL, url.pathExtension == "swift",
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { return nil }
            return url
        }
    }
}

private struct ContractVersion: Equatable {
    let major: Int
    let minor: Int
}

private enum ContractTestError: Error {
    case missing(String)
    case invalidInteger(String)
}

private func captures(_ pattern: String, in source: String) -> [[String]] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(source.startIndex..<source.endIndex, in: source)
    return regex.matches(in: source, range: range).map { match in
        (1..<match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: source).map { String(source[$0]) }
        }
    }
}

private func capture(_ pattern: String, in source: String) throws -> String {
    try #require(captures(pattern, in: source).first?.first, "Missing contract pattern: \(pattern)")
}

private func integer(_ source: String) throws -> Int {
    guard let value = Int(source.replacingOccurrences(of: "_", with: ""))
    else { throw ContractTestError.invalidInteger(source) }
    return value
}

private func version(pattern: String, in source: String) throws -> ContractVersion {
    let values = try #require(captures(pattern, in: source).first)
    return ContractVersion(major: try integer(values[0]), minor: try integer(values[1]))
}

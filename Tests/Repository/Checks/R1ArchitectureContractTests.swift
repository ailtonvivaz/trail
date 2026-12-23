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
        #expect(contract.contains("publicOwner: TrailAndroidEmulator"))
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

        let adapterDirectory = repository.url("Sources/Platforms/Android/TrailAndroidEmulator")
        let adapterSources = try repository.swiftFiles(under: adapterDirectory)
        #expect(
            !adapterSources.isEmpty,
            "R6-E must contain a real TrailAndroidEmulator Session adapter."
        )
        let adapterSource = try adapterSources
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")
        #expect(
            adapterSource.contains("SessionAdapter"),
            "TrailAndroidEmulator must provide real Session lifecycle in R6-D."
        )
        #expect(
            adapterSource.contains("ScreenOutputConnection")
                && adapterSource.contains("PerceptionOutputConnection")
                && adapterSource.contains("InputConnection"),
            "TrailAndroidEmulator must expose the portable R2 Output and R3 Input capabilities in R6-E."
        )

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
        let manifest = try repository.read("Package.swift")
        #expect(manifest.contains("name: \"TrailAndroidEmulator\""))
        #expect(
            !manifest.contains("name: \"TrailRunnerAndroid\""),
            "The Kotlin Android Runner must not become a SwiftPM target."
        )
    }

    @Test("TrailRuntime imports only portable implementation-neutral modules")
    func runtimeImportBoundary() throws {
        let repository = ContractRepository(testFilePath: #filePath)
        let runtimeDirectory = repository.url("Sources/Core/TrailRuntime")
        let files = try repository.swiftFiles(under: runtimeDirectory)
        let allowed: Set<String> = [
            "Crypto", "DequeModule", "Foundation", "Synchronization", "TrailLogging",
            // Pure geometry on Foundation alone: the one fingertip layout the CLI/MCP and the Desktop mirror share.
            "TrailGestureGeometry",
            // Video clocks and the still-stretch rule on the standard library alone, shared by the recorder,
            // the exporter and playback.
            "TrailVideoTiming",
        ]
        var violations: [String] = []

        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for (lineIndex, line) in source.split(
                separator: "\n",
                omittingEmptySubsequences: false
            ).enumerated() {
                guard let module = importedModule(in: String(line)), !allowed.contains(module)
                else { continue }
                violations.append("\(file.lastPathComponent):\(lineIndex + 1) imports \(module)")
            }
        }

        #expect(!files.isEmpty, "TrailRuntime source discovery returned no files.")
        let violationReport = violations.joined(separator: "\n")
        #expect(
            violations.isEmpty,
            "TrailRuntime imported platform/Runner technology:\n\(violationReport)"
        )
    }

    @Test("Public protocol cannot drift across OpenAPI, Runtime, and Client")
    func publicProtocolDoesNotDrift() throws {
        let repository = ContractRepository(testFilePath: #filePath)
        let openAPI = try repository.read("Contracts/openapi.yaml")
        let runtime = try repository.read("Sources/Core/TrailRuntime/ProtocolVersion.swift")
        let client = try repository.read("Sources/Client/TrailClient/Models/TrailClientModels.swift")
        let openAPIVersion = try version(
            pattern: #"(?m)^\s+version:\s*([0-9_]+)\.([0-9_]+)\.[0-9_]+\s*$"#,
            in: openAPI
        )
        let runtimeVersion = try version(
            pattern: #"ProtocolVersion\s*\(major:\s*([0-9_]+),\s*minor:\s*([0-9_]+)\)"#,
            in: runtime
        )
        let clientVersion = try version(
            pattern: #"TrailProtocolVersion\s*\(major:\s*([0-9_]+),\s*minor:\s*([0-9_]+)\)"#,
            in: client
        )

        #expect(runtimeVersion == openAPIVersion)
        #expect(clientVersion == openAPIVersion)

        let minimum = try version(
            pattern: #"static let minimum = ProtocolVersion\s*\(major:\s*([0-9_]+),\s*minor:\s*([0-9_]+)\)"#,
            in: runtime
        )
        let contractMinimum = try version(
            pattern: #"(?m)^\s+remoteMinimumProtocolVersion:\s*"([0-9_]+)\.([0-9_]+)"\s*$"#,
            in: try repository.read("Contracts/websocket.yaml")
        )
        let clientMinimum = try version(
            pattern: #"static let minimum = TrailProtocolVersion\s*\(major:\s*([0-9_]+),\s*minor:\s*([0-9_]+)\)"#,
            in: client
        )
        #expect(minimum == contractMinimum)
        #expect(clientMinimum == contractMinimum)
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

private func importedModule(in line: String) -> String? {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard !trimmed.hasPrefix("//") else { return nil }
    let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
    guard let index = tokens.firstIndex(of: "import"), tokens.indices.contains(index + 1)
    else { return nil }
    return tokens[index + 1].split(whereSeparator: { $0 == "." || $0 == ";" }).first.map(String.init)
}

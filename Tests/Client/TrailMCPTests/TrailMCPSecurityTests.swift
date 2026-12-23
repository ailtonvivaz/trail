import Foundation
import MCP
import Testing
import TrailLogging
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP security boundaries")
struct TrailMCPSecurityTests {
    private static let forbiddenSchemaTerms = [
        "auth",
        "bearer",
        "credential",
        "token",
        "socket",
        "transport",
        "url",
    ]
    private static let forbiddenTopLevelArguments = [
        "auth",
        "authorization",
        "bearer",
        "credential",
        "token",
        "endpoint",
        "socket",
        "transport",
        "url",
        "path",
    ]

    @Test("schemas exclude infrastructure secrets and allow only domain paths")
    func schemasExcludeSensitiveProperties() {
        let definitions = definitions(client: FakeTrailMCPClient())
        let inputProperties = Set(
            definitions.flatMap { definition in
                schemaPropertyPaths(in: definition.tool.inputSchema).map { path in
                    SchemaPropertyReference(toolName: definition.tool.name, path: path)
                }
            }
        )
        let outputProperties = Set(
            definitions.flatMap { definition in
                definition.tool.outputSchema.map { schema in
                    schemaPropertyPaths(in: schema).map { path in
                        SchemaPropertyReference(toolName: definition.tool.name, path: path)
                    }
                } ?? []
            }
        )
        let properties = inputProperties.union(outputProperties)
        let secretViolations = properties.filter { property in
            let normalizedPath = property.path.lowercased()
            if property.toolName == "list_network_flows",
               property.path == "flows.url" || property.path == "events.url"
            {
                return false
            }
            // Which credential the lock screen asks for (pin, password, pattern), never its value.
            if property.toolName == "get_screen" || property.toolName == "take_screenshot",
               property.path == "protectedScreen.credential"
            {
                return false
            }
            // The URL the device opens (a deep link), not a Trail endpoint.
            if property.toolName == "open_url", property.path == "url" {
                return false
            }
            // The URL schemes an installed app declares it opens (`exampleapp`), not a Trail endpoint.
            if property.toolName == "get_app", property.path == "urlSchemes" {
                return false
            }
            // The Mac's camera permission state, not a credential.
            if property.toolName == "get_camera", property.path == "catalog.authorization" {
                return false
            }
            // A count of the target process's open sockets, not an endpoint or credential.
            if property.toolName == "sample_performance",
               property.path == "metrics.network.openSocketCount"
            {
                return false
            }
            // The script a JavaScript stack frame points at inside the app's bundle.
            if property.toolName == "get_logs", property.path == "entries.javascript.stack.url" {
                return false
            }
            // The same script reference in a crash's JavaScript frames.
            if property.toolName == "get_crash" || property.toolName == "list_crashes", property.path == "report.javascriptFrames.url" {
                return false
            }
            // How a physical device is plugged in (USB or network; lastTransport is the one it had when
            // last seen), not a Trail transport.
            if property.path.contains("physicalConnection.transports")
                || property.path.contains("physicalConnection.activeTransport")
                || property.path.hasSuffix("devices.lastTransport")
                || property.path.hasSuffix("device.lastTransport")
                // The brief list's `transport`: usb or wifi, how the physical device is plugged in.
                || property.path == "devices.transport"
            {
                return false
            }
            // The one-time links an agent asks for to add a device: short-lived secrets, answered only by
            // the call that makes them.
            if property.toolName == "invite_network_sharing_device", property.path == "url" {
                return false
            }
            if property.toolName == "pair_remote_client", property.path == "pairingSession.pairingUrl" {
                return false
            }
            // Saved deep links are app URLs the device opens.
            if ["list_deep_links", "save_deep_link", "delete_deep_link"].contains(property.toolName),
               property.path == "url" || property.path == "links.url"
            {
                return false
            }
            return Self.forbiddenSchemaTerms.contains(where: { normalizedPath.contains($0) })
        }
        let inputBoundaryViolations = inputProperties.filter { property in
            if property.path.split(separator: ".").last == "endpoint" {
                return true
            }
            guard property.path.lowercased().contains("path") else {
                return false
            }
            switch (property.toolName, property.path) {
            // A .trailcapture package the agent shows, exports or imports.
            case ("install_app", "path"), ("export_network_flows", "path"), ("transfer_capture", "path"),
                ("get_capture", "path"),
                // Where the diagnostics archive is written, and where it was: the file the user sends.
                ("export_diagnostics", "path"),
                // A .trail file the agent validates or runs (that extension only, ≤1 MiB).
                ("get_scenario", "path"), ("run_scenario", "path"),
                ("set_camera_source", "selection.source.path"),
                ("set_microphone", "path"), ("save_microphone_preset", "path"),
                ("set_network_proxy", "configuration.caCertificatePath"):
                return false
            default:
                return true
            }
        }
        let violations = secretViolations.union(inputBoundaryViolations)
            .map { "\($0.toolName):\($0.path)" }
            .sorted()

        #expect(!properties.isEmpty, "Schema property discovery returned no properties.")
        #expect(
            violations.isEmpty,
            "TrailMCP schemas expose forbidden properties: \(violations)",
        )
    }

    @Test("every object in input and output schemas is closed")
    func schemasAreClosed() {
        let definitions = definitions(client: FakeTrailMCPClient())
        let missingOutputSchemas = definitions.compactMap { definition in
            definition.tool.outputSchema == nil ? definition.tool.name : nil
        }
        // A batch step's key is the tool's name and its answer is that tool's, so these stay open;
        // ToolCallDecoder rejects unknown keys in each step.
        let allowedOpenObjects: Set<String> = [
            "run_batch.input$.properties.steps.items",
            "get_batch.output$.properties.result",
            "get_batch.output$.properties.steps.items",
        ]
        let openObjects = definitions.flatMap { definition in
            let schemas =
                [("input", definition.tool.inputSchema)]
                + (definition.tool.outputSchema.map { [("output", $0)] } ?? [])
            return schemas.flatMap { kind, schema in
                openObjectSchemaLocations(in: schema).map { location in
                    "\(definition.tool.name).\(kind)\(location)"
                }
            }
        }.filter { !allowedOpenObjects.contains($0) }

        #expect(
            missingOutputSchemas.isEmpty, "Tools without output schemas: \(missingOutputSchemas)")
        #expect(openObjects.isEmpty, "TrailMCP schemas contain open objects: \(openObjects)")
    }

    @Test("forbidden top-level arguments fail before product dispatch")
    func forbiddenTopLevelArgumentsNeverReachClient() async {
        let fake = FakeTrailMCPClient()
        let definitions = definitions(client: fake)

        for definition in definitions {
            for forbiddenField in Self.forbiddenTopLevelArguments {
                // A Capture package the agent reads is a legitimate `path` (see the path allowlist).
                if definition.tool.name == "get_capture", forbiddenField == "path" { continue }
                await #expect(throws: TrailMCPArgumentError.self) {
                    _ = try await definition.handler([
                        forbiddenField: .string("synthetic-secret"),
                    ])
                }
            }
        }

        #expect(await fake.invocations.isEmpty)
    }

    @Test("Trail client failures have no success-shaped structured content")
    func trailClientFailureIsPublicAndUnstructured() throws {
        let secret = "synthetic-bearer-token"
        let result = TrailMCPResult.failure(
            TrailClientError(
                code: .daemonUnavailable,
                message: "Daemon at /private/registry used \(secret).",
                retryable: true,
                correlationID: "safe-correlation",
                details: [.init(key: "authorization", value: secret)],
                causes: [.hostTransportUnavailable],
            ),
            toolName: "list_devices",
            logger: TrailLogger(.mcp, "tests"),
        )
        let encoded = try JSONEncoder().encode(result)
        let wire = try #require(String(data: encoded, encoding: .utf8))

        #expect(result.isError == true)
        #expect(result.structuredContent == nil)
        #expect(!wire.contains(secret))
        #expect(!wire.contains("/private/registry"))
        // daemon_unavailable carries its own next step, never the generic message.
        #expect(wire.contains("background service is not reachable"))
        #expect(!wire.contains("Trail could not complete the tool call."))
        #expect(wire.contains("daemon_unavailable"))
        let payload = try errorPayload(result)
        #expect(payload.retryable)
        #expect(payload.details == nil)
        #expect(!wire.contains("safe-correlation"))
        #expect(wire.contains("host_transport_unavailable"))
    }

    @Test("local validation failures are unstructured")
    func localFailuresAreUnstructured() {
        let logger = TrailLogger(.mcp, "tests")
        let results = [TrailMCPResult.failure(
            TrailMCPArgumentError(message: "Tool arguments are invalid."),
            toolName: "tap",
            logger: logger
        )]

        #expect(results.allSatisfy { $0.isError == true })
        #expect(results.allSatisfy { $0.structuredContent == nil })
    }

    @Test("source imports and direct package dependencies stay on the approved boundary")
    func dependencyBoundary() throws {
        let repository = SecurityContractRepository(testFilePath: #filePath)
        let sourceFiles = try repository.swiftFiles(under: "Sources/Client/TrailMCP")
        let imports = try Set(
            sourceFiles.flatMap { file in
                try importedModules(in: String(contentsOf: file, encoding: .utf8))
            })
        let expectedImports: Set<String> = [
            "Foundation",
            "Logging",
            "MCP",
            "ServiceLifecycle",
            "TrailClient",
            "TrailInstallation",
            "TrailLogging",
            "TrailToolCalls",
        ]
        let packageDependencies = try trailMCPDependencies(
            in: repository.read("Package.swift"),
        )
        let expectedDependencies: Set<String> = [
            "TrailClient",
            "TrailInstallation",
            "TrailLogging",
            "TrailToolCalls",
            "MCP",
            "Logging",
            "ServiceLifecycle",
        ]

        #expect(!sourceFiles.isEmpty, "TrailMCP source discovery returned no files.")
        #expect(
            imports == expectedImports,
            "TrailMCP import boundary drifted: \(setDifference(expectedImports, imports))",
        )
        #expect(
            packageDependencies == expectedDependencies,
            "TrailMCP direct dependencies drifted: \(setDifference(expectedDependencies, packageDependencies))",
        )
    }

    @Test("catalog excludes unrelated future product domains")
    func catalogExcludesFutureProductDomains() {
        let names = definitions(client: FakeTrailMCPClient()).map(\.tool.name)
        let excludedComponents: Set<String> = [
            "ai",
            "agent",
            "evidence",
            "map",
            "recording",
            "replay",
            // `scenario` left this list with the Scenario feature: Scenario files are
            // validated and run over MCP like over the CLI.
            "workspace",
        ]
        let violations = names.filter { name in
            let components = Set(name.split(separator: "_").map(String.init))
            return !excludedComponents.isDisjoint(with: components)
        }

        #expect(Set(names).count == names.count, "TrailMCP catalog contains duplicate names.")
        #expect(violations.isEmpty, "TrailMCP catalog exposes future domains: \(violations)")
    }

    private func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        TrailMCPToolCatalog.current(
            client: client,
            environmentDeviceID: nil,
            logger: TrailLogger(.mcp, "tests"),
        )
    }
}

private struct SchemaPropertyReference: Hashable {
    let toolName: String
    let path: String
}

private struct SecurityContractRepository {
    let root: URL

    init(testFilePath: String) {
        root =
            URL(fileURLWithPath: testFilePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func swiftFiles(under path: String) throws -> [URL] {
        let directory = root.appendingPathComponent(path, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
        ) else {
            throw SecurityContractError.missing(directory.path)
        }
        return try enumerator.compactMap { entry in
            guard let url = entry as? URL,
                url.pathExtension == "swift",
                try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { return nil }
            return url
        }
    }
}

private enum SecurityContractError: Error {
    case missing(String)
    case malformedTrailMCPDependencies
}

private func schemaPropertyPaths(
    in value: Value,
    prefix: [String] = []
) -> [String] {
    switch value {
    case .object(let fields):
        var paths: [String] = []
        if case .object(let properties)? = fields["properties"] {
            for (name, schema) in properties {
                let propertyPath = prefix + [name]
                paths.append(propertyPath.joined(separator: "."))
                paths.append(contentsOf: schemaPropertyPaths(in: schema, prefix: propertyPath))
            }
        }
        for (key, nested) in fields where key != "properties" {
            paths.append(contentsOf: schemaPropertyPaths(in: nested, prefix: prefix))
        }
        return paths
    case .array(let values):
        return values.flatMap { schemaPropertyPaths(in: $0, prefix: prefix) }
    default:
        return []
    }
}

private func openObjectSchemaLocations(
    in value: Value,
    location: String = "$"
) -> [String] {
    switch value {
    case .object(let fields):
        var openObjects: [String] = []
        let declaresObject = fields["type"] == .string("object") || fields["properties"] != nil
        let isCompositionRoot = fields["properties"] == nil
            && (fields["oneOf"] != nil || fields["anyOf"] != nil || fields["allOf"] != nil)
        if declaresObject,
           !isCompositionRoot,
           fields["additionalProperties"] != .bool(false)
        {
            openObjects.append(location)
        }
        for (key, nested) in fields {
            openObjects.append(
                contentsOf: openObjectSchemaLocations(
                    in: nested,
                    location: "\(location).\(key)"
                )
            )
        }
        return openObjects
    case .array(let values):
        return values.enumerated().flatMap { index, nested in
            openObjectSchemaLocations(in: nested, location: "\(location)[\(index)]")
        }
    default:
        return []
    }
}

private func importedModules(in source: String) -> [String] {
    source.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line in
        let trimmed = String(line).trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("//") else { return nil }
        let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let importIndex = tokens.firstIndex(of: "import"),
            tokens.indices.contains(importIndex + 1)
        else { return nil }
        let candidate = tokens[importIndex + 1]
        let importKinds: Set<Substring> = [
            "class", "enum", "func", "let", "protocol", "struct", "typealias", "var",
        ]
        let moduleIndex = importKinds.contains(candidate) ? importIndex + 2 : importIndex + 1
        guard tokens.indices.contains(moduleIndex) else { return nil }
        return tokens[moduleIndex]
            .split(whereSeparator: { $0 == "." || $0 == ";" })
            .first
            .map(String.init)
    }
}

private func trailMCPDependencies(in manifest: String) throws -> Set<String> {
    let targetPattern = #"(?s)\.target\(\s*name:\s*\"TrailMCP\"\s*,\s*dependencies:\s*\[(.*?)\]\s*,?\s*(?:path:\s*\"[^\"]*\"\s*,?\s*)?(?:plugins:\s*\[.*?\]\s*,?\s*)?\)"#
    let dependencyBlock = try firstCapture(targetPattern, in: manifest)
    let directTargets = captures(#"(?m)^\s*\"([^\"]+)\"\s*,?\s*$"#, in: dependencyBlock)
    let products = captures(#"\.product\(\s*name:\s*\"([^\"]+)\""#, in: dependencyBlock)
    return Set((directTargets + products).compactMap(\.first))
}

private func captures(_ pattern: String, in source: String) -> [[String]] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(source.startIndex ..< source.endIndex, in: source)
    return regex.matches(in: source, range: range).map { match in
        (1 ..< match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: source).map { String(source[$0]) }
        }
    }
}

private func firstCapture(_ pattern: String, in source: String) throws -> String {
    guard let value = captures(pattern, in: source).first?.first else {
        throw SecurityContractError.malformedTrailMCPDependencies
    }
    return value
}

private func setDifference(_ expected: Set<String>, _ actual: Set<String>) -> String {
    "missing=\(expected.subtracting(actual).sorted()); unexpected=\(actual.subtracting(expected).sorted())"
}

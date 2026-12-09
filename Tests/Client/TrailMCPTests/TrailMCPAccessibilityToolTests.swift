import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP accessibility tool")
struct TrailMCPAccessibilityToolTests {
    @Test("dispatches all six operations exactly once without preflight")
    func exactDispatch() async throws {
        let tree = try accessibilityTreeResult()
        let hitTest = try accessibilityHitTestResult()
        let settings = accessibilitySettingsResult()
        let mutation = accessibilityMutationResult()
        let restart = accessibilityRestartResult()
        let restore = [
            AccessibilitySettingState(
                key: .boldText,
                value: "true",
                supported: true
            ),
            AccessibilitySettingState(
                key: .appearance,
                value: "dark",
                supported: true
            ),
        ]
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.captureAccessibilityTree = { _, _, _ in tree }
        handlers.accessibilityHitTest = { _, _ in hitTest }
        handlers.accessibilitySettings = { _, _ in settings }
        handlers.applyAccessibilitySetting = { _, _, _ in mutation }
        handlers.restoreAccessibilitySettings = { _, _ in settings }
        handlers.restartAccessibilityService = { _ in restart }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(
            AccessibilityTool.definitions(
                client: client,
                environmentDeviceID: accessibilityEnvironmentDeviceID
            ).routed
        )

        let treeCall = try await definition.handler(["operation": "tree"])
        let hitTestCall = try await definition.handler([
            "operation": "hit_test",
            "deviceId": .string(accessibilityDeviceID),
            "point": .object(["x": 0.25, "y": 0.75]),
        ])
        let settingsCall = try await definition.handler([
            "operation": "settings",
            "deviceId": .string(accessibilityDeviceID),
        ])
        let applyCall = try await definition.handler([
            "operation": "apply_setting",
            "deviceId": .string(accessibilityDeviceID),
            "key": "reduce-motion",
            // The adapter deliberately does not validate accepted catalog values.
            "value": "future-provider-value",
        ])
        let restoreCall = try await definition.handler([
            "operation": "restore_settings",
            "deviceId": .string(accessibilityDeviceID),
            // Deliberately noncanonical: ordering/full-snapshot semantics belong to TrailClient.
            "settings": try Value(restore),
        ])
        let restartCall = try await definition.handler([
            "operation": "restart_service",
            "deviceId": .string(accessibilityDeviceID),
        ])

        let expectedTreeContent = try Value(tree)
        let expectedHitTestContent = try Value(hitTest)
        let expectedSettingsContent = try Value(settings)
        let expectedMutationContent = try Value(mutation)
        let expectedPoint = try NormalizedPoint(x: 0.25, y: 0.75)

        #expect(treeCall.structuredContent == expectedTreeContent)
        #expect(hitTestCall.structuredContent == expectedHitTestContent)
        #expect(settingsCall.structuredContent == expectedSettingsContent)
        #expect(applyCall.structuredContent == expectedMutationContent)
        #expect(restoreCall.structuredContent == expectedSettingsContent)
        #expect(restartCall.structuredContent == (try Value(restart)))
        #expect(
            await client.invocations == [
                .captureAccessibilityTree(
                    deviceID: accessibilityEnvironmentDeviceID,
                    detail: .standard,
                    applicationID: nil
                ),
                .accessibilityHitTest(
                    deviceID: accessibilityDeviceID,
                    point: expectedPoint
                ),
                .accessibilitySettings(deviceID: accessibilityDeviceID, mode: .full),
                .applyAccessibilitySetting(
                    deviceID: accessibilityDeviceID,
                    key: .reduceMotion,
                    value: "future-provider-value"
                ),
                .restoreAccessibilitySettings(
                    deviceID: accessibilityDeviceID,
                    settings: restore
                ),
                .restartAccessibilityService(deviceID: accessibilityDeviceID),
            ])
    }

    @Test("restart_service takes no argument but the device and says whether the service came back")
    func restartService() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.restartAccessibilityService = { _ in accessibilityRestartResult(recovered: false) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(
            AccessibilityTool.definitions(
                client: client,
                environmentDeviceID: accessibilityDeviceID
            ).routed
        )
        let call = try await definition.handler(["operation": "restart_service"])
        let output = try #require(call.structuredContent?.objectValue)
        #expect(output["recovered"] == false)
        #expect(output["elapsedMilliseconds"] == .int(5_000))
        #expect(
            call.content.contains {
                if case .text(let text, _, _) = $0 { text.contains("did not answer again") } else { false }
            })
        for arguments: [String: Value] in [
            ["operation": "restart_service", "key": "appearance"],
            ["operation": "restart_service", "settings": .array([])],
        ] {
            await #expect(throws: (any Error).self) {
                _ = try await definition.handler(arguments)
            }
        }
        #expect(await client.invocations == [.restartAccessibilityService(deviceID: accessibilityDeviceID)])
    }

    @Test("restart_service is published on its own mutating tool, never on a read-only one")
    func restartServiceIsMutating() throws {
        let tools = AccessibilityTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil)
        let mutating = try #require(tools.first { $0.tool.name == "set_accessibility_settings" })
        let restart = try #require(tools.first { $0.tool.name == "restart_accessibility_service" })
        let tree = try #require(tools.first { $0.tool.name == "get_accessibility_tree" })
        let settings = try #require(tools.first { $0.tool.name == "get_accessibility_settings" })
        #expect(mutating.tool.annotations.readOnlyHint == false)
        #expect(restart.tool.annotations.readOnlyHint == false)
        #expect(tree.tool.annotations.readOnlyHint == true)
        #expect(settings.tool.annotations.readOnlyHint == true)
        let mutatingBranches = try #require(mutating.tool.inputSchema.objectValue?["oneOf"]?.arrayValue)
        #expect(operationConstants(in: mutatingBranches) == ["apply_setting", "restore_settings"])
        let treeBranches = try #require(tree.tool.inputSchema.objectValue?["oneOf"]?.arrayValue)
        #expect(operationConstants(in: treeBranches) == ["tree", "hit_test"])
    }

    @Test("every operation's output conforms to the closed output schema")
    func outputConformsToSchema() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.captureAccessibilityTree = { _, _, _ in try accessibilityTreeResult() }
        handlers.accessibilityHitTest = { _, _ in try accessibilityHitTestResult() }
        handlers.accessibilitySettings = { _, _ in accessibilitySettingsResult() }
        handlers.applyAccessibilitySetting = { _, _, _ in accessibilityMutationResult() }
        handlers.restoreAccessibilitySettings = { _, _ in accessibilitySettingsResult() }
        handlers.restartAccessibilityService = { _ in accessibilityRestartResult() }
        let definition = try #require(
            AccessibilityTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: accessibilityEnvironmentDeviceID
            ).routed
        )
        let schema = try #require(definition.tool.outputSchema)
        let calls: [[String: Value]] = [
            ["operation": "tree"],
            ["operation": "hit_test", "point": .object(["x": 0.25, "y": 0.75])],
            ["operation": "settings"],
            ["operation": "apply_setting", "key": "reduce-motion", "value": "true"],
            [
                "operation": "restore_settings",
                "settings": .array([
                    .object(["key": "appearance", "value": "dark", "supported": true])
                ]),
            ],
            ["operation": "restart_service"],
        ]

        for arguments in calls {
            let output = try #require(try await definition.handler(arguments).structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        }
    }

    @Test("advertises closed discriminated inputs and exact result alternatives")
    func schemasAndAnnotations() throws {
        let definition = try #require(
            AccessibilityTool.unsplitDefinitions(
                client: FakeTrailMCPClient(),
                environmentDeviceID: nil
            ).first
        )
        let input = try #require(definition.tool.inputSchema.objectValue)
        let inputBranches = try #require(input["oneOf"]?.arrayValue)

        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(inputBranches.count == 6)
        #expect(
            inputBranches.allSatisfy {
                $0.objectValue?["additionalProperties"] == false
            })
        #expect(
            operationConstants(in: inputBranches) == [
                "tree", "hit_test", "settings", "apply_setting", "restore_settings", "restart_service",
            ])

        let hitTestProperties = try properties(of: inputBranches[1])
        #expect(try schemaObject(hitTestProperties["point"])["additionalProperties"] == false)
        let restoreProperties = try properties(of: inputBranches[4])
        let settingsItems = try #require(
            restoreProperties["settings"]?.objectValue?["items"]
        )
        #expect(try schemaObject(settingsItems)["additionalProperties"] == false)

        let output = try schemaObject(definition.tool.outputSchema)
        let outputBranches = try #require(output["anyOf"]?.arrayValue)
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(outputBranches.count == 6)
        #expect(
            outputBranches.allSatisfy {
                $0.objectValue?["additionalProperties"] == false
            })
        #expect(
            try Set(propertyKeys(of: outputBranches[0])) == [
                "deviceId", "sessionId", "generation", "schemaVersion", "platform", "applicationId",
                "detail", "screen", "observedTraits", "elementCount", "collapsedElements", "offscreenElements",
                "keyboardElements", "systemElements", "layers", "filter",
                "truncation", "geometry", "elements", "metadata",
            ])
        #expect(
            try Set(requiredKeys(of: outputBranches[0])) == [
                "deviceId", "sessionId", "generation", "schemaVersion", "platform", "detail",
                "screen", "observedTraits", "elementCount", "elements", "metadata",
            ])
        #expect(
            try Set(requiredKeys(of: outputBranches[4])) == [
                "deviceId", "sessionId", "generation", "schemaVersion", "platform", "detail",
                "elementCount", "path", "byteCount", "reason", "metadata",
            ])
        #expect(
            try propertyKeys(of: outputBranches[1]) == [
                "deviceId", "sessionId", "generation", "point", "geometry", "node", "metadata",
            ])
        #expect(
            try requiredKeys(of: outputBranches[1]) == [
                "deviceId", "sessionId", "generation", "point", "geometry", "metadata",
            ])
        #expect(
            try propertyKeys(of: outputBranches[2]) == [
                "deviceId", "sessionId", "generation", "mode", "catalog", "settings", "metadata",
            ])
        #expect(
            try requiredKeys(of: outputBranches[2]) == [
                "deviceId", "sessionId", "generation", "mode", "catalog", "settings", "metadata",
            ])
        #expect(
            try propertyKeys(of: outputBranches[3]) == [
                "deviceId", "sessionId", "generation", "previous", "current", "metadata",
            ])
        #expect(
            try requiredKeys(of: outputBranches[3]) == [
                "deviceId", "sessionId", "generation", "previous", "current", "metadata",
            ])

        #expect(
            try propertyKeys(of: outputBranches[5]) == [
                "deviceId", "sessionId", "generation", "recovered", "elapsedMilliseconds", "metadata",
            ])
        #expect(
            try requiredKeys(of: outputBranches[5]) == [
                "deviceId", "sessionId", "generation", "recovered", "elapsedMilliseconds", "metadata",
            ])

        let treeProperties = try properties(of: outputBranches[0])
        let elementItems = try #require(treeProperties["elements"]?.objectValue?["items"])
        #expect(try schemaObject(elementItems)["additionalProperties"] == false)
        let geometry = try #require(treeProperties["geometry"])
        #expect(try schemaObject(geometry)["additionalProperties"] == false)

    }

    @Test("tree forwards detail and applicationId and answers inline under the budget")
    func treeForwardsOptions() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.captureAccessibilityTree = { _, detail, _ in try accessibilityTreeResult(detail: detail) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(
            AccessibilityTool.definitions(
                client: client,
                environmentDeviceID: accessibilityEnvironmentDeviceID
            ).routed
        )
        let call = try await definition.handler([
            "operation": "tree",
            "detail": "full",
            "applicationId": "com.trail.sample",
        ])
        let output = try #require(call.structuredContent?.objectValue)
        #expect(output["elements"] != nil)
        #expect(output["detail"] == "full")
        #expect(output["path"] == nil)
        #expect(
            await client.invocations == [
                .captureAccessibilityTree(
                    deviceID: accessibilityEnvironmentDeviceID,
                    detail: .full,
                    applicationID: "com.trail.sample"
                ),
            ])
    }

    @Test("a tree over the structured-content budget goes to a file, never cut, and the summary fits the schema")
    func oversizedTreeIsWrittenToFile() async throws {
        let label = String(repeating: "x", count: 200)
        let wide = (0 ..< 2_000).map {
            AccessibilityTreeElement(id: "e\($0 + 1)", role: .text, label: label, readingOrder: $0 + 1)
        }
        let big = try accessibilityTreeResult(
            elements: [AccessibilityTreeElement(id: "e0", role: .application, children: wide)]
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.captureAccessibilityTree = { _, _, _ in big }
        let definition = try #require(
            AccessibilityTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: accessibilityEnvironmentDeviceID
            ).routed
        )
        let call = try await definition.handler(["operation": "tree"])
        let output = try #require(call.structuredContent)
        let object = try #require(output.objectValue)
        #expect(object["elements"] == nil)
        #expect(object["reason"] == "too_large")
        #expect(object["elementCount"] == .int(2_001))
        let path = try #require(object["path"]?.stringValue)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let written = try JSONDecoder().decode(
            AccessibilityTreeResult.self,
            from: Data(contentsOf: URL(fileURLWithPath: path))
        )
        #expect(written == big)
        let schema = try #require(definition.tool.outputSchema)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
    }

    @Test("the read-only tree never takes a caller-chosen path")
    func treeRejectsPath() async throws {
        let client = FakeTrailMCPClient()
        let definition = try #require(
            AccessibilityTool.definitions(
                client: client,
                environmentDeviceID: accessibilityEnvironmentDeviceID
            ).routed
        )
        for arguments: [String: Value] in [
            ["operation": "tree", "path": "/tmp/x.json"],
            ["operation": "tree", "overwrite": true],
        ] {
            await #expect(throws: (any Error).self) {
                _ = try await definition.handler(arguments)
            }
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("children point back to the element schema in every tool that returns a tree")
    func childrenReferenceResolves() throws {
        // The published read tool and the unsplit union (both carry the tree as branch 0).
        let withTree =
            AccessibilityTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil)
            .filter { $0.tool.name == "get_accessibility_tree" }
            + AccessibilityTool.unsplitDefinitions(client: FakeTrailMCPClient(), environmentDeviceID: nil)
        #expect(withTree.count == 2)
        for definition in withTree {
            let schema = try #require(definition.tool.outputSchema)
            var node: Value? = schema
            for key in AccessibilityTool.treeElementSchemaPointer.dropFirst(2).split(separator: "/") {
                switch node {
                case .object(let fields): node = fields[String(key)]
                case .array(let items): node = Int(key).flatMap { items.indices.contains($0) ? items[$0] : nil }
                default: node = nil
                }
            }
            guard case .object(let element)? = node, case .object(let properties)? = element["properties"]
            else {
                Issue.record("\(definition.tool.name): pointer does not reach an object schema")
                continue
            }
            #expect(properties["readingOrder"] != nil, "\(definition.tool.name)")
            #expect(
                properties["children"]
                    == TrailMCPSchema.array(items: .object(["$ref": .string(AccessibilityTool.treeElementSchemaPointer)])),
                "\(definition.tool.name)"
            )
        }
    }

    @Test("rejects branch and nested shape errors without calling the client")
    func structuralValidationPrecedesDispatch() async throws {
        let client = FakeTrailMCPClient()
        let definition = try #require(
            AccessibilityTool.definitions(
                client: client,
                environmentDeviceID: accessibilityDeviceID
            ).routed
        )
        let invalidArguments: [[String: Value]] = [
            ["operation": "unknown"],
            ["operation": "tree", "point": .object(["x": 0.5, "y": 0.5])],
            [
                "operation": "hit_test",
                "point": .object(["x": 0.5, "y": 0.5, "z": 0]),
            ],
            ["operation": "apply_setting", "key": "appearance"],
            ["operation": "restore_settings", "settings": "not-an-array"],
            [
                "operation": "restore_settings",
                "settings": .array([
                    .object([
                        "key": "appearance",
                        "supported": true,
                        "unexpected": "value",
                    ])
                ]),
            ],
        ]

        for arguments in invalidArguments {
            await #expect(throws: (any Error).self) {
                _ = try await definition.handler(arguments)
            }
        }
        #expect(await client.invocations.isEmpty)
    }

    private func schemaObject(_ value: Value?) throws -> [String: Value] {
        try #require(value?.objectValue)
    }

    private func properties(of schema: Value) throws -> [String: Value] {
        try #require(schema.objectValue?["properties"]?.objectValue)
    }

    private func propertyKeys(of schema: Value) throws -> Set<String> {
        Set(try properties(of: schema).keys)
    }

    private func requiredKeys(of schema: Value) throws -> Set<String> {
        let values = try #require(schema.objectValue?["required"]?.arrayValue)
        return Set(try values.map { try #require($0.stringValue) })
    }

    private func operationConstants(in branches: [Value]) -> [String] {
        branches.compactMap {
            $0.objectValue?["properties"]?.objectValue?["operation"]?
                .objectValue?["const"]?.stringValue
        }
    }
}

private let accessibilityDeviceID = "ios-simulator:accessibility-device"
private let accessibilityEnvironmentDeviceID = "ios-simulator:accessibility-environment"
private let accessibilityMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-accessibility-test"
)
private let accessibilityGeometry = TrailMCPConformanceFixtures.fullGeometry
private let accessibilityNode = TrailMCPConformanceFixtures.fullAccessibilityNode

private func accessibilityTreeResult(
    elements: [AccessibilityTreeElement]? = nil,
    detail: AccessibilityTreeDetail = .standard
) throws -> AccessibilityTreeResult {
    let elements = elements ?? [
        AccessibilityTreeElement(
            id: "e0",
            role: .application,
            label: "Sample",
            frame: AccessibilityNormalizedFrame(x: 0, y: 0, width: 1, height: 1),
            children: [
                AccessibilityTreeElement(
                    id: "e3",
                    role: .switch,
                    label: "Wi-Fi",
                    frame: AccessibilityNormalizedFrame(x: 0.05, y: 0.2, width: 0.9, height: 0.05),
                    traits: ["checkable", "checked"],
                    readingOrder: 1
                ),
            ]
        ),
    ]
    return AccessibilityTreeResult(
        deviceID: accessibilityDeviceID,
        sessionID: "session-accessibility",
        generation: 3,
        schemaVersion: 1,
        platform: "ios",
        applicationID: "com.trail.sample",
        detail: detail,
        screen: AccessibilityScreenSize(width: 402, height: 874),
        observedTraits: ["heading", "checkable", "checked", "selected", "disabled", "secure"],
        elementCount: elements.reduce(0) { $0 + $1.flattened.count },
        collapsedElements: 2,
        filter: nil,
        truncation: nil,
        geometry: detail == .full ? accessibilityGeometry : nil,
        elements: elements,
        metadata: accessibilityMetadata
    )
}

private func accessibilityHitTestResult() throws -> AccessibilityHitTestResult {
    try decodeAccessibilityResult(
        AccessibilityHitTestResult.self,
        value: .object([
            "deviceId": .string(accessibilityDeviceID),
            "sessionId": "session-accessibility",
            "generation": 3,
            "point": .object(["x": 0.25, "y": 0.75]),
            "geometry": try Value(accessibilityGeometry),
            "node": try Value(accessibilityNode),
            "metadata": try Value(accessibilityMetadata),
        ])
    )
}

private func accessibilitySettingsResult() -> AccessibilitySettingsResult {
    AccessibilitySettingsResult(
        deviceID: accessibilityDeviceID,
        sessionID: "session-accessibility",
        generation: 3,
        mode: .full,
        catalog: [
            AccessibilitySettingDescriptor(
                key: .appearance,
                kind: .choice,
                acceptedValues: ["light", "dark"],
                note: "Follows the system appearance."
            )
        ],
        settings: [
            AccessibilitySettingState(
                key: .appearance,
                value: "dark",
                supported: true,
                reason: "Reported by the provider."
            )
        ],
        metadata: accessibilityMetadata
    )
}

private func accessibilityRestartResult(recovered: Bool = true) -> AccessibilityServiceRestartResult {
    AccessibilityServiceRestartResult(
        deviceID: accessibilityDeviceID,
        sessionID: "session-accessibility",
        generation: 3,
        recovered: recovered,
        elapsedMilliseconds: 5_000,
        metadata: accessibilityMetadata
    )
}

private func accessibilityMutationResult() -> AccessibilitySettingMutationResult {
    AccessibilitySettingMutationResult(
        deviceID: accessibilityDeviceID,
        sessionID: "session-accessibility",
        generation: 3,
        previous: AccessibilitySettingState(
            key: .reduceMotion,
            value: "false",
            supported: true
        ),
        current: AccessibilitySettingState(
            key: .reduceMotion,
            value: "true",
            supported: true
        ),
        metadata: accessibilityMetadata
    )
}

private func decodeAccessibilityResult<Result: Decodable>(
    _ type: Result.Type,
    value: Value
) throws -> Result {
    try JSONDecoder().decode(type, from: JSONEncoder().encode(value))
}

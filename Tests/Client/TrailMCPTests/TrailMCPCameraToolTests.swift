import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP camera tool")
struct TrailMCPCameraToolTests {
    @Test("dispatches every camera operation exactly once", arguments: CameraDispatchCase.allCases)
    fileprivate func dispatchesEveryOperation(_ testCase: CameraDispatchCase) async throws {
        let client = try makeCameraClient()
        let definition = try cameraDefinition(client: client)

        let result = try await definition.handler(testCase.arguments)
        let expectedInvocation = try testCase.expectedInvocation()

        #expect(result.isError == false)
        #expect(result.structuredContent != nil)
        #expect(await client.invocations == [expectedInvocation])
    }

    @Test("every output conforms to the closed output schema", arguments: CameraDispatchCase.allCases)
    fileprivate func outputConformsToSchema(_ testCase: CameraDispatchCase) async throws {
        let definition = try cameraDefinition(client: try makeCameraClient())

        let output = try #require(try await definition.handler(testCase.arguments).structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(definition.tool.outputSchema)
            ) == []
        )
    }

    @Test(
        "rejects branch leaks and nested unknown fields before dispatch",
        arguments: InvalidCameraArgumentsCase.allCases
    )
    fileprivate func rejectsUnknownFields(_ testCase: InvalidCameraArgumentsCase) async throws {
        let client = try makeCameraClient()
        let definition = try cameraDefinition(client: client)

        await #expect(
            throws: TrailMCPArgumentError(message: testCase.expectedMessage),
            performing: {
                _ = try await definition.handler(testCase.arguments)
            }
        )
        #expect(await client.invocations.isEmpty)
    }

    @Test("publishes closed discriminated schemas and conservative annotations")
    func schemaContract() throws {
        let definition = try #require(
            CameraTool.unsplitDefinitions(client: try makeCameraClient(), environmentDeviceID: nil).first
        )
        let inputRoot = try #require(definition.tool.inputSchema.objectValue)
        let inputBranches = try #require(inputRoot["oneOf"]?.arrayValue)

        #expect(inputRoot["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(inputBranches.count == CameraDispatchCase.allCases.count)
        #expect(inputBranches.allSatisfy(hasOnlyClosedObjectSchemas))

        let setSource = try inputBranch(named: "set_source", in: inputBranches)
        let setProperties = try #require(setSource["properties"]?.objectValue)
        let selection = try #require(setProperties["selection"]?.objectValue)
        let selectionProperties = try #require(selection["properties"]?.objectValue)
        let source = try #require(selectionProperties["source"]?.objectValue)
        let sourceBranches = try #require(source["oneOf"]?.arrayValue)

        #expect(selection["additionalProperties"] == false)
        #expect(sourceBranches.count == CameraSourceKind.allCases.count)
        #expect(sourceBranches.allSatisfy(hasOnlyClosedObjectSchemas))
        #expect(
            sourceBranches.contains { branch in
                branch.objectValue?["properties"]?.objectValue?["path"] != nil
            })

        let outputSchema = try #require(definition.tool.outputSchema)
        let outputRoot = try #require(outputSchema.objectValue)
        let outputBranches = try #require(outputRoot["anyOf"]?.arrayValue)
        #expect(outputRoot["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(outputBranches.count == 7)
        #expect(outputBranches.allSatisfy(hasOnlyClosedObjectSchemas))
        #expect(!containsProperty(named: "data", in: outputSchema))

        let previewBranch = try #require(
            outputBranches.first { branch in
                branch.objectValue?["properties"]?.objectValue?["frame"] != nil
            })
        let previewProperties = try #require(previewBranch.objectValue?["properties"]?.objectValue)
        let previewFrame = try #require(previewProperties["frame"]?.objectValue)
        let previewFrameProperties = try #require(previewFrame["properties"]?.objectValue)
        #expect(
            Set(previewFrameProperties.keys)
                == Set(["format", "width", "height", "origin", "safeArea"])
        )

    }

    @Test(
        "projects PNG, JPEG, and absent previews without duplicating bytes",
        arguments: PreviewCase.allCases)
    fileprivate func previewProjection(_ testCase: PreviewCase) async throws {
        let client = try makeCameraClient(previewFrame: testCase.frame)
        let definition = try cameraDefinition(client: client)

        let result = try await definition.handler([
            "operation": "preview",
            "deviceId": .string(cameraDeviceID),
            "maxWidth": 320,
            "format": .string(testCase.requestFormat.rawValue),
        ])

        #expect(result.isError == false)
        #expect(
            await client.invocations == [
                .captureCameraPreview(
                    deviceID: cameraDeviceID,
                    maxWidth: 320,
                    format: testCase.requestFormat
                )
            ])

        let images = result.content.filter { content in
            if case .image = content { true } else { false }
        }
        let structured = try #require(result.structuredContent?.objectValue)

        if let frame = testCase.frame {
            let expectedImage = Tool.Content.image(
                data: frame.data.base64EncodedString(),
                mimeType: testCase.expectedMIME,
                annotations: nil,
                _meta: nil
            )
            #expect(images == [expectedImage])
            let structuredFrame = try #require(structured["frame"]?.objectValue)
            #expect(structuredFrame["format"] == .string(frame.format.rawValue))
            #expect(structuredFrame["data"] == nil)

            let encoded = try JSONEncoder().encode(result.structuredContent)
            let json = try #require(String(data: encoded, encoding: .utf8))
            #expect(!json.contains(frame.data.base64EncodedString()))
            #expect(!json.contains("\"data\""))
        } else {
            #expect(images.isEmpty)
            #expect(result.content.count == 1)
            #expect(structured["frame"] == nil)
        }
    }

    @Test("delegates semantic preview bounds through one client dispatch")
    func semanticPreviewBoundsRemainInClient() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.captureCameraPreview = { _, _, _ in
            throw TrailClientError(
                code: .invalidArgument,
                message: "Camera preview width exceeds the supported range."
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try cameraDefinition(client: client)

        await #expect(throws: TrailClientError.self) {
            _ = try await definition.handler([
                "operation": "preview",
                "deviceId": .string(cameraDeviceID),
                "maxWidth": 4_097,
            ])
        }
        #expect(
            await client.invocations == [
                .captureCameraPreview(
                    deviceID: cameraDeviceID,
                    maxWidth: 4_097,
                    format: .png
                )
            ])
    }
}

private enum CameraDispatchCase: String, CaseIterable, Sendable {
    case describe
    case setSource
    case clear
    case runtimeHealth
    case restartRuntime
    case releaseRuntime
    case confirmActive
    case preview
    case codes
    case hostCameras

    var arguments: [String: Value] {
        let base: [String: Value] = ["deviceId": .string(cameraDeviceID)]
        return switch self {
        case .describe:
            base.merging(["operation": "describe"]) { _, replacement in replacement }
        case .setSource:
            base.merging([
                "operation": "set_source",
                "selection": .object([
                    "source": .object([
                        "kind": "image",
                        "path": .string(cameraSourcePath),
                        "fit": "cover",
                    ]),
                    "applicationId": .string(cameraApplicationID),
                ]),
            ]) { _, replacement in replacement }
        case .clear:
            base.merging(["operation": "clear"]) { _, replacement in replacement }
        case .runtimeHealth:
            base.merging(["operation": "runtime_health"]) { _, replacement in replacement }
        case .restartRuntime:
            base.merging(["operation": "restart_runtime"]) { _, replacement in replacement }
        case .releaseRuntime:
            base.merging(["operation": "release_runtime"]) { _, replacement in replacement }
        case .confirmActive:
            base.merging(["operation": "confirm_active"]) { _, replacement in replacement }
        case .preview:
            base.merging([
                "operation": "preview",
                "maxWidth": 320,
                "format": "jpeg",
            ]) { _, replacement in replacement }
        case .codes:
            base.merging(["operation": "codes"]) { _, replacement in replacement }
        case .hostCameras:
            base.merging(["operation": "host_cameras"]) { _, replacement in replacement }
        }
    }

    func expectedInvocation() throws -> FakeTrailMCPClient.Invocation {
        switch self {
        case .describe:
            .describeCamera(deviceID: cameraDeviceID)
        case .setSource:
            .setCameraSource(
                deviceID: cameraDeviceID,
                selection: try CameraSourceSelection(
                    source: CameraSource(
                        kind: .image,
                        path: cameraSourcePath,
                        fit: .cover
                    ),
                    applicationID: cameraApplicationID
                )
            )
        case .clear:
            .clearCamera(deviceID: cameraDeviceID)
        case .runtimeHealth:
            .cameraRuntimeHealth(deviceID: cameraDeviceID)
        case .restartRuntime:
            .restartCameraRuntime(deviceID: cameraDeviceID)
        case .releaseRuntime:
            .releaseCameraRuntime(deviceID: cameraDeviceID)
        case .confirmActive:
            .confirmCameraActive(deviceID: cameraDeviceID)
        case .preview:
            .captureCameraPreview(deviceID: cameraDeviceID, maxWidth: 320, format: .jpeg)
        case .codes:
            .readCameraCodes(deviceID: cameraDeviceID)
        case .hostCameras:
            .hostCameras(deviceID: cameraDeviceID)
        }
    }
}

private enum InvalidCameraArgumentsCase: String, CaseIterable, Sendable {
    case operationFieldLeak
    case selectionUnknown
    case sourceUnknown
    case sourceBranchLeak
    case unknownOperation

    var arguments: [String: Value] {
        switch self {
        case .operationFieldLeak:
            ["operation": "clear", "maxWidth": 320]
        case .selectionUnknown:
            [
                "operation": "set_source",
                "selection": .object([
                    "source": .object(["kind": "webcam"]),
                    "applicationId": .string(cameraApplicationID),
                    "token": "secret",
                ]),
            ]
        case .sourceUnknown:
            [
                "operation": "set_source",
                "selection": .object([
                    "source": .object([
                        "kind": "webcam",
                        "endpoint": "http://127.0.0.1",
                    ]),
                    "applicationId": .string(cameraApplicationID),
                ]),
            ]
        case .sourceBranchLeak:
            [
                "operation": "set_source",
                "selection": .object([
                    "source": .object([
                        "kind": "image",
                        "path": .string(cameraSourcePath),
                        "webcamId": "host-camera",
                    ]),
                    "applicationId": .string(cameraApplicationID),
                ]),
            ]
        case .unknownOperation:
            ["operation": "list_webcams"]
        }
    }

    var expectedMessage: String {
        switch self {
        case .operationFieldLeak:
            "Unknown argument: maxWidth."
        case .selectionUnknown:
            "Unknown argument: selection.token."
        case .sourceUnknown:
            "Unknown argument: selection.source.endpoint."
        case .sourceBranchLeak:
            "Unknown argument: selection.source.webcamId."
        case .unknownOperation:
            "get_camera operation must be one of: describe, runtime_health, preview, codes, host_cameras."
        }
    }
}

private enum PreviewCase: String, CaseIterable, Sendable {
    case png
    case jpeg
    case absent

    var frame: CameraPreviewFrame? {
        switch self {
        case .png:
            samplePreviewFrame(format: .png, data: Data([0x89, 0x50, 0x4E, 0x47]))
        case .jpeg:
            samplePreviewFrame(format: .jpeg, data: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        case .absent:
            nil
        }
    }

    var requestFormat: CameraPreviewFormat {
        switch self {
        case .png: .jpeg
        case .jpeg, .absent: .png
        }
    }

    var expectedMIME: String {
        switch self {
        case .png: "image/png"
        case .jpeg: "image/jpeg"
        case .absent: ""
        }
    }
}

private func cameraDefinition(
    client: FakeTrailMCPClient
) throws -> TrailMCPToolDefinition {
    try #require(
        CameraTool.definitions(
            client: client,
            environmentDeviceID: nil
        ).routed)
}

private func makeCameraClient(
    previewFrame: CameraPreviewFrame? = nil
) throws -> FakeTrailMCPClient {
    let source = try CameraSource(
        kind: .image,
        path: cameraSourcePath,
        fit: .cover
    )
    let inactiveRuntime = CameraRuntimeSnapshot(state: .off)
    let activeRuntime = CameraRuntimeSnapshot(
        state: .active,
        activeSource: source,
        applicationID: cameraApplicationID,
        processID: 42
    )
    let description = CameraDescriptionResult(
        deviceID: cameraDeviceID,
        sessionID: cameraSessionID,
        generation: 7,
        description: CameraCapabilityDescription(
            supportedSources: CameraSourceKind.allCases,
            surfaces: [
                CameraSurfaceCoverage(id: "preview", supported: true),
                CameraSurfaceCoverage(id: "movie-file", supported: false, note: "unsupported"),
            ],
            previewOrigin: .deviceFrame,
            frame: CameraFrameGeometry(
                width: 1_080,
                height: 1_440,
                safeArea: CameraFrameRect(x: 0, y: 136, width: 1_080, height: 1_168),
                source: .trailCanonical
            ),
            runtime: activeRuntime,
            warnings: [
                SafeDiagnostic(
                    code: "camera-test-warning",
                    message: "Camera test warning.",
                    fields: [.init(key: "source", value: "fixture")]
                )
            ]
        ),
        metadata: cameraMetadata
    )
    let health = CameraRuntimeHealthResult(
        deviceID: cameraDeviceID,
        sessionID: cameraSessionID,
        generation: 7,
        healthy: true,
        runtime: activeRuntime,
        metadata: cameraMetadata
    )
    let confirmation = CameraActivationConfirmationResult(
        deviceID: cameraDeviceID,
        sessionID: cameraSessionID,
        generation: 7,
        confirmed: true,
        runtime: activeRuntime,
        metadata: cameraMetadata
    )
    let preview = CameraPreviewResult(
        deviceID: cameraDeviceID,
        sessionID: cameraSessionID,
        generation: 7,
        frame: previewFrame,
        metadata: cameraMetadata
    )
    let codes = CameraCodesResult(
        deviceID: cameraDeviceID,
        sessionID: cameraSessionID,
        generation: 7,
        codes: [try CameraFrameCode(payload: "trail-camera-code")],
        metadata: cameraMetadata
    )
    let setMutation = cameraMutation(
        operation: .setSource,
        previous: inactiveRuntime,
        current: activeRuntime
    )
    let clearMutation = cameraMutation(
        operation: .clear,
        previous: activeRuntime,
        current: inactiveRuntime
    )
    let restartMutation = cameraMutation(
        operation: .restartRuntime,
        previous: activeRuntime,
        current: activeRuntime
    )
    let releaseMutation = cameraMutation(
        operation: .releaseRuntime,
        previous: activeRuntime,
        current: inactiveRuntime
    )

    var handlers = FakeTrailMCPClient.Handlers()
    handlers.describeCamera = { _ in description }
    handlers.setCameraSource = { _, _ in setMutation }
    handlers.clearCamera = { _ in clearMutation }
    handlers.cameraRuntimeHealth = { _ in health }
    handlers.restartCameraRuntime = { _ in restartMutation }
    handlers.releaseCameraRuntime = { _ in releaseMutation }
    handlers.confirmCameraActive = { _ in confirmation }
    handlers.captureCameraPreview = { _, _, _ in preview }
    handlers.readCameraCodes = { _ in codes }
    handlers.hostCameras = { _ in
        HostCameraCatalogResult(
            deviceID: cameraDeviceID,
            sessionID: cameraSessionID,
            generation: 7,
            catalog: HostCameraCatalog(
                authorization: .authorized,
                devices: [
                    HostCameraDevice(
                        id: "host-camera",
                        name: "FaceTime HD Camera",
                        kind: .builtIn,
                        supported: true,
                        selected: true,
                        isDefault: true,
                        diagnostics: []
                    )
                ],
                diagnostics: []
            ),
            metadata: cameraMetadata
        )
    }
    return FakeTrailMCPClient(handlers: handlers)
}

private func cameraMutation(
    operation: CameraMutationOperation,
    previous: CameraRuntimeSnapshot,
    current: CameraRuntimeSnapshot
) -> CameraMutationResult {
    CameraMutationResult(
        deviceID: cameraDeviceID,
        sessionID: cameraSessionID,
        generation: 7,
        report: CameraTransactionReport(
            operation: operation,
            disposition: .committed,
            previous: previous,
            current: current
        ),
        metadata: cameraMetadata
    )
}

private func samplePreviewFrame(
    format: CameraPreviewFormat,
    data: Data
) -> CameraPreviewFrame {
    CameraPreviewFrame(
        format: format,
        data: data,
        width: 320,
        height: 426,
        origin: .deviceFrame,
        safeArea: CameraFrameRect(x: 0, y: 38, width: 320, height: 350)
    )
}

private func inputBranch(
    named operation: String,
    in branches: [Value]
) throws -> [String: Value] {
    for branch in branches {
        guard let object = branch.objectValue,
            let properties = object["properties"]?.objectValue,
            properties["operation"]?.objectValue?["const"] == .string(operation)
        else { continue }
        return object
    }
    throw CameraTestFailure.missingSchemaBranch(operation)
}

private func hasOnlyClosedObjectSchemas(_ value: Value) -> Bool {
    if let object = value.objectValue {
        if object["type"] == .string("object"), object["additionalProperties"] != false {
            return false
        }
        return object.values.allSatisfy(hasOnlyClosedObjectSchemas)
    }
    if let array = value.arrayValue {
        return array.allSatisfy(hasOnlyClosedObjectSchemas)
    }
    return true
}

private func containsProperty(named name: String, in value: Value) -> Bool {
    if let object = value.objectValue {
        if object["properties"]?.objectValue?[name] != nil {
            return true
        }
        return object.values.contains { containsProperty(named: name, in: $0) }
    }
    if let array = value.arrayValue {
        return array.contains { containsProperty(named: name, in: $0) }
    }
    return false
}

private enum CameraTestFailure: Error {
    case missingSchemaBranch(String)
}

private let cameraDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let cameraApplicationID = "dev.trail.CameraFixture"
private let cameraSourcePath = "/does/not/exist/trail-camera-fixture.png"
private let cameraSessionID = "camera-session"
private let cameraMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-camera-test"
)

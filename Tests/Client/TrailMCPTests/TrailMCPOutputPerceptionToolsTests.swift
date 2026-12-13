import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP output and perception tools")
struct TrailMCPOutputPerceptionToolsTests {
  @Test("catalog is ordered, closed, and read-only")
  func catalogContract() throws {
    let definitions = OutputPerceptionTools.definitions(
      client: FakeTrailMCPClient(),
      environmentDeviceID: nil
    )

    #expect(
      definitions.map(\.tool.name) == [
        "get_screen",
        "take_screenshot",
        "snapshot",
      ])

    for definition in definitions {
      #expect(definition.tool.annotations.readOnlyHint == true)
      #expect(definition.tool.annotations.openWorldHint == false)
      #expect(try schemaObject(definition.tool.inputSchema)["additionalProperties"] == false)
      let outputSchema = try #require(definition.tool.outputSchema)
      // One closed brief answer per tool (no detail).
      let root = try schemaObject(outputSchema)
      let branches = root["anyOf"]?.arrayValue ?? [outputSchema]
      for branch in branches {
        #expect(try schemaObject(branch)["additionalProperties"] == false)
      }
    }

    let perception = try #require(
      definitions.first { $0.tool.name == "snapshot" }
    )
    let perceptionInput = try schemaObject(perception.tool.inputSchema)
    #expect(perceptionInput["required"] == nil)

    // The brief's `elements` (format: full) carry the bounded agent projection.
    let perceptionSchema = try #require(perception.tool.outputSchema)
    let perceptionOutput = try schemaObject(perceptionSchema)
    #expect(perceptionOutput["anyOf"] == nil)
    let outputProperties = try #require(perceptionOutput["properties"]?.objectValue)
    let elementsSchema = try #require(outputProperties["elements"]?.objectValue)
    #expect(elementsSchema["maxItems"] == 128)
    #expect(outputProperties["omitted"] != nil)
    let elementSchema = try #require(elementsSchema["items"])
    #expect(try schemaObject(elementSchema)["additionalProperties"] == false)
  }

  @Test("perception, input, wait and scroll publish the same brief screen schema")
  func briefScreenSchemaIsShared() throws {
    let perception = try #require(
      OutputPerceptionTools.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil)
        .first { $0.tool.name == "snapshot" }
    )
    let input = try #require(
      legacyInputDefinitions(client: FakeTrailMCPClient(), environmentDeviceID: nil).first
    )
    let wait = try #require(
      legacySynchronizationDefinitions(client: FakeTrailMCPClient(), environmentDeviceID: nil).first
    )
    let brief = try schemaObject(TrailMCPPerceptionFormat.briefScreenSchema)
    func screen(of definition: TrailMCPToolDefinition) throws -> [String: Value] {
      let root = try schemaObject(try #require(definition.tool.outputSchema))
      guard let nested = root["properties"]?.objectValue?["screen"] else { return root }
      return try schemaObject(nested)
    }

    var perceptionRoot = try schemaObject(try #require(perception.tool.outputSchema))
    perceptionRoot["$schema"] = nil
    #expect(perceptionRoot == brief)
    #expect(try screen(of: input) == brief)
    #expect(try screen(of: wait) == brief)
    // Only `app` is required: a key at its default value is absent.
    #expect(brief["required"] == ["app"])
    let properties = try #require(brief["properties"]?.objectValue)
    for key in ["lines", "elements", "keyboard", "presence", "readiness", "truncated", "omitted"] {
      #expect(properties[key] != nil, "\(key)")
    }
    let element = try schemaObject(try #require(properties["elements"]?.objectValue?["items"]))
    #expect(element["properties"]?.objectValue?["parentElementId"] == nil)
  }

  @Test("format full swaps the lines for the elements of the brief")
  func fullFormat() async throws {
    let snapshot = samplePerceptionSnapshot(deviceID: "device-b", applicationID: "dev.trail.app")
    let fake = FakeTrailMCPClient(
      handlers: .init(capturePerceptionSnapshot: { _, _ in snapshot })
    )
    let perception = try definition(
      named: "snapshot",
      in: OutputPerceptionTools.definitions(client: fake, environmentDeviceID: nil)
    )

    let result = try await perception.handler([
      "deviceId": "device-b",
      "applicationId": "dev.trail.app",
      "format": "full",
    ])

    let object = try #require(result.structuredContent?.objectValue)
    #expect(object["app"] == "dev.trail.app")
    #expect(object["elements"]?.arrayValue?.count == snapshot.elements.count)
    #expect(object["lines"] == nil)
    #expect(object["snapshotId"] == nil)
    let schema = try #require(perception.tool.outputSchema)
    #expect(try TrailMCPSchemaConformance.violations(of: #require(result.structuredContent), against: schema) == [])
  }

  @Test("detail is not an accepted argument")
  func detailIsRejected() async throws {
    let snapshot = samplePerceptionSnapshot(deviceID: "device-b", applicationID: "dev.trail.app")
    let fake = FakeTrailMCPClient(handlers: .init(capturePerceptionSnapshot: { _, _ in snapshot }))
    let definitions = OutputPerceptionTools.definitions(client: fake, environmentDeviceID: nil)
    let perception = try definition(named: "snapshot", in: definitions)
    let screenInfo = try definition(named: "get_screen", in: definitions)
    await #expect(throws: (any Error).self) {
      _ = try await perception.handler(["applicationId": "dev.trail.app", "detail": "full"])
    }
    await #expect(throws: (any Error).self) {
      _ = try await screenInfo.handler(["detail": "full"])
    }
  }

  @Test("dispatches each operation to the exact selected device and application")
  func exactDispatch() async throws {
    let info = sampleScreenInfo()
    let capture = sampleScreenCapture()
    let snapshot = samplePerceptionSnapshot(deviceID: "device-b", applicationID: "dev.trail.app")
    let fake = FakeTrailMCPClient(
      handlers: .init(
        screenInfo: { _ in info },
        captureScreenImage: { _ in capture },
        capturePerceptionSnapshot: { _, _ in snapshot }
      )
    )
    let definitions = OutputPerceptionTools.definitions(
      client: fake,
      environmentDeviceID: "device-a"
    )

    let screenInfo = try definition(named: "get_screen", in: definitions)
    let screenshot = try definition(named: "take_screenshot", in: definitions)
    let perception = try definition(named: "snapshot", in: definitions)

    let infoResult = try await screenInfo.handler(["deviceId": "device-b"])
    let screenshotResult = try await screenshot.handler(["resolution": "native"])
    let perceptionResult = try await perception.handler([
      "deviceId": "device-b",
      "applicationId": "dev.trail.app",
    ])

    // Brief by default: the viewport, the scale and the orientation.
    let expectedInfo = try Value(ScreenInfoBrief(info))
    // J7: the screen as lines in the structure, one summary line of text.
    let expectedSnapshot = try TrailMCPResult.isoDated(ScreenBrief(snapshot))
    #expect(infoResult.structuredContent == expectedInfo)
    #expect(perceptionResult.structuredContent == expectedSnapshot)
    #expect(perceptionResult.content.count == 1)
    if case let .text(text, _, _)? = perceptionResult.content.first {
      #expect(text == PerceptionCompactRenderer.summary(snapshot))
    } else {
      Issue.record("The summary line is missing.")
    }
    #expect(
      await fake.invocations == [
        .screenInfo(deviceID: "device-b"),
        .captureScreenImage(deviceID: "device-a"),
        .capturePerceptionSnapshot(
          deviceID: "device-b",
          applicationID: "dev.trail.app"
        ),
      ])

    let screenshotObject = try #require(screenshotResult.structuredContent?.objectValue)
    let expectedGeometry = try Value(capture.geometry)
    #expect(screenshotObject["sha256"] == .string(capture.sha256))
    #expect(screenshotObject["geometry"] == expectedGeometry)
    #expect(screenshotObject["png"] == nil)
  }

  @Test("screen info and perception outputs conform to the closed output schemas")
  func outputsConformToSchemas() async throws {
    let info = ScreenInfo(
      deviceID: "device-b",
      geometry: TrailMCPConformanceFixtures.fullGeometry,
      sessionID: "session-output",
      generation: 4,
      capturedAtMonotonicNanoseconds: 20,
      metadata: sampleMetadata()
    )
    let snapshot = TrailMCPConformanceFixtures.fullPerceptionSnapshot(
      deviceID: "device-b",
      applicationID: "dev.trail.app"
    )
    let fake = FakeTrailMCPClient(
      handlers: .init(
        screenInfo: { _ in info },
        capturePerceptionSnapshot: { _, _ in snapshot }
      )
    )
    let definitions = OutputPerceptionTools.definitions(
      client: fake,
      environmentDeviceID: "device-a"
    )
    let screenInfo = try definition(named: "get_screen", in: definitions)
    let perception = try definition(named: "snapshot", in: definitions)

    let infoOutput = try #require(try await screenInfo.handler([:]).structuredContent)
    let perceptionOutput = try #require(
      try await perception.handler(["applicationId": "dev.trail.app"]).structuredContent)

    #expect(
      TrailMCPSchemaConformance.violations(
        of: infoOutput,
        against: try #require(screenInfo.tool.outputSchema)
      ) == []
    )
    #expect(
      TrailMCPSchemaConformance.violations(
        of: perceptionOutput,
        against: try #require(perception.tool.outputSchema)
      ) == []
    )
    let fullOutput = try #require(
      try await perception.handler(["applicationId": "dev.trail.app", "format": "full"]).structuredContent)
    #expect(
      TrailMCPSchemaConformance.violations(
        of: fullOutput,
        against: try #require(perception.tool.outputSchema)
      ) == []
    )
  }

  @Test("screenshot exposes PNG once as image and keeps bytes out of structured metadata")
  func screenshotContent() async throws {
    let capture = sampleScreenCapture()
    let fake = FakeTrailMCPClient(
      handlers: .init(
        captureScreenImage: { _ in capture }
      )
    )
    let definition = try definition(
      named: "take_screenshot",
      in: OutputPerceptionTools.definitions(
        client: fake,
        environmentDeviceID: "device-a"
      )
    )

    let result = try await definition.handler(["resolution": "native"])
    let base64 = capture.png.base64EncodedString()
    let expectedImage = Tool.Content.image(
      data: base64,
      mimeType: "image/png",
      annotations: nil,
      _meta: nil
    )

    #expect(result.isError == false)
    #expect(result.content.filter { $0 == expectedImage }.count == 1)
    let structuredData = try JSONEncoder().encode(result.structuredContent)
    let structuredJSON = try #require(String(data: structuredData, encoding: .utf8))
    #expect(!structuredJSON.contains(base64))
    #expect(!structuredJSON.contains("png"))
    #expect(structuredJSON.contains(capture.sha256))
  }

  @Test("One request reads the focused surface without an application")
  func focusedSnapshot() async throws {
    let snapshot = samplePerceptionSnapshot(deviceID: "device-a", applicationID: "com.example.app")
    let fake = FakeTrailMCPClient(handlers: .init(capturePerceptionSnapshot: { _, _ in snapshot }))
    let tool = try definition(named: "snapshot", in: OutputPerceptionTools.definitions(client: fake, environmentDeviceID: nil))
    _ = try await tool.handler(["deviceId": "device-a"])
    #expect(await fake.invocations == [.capturePerceptionSnapshot(deviceID: "device-a", applicationID: nil)])
  }

  @Test("perception rejects unknown arguments before device lookup")
  func strictPerceptionArguments() async throws {
    let fake = FakeTrailMCPClient()
    let definition = try definition(
      named: "snapshot",
      in: OutputPerceptionTools.definitions(client: fake, environmentDeviceID: nil)
    )

    await #expect(
      throws: TrailMCPArgumentError(message: "Unknown argument: cache."),
      performing: {
        try await definition.handler([
          "applicationId": "dev.trail.app",
          "cache": true,
        ])
      }
    )
    #expect(await fake.invocations.isEmpty)
  }

  private func definition(
    named name: String,
    in definitions: [TrailMCPToolDefinition]
  ) throws -> TrailMCPToolDefinition {
    try #require(definitions.first { $0.tool.name == name })
  }

  private func schemaObject(_ value: Value) throws -> [String: Value] {
    try #require(value.objectValue)
  }
}

private func sampleMetadata() -> ResponseMetadata {
  ResponseMetadata(
    protocolVersion: .current,
    correlationID: "correlation-output"
  )
}

private func sampleGeometry() -> ScreenGeometry {
  ScreenGeometry(
    viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
    pixelSize: .init(width: 1170, height: 2532),
    scale: 3,
    orientation: .portrait,
    devicePhysicalOrientation: .portrait
  )
}

private func sampleScreenInfo() -> ScreenInfo {
  ScreenInfo(
    deviceID: "device-b",
    geometry: sampleGeometry(),
    sessionID: "session-output",
    generation: 4,
    capturedAtMonotonicNanoseconds: 20,
    metadata: sampleMetadata()
  )
}

private func sampleScreenCapture() -> ScreenCapture {
  ScreenCapture(
    deviceID: "device-a",
    png: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
    geometry: sampleGeometry(),
    sha256: String(repeating: "a", count: 64),
    sessionID: "session-output",
    generation: 4,
    capturedAtMonotonicNanoseconds: 20,
    metadata: sampleMetadata()
  )
}

private func samplePerceptionSnapshot(
  deviceID: String,
  applicationID: String
) -> PerceptionSnapshot {
  PerceptionSnapshot(
    snapshotID: "snapshot-output",
    projection: .agent,
    deviceID: deviceID,
    applicationID: applicationID,
    geometry: sampleGeometry(),
    quality: .complete,
    truncated: false,
    elements: [
      .init(
        elementID: "element-0",
        stableID: "stable-0",
        index: 0,
        depth: 0,
        role: .application,
        platformRole: "Application",
        frameInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
        enabled: true
      )
    ],
    sessionID: "session-output",
    generation: 4,
    mutationSequence: 7,
    capturedAtMonotonicNanoseconds: 20,
    semanticFingerprint: String(repeating: "b", count: 64),
    metadata: sampleMetadata()
  )
}

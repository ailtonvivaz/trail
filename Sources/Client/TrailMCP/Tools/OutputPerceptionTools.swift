import Foundation
import MCP
import TrailClient
import TrailLogging

enum OutputPerceptionTools {
  private struct DeviceArguments: Decodable, Sendable {
    let deviceID: String?

    private enum CodingKeys: String, CodingKey {
      case deviceID = "deviceId"
    }
  }

  private struct PerceptionArguments: Decodable, Sendable {
    let deviceID: String?
    let applicationID: String
    let format: PerceptionFormat?
    let include: [PerceptionLayer]?

    private enum CodingKeys: String, CodingKey {
      case deviceID = "deviceId"
      case applicationID = "applicationId"
      case format, include
    }
  }

  private struct ScreenshotArguments: Decodable, Sendable {
    let deviceID: String?
    let vision: VisualAccessibilityMode?
    let level: Int?
    let resolution: ScreenImageResolution?

    private enum CodingKeys: String, CodingKey {
      case deviceID = "deviceId"
      case vision, level, resolution
    }
  }

  private struct ScreenshotOutput: Codable, Sendable {
    let deviceID: String
    let geometry: ScreenGeometry
    let sha256: String
    var vision: VisualAccessibilityMode? = nil
    /// Android: the screen the device keeps out of capture (black in the image unless
    /// `captureShowsProtectedScreens`).
    var protectedScreen: ProtectedScreen? = nil
    var captureShowsProtectedScreens: Bool? = nil
    /// What to do on the protected screen (the same words as get_screen operation protection).
    var guidance: String? = nil
    let sessionID: String
    let generation: UInt64
    let capturedAtMonotonicNanoseconds: UInt64
    let metadata: ResponseMetadata

    init(capture: ScreenCapture) {
      self.deviceID = capture.deviceID
      self.geometry = capture.geometry
      self.sha256 = capture.sha256
      self.sessionID = capture.sessionID
      self.generation = capture.generation
      self.capturedAtMonotonicNanoseconds = capture.capturedAtMonotonicNanoseconds
      self.metadata = capture.metadata
    }

    private enum CodingKeys: String, CodingKey {
      case deviceID = "deviceId"
      case geometry
      case sha256
      case vision
      case protectedScreen
      case captureShowsProtectedScreens
      case guidance
      case sessionID = "sessionId"
      case generation
      case capturedAtMonotonicNanoseconds
      case metadata
    }
  }

  static func definitions(
    client: any TrailMCPClient,
    environmentDeviceID: String?,
    observations: TrailMCPObservationMemory = TrailMCPObservationMemory()
  ) -> [TrailMCPToolDefinition] {
    [
      getScreenDefinition(client: client, environmentDeviceID: environmentDeviceID),
      screenshotDefinition(client: client, environmentDeviceID: environmentDeviceID),
      perceptionSnapshotDefinition(
        client: client,
        environmentDeviceID: environmentDeviceID,
        observations: observations
      ),
    ]
  }

  private static func screenInfoDefinition(
    client: any TrailMCPClient,
    environmentDeviceID: String?
  ) -> TrailMCPToolDefinition {
    TrailMCPToolDefinition(
      tool: Tool(
        name: "get_screen",
        title: "Read screen information",
        description: "Reads the current screen geometry and capture provenance for a Trail device.",
        inputSchema: screenInfoInputSchema,
        annotations: readOnlyAnnotations,
        outputSchema: screenInfoOutputSchema
      )
    ) { arguments in
      let decoded = try TrailMCPArgumentDecoder.decode(
        DeviceArguments.self,
        from: arguments,
        allowedKeys: ["deviceId"]
      )
      let deviceID = try client.deviceSelector(
        explicitDeviceID: decoded.deviceID,
        environmentDeviceID: environmentDeviceID
      )
      let info = try await client.screenInfo(deviceID: deviceID)
      let text = "Read screen information for \(info.deviceID)."
      return try TrailMCPResult.success(text: text, output: ScreenInfoBrief(info))
    }
  }

  private static func screenshotDefinition(
    client: any TrailMCPClient,
    environmentDeviceID: String?
  ) -> TrailMCPToolDefinition {
    TrailMCPToolDefinition(
      tool: Tool(
        name: "take_screenshot",
        title: "Take screenshot",
        description:
          "The screen as it is now, to look at: a JPEG, longest side 1024 px (resolution native: the PNG), not saved (capture_screen keeps an image in the gallery), optionally as a vision difference sees it (blurred, protan, deutan, tritan, grayscale; level 0 through 10). sha256 is the captured frame's.",
        inputSchema: screenshotInputSchema,
        annotations: readOnlyAnnotations,
        outputSchema: screenshotOutputSchema
      )
    ) { arguments in
      let decoded = try TrailMCPArgumentDecoder.decode(
        ScreenshotArguments.self,
        from: arguments,
        allowedKeys: ["deviceId", "vision", "level", "resolution"]
      )
      let level = try decoded.level.map { value in
        guard decoded.vision != nil else {
          throw TrailMCPArgumentError(message: "level requires vision.")
        }
        guard let level = VisualAccessibilityLevel(rawValue: value) else {
          throw TrailMCPArgumentError(message: "level must be 0 through 10.")
        }
        return level
      }
      let deviceID = try client.deviceSelector(
        explicitDeviceID: decoded.deviceID,
        environmentDeviceID: environmentDeviceID
      )
      let capture = try await client.captureScreenImage(deviceID: deviceID)
      var output = ScreenshotOutput(capture: capture)
      let protected = await protectedScreenNote(client: client, capture: capture)
      output.protectedScreen = protected?.protectedScreen
      output.captureShowsProtectedScreens = protected?.captureShowsProtectedScreens
      output.guidance = protected?.protectedScreen.map {
        protectedScreenGuidance($0, captureShows: protected?.captureShowsProtectedScreens ?? false)
      }
      let note = output.protectedScreen.map { " Protected screen: \($0.kind.rawValue)." } ?? ""
      let simulation = decoded.vision.map {
        VisualAccessibilitySimulation(mode: $0, level: level)
      }
      let resolution = decoded.resolution ?? .default
      let image = try capture.deliveredImage(
        simulating: simulation,
        resolution: resolution,
        format: resolution == .native ? .png : .jpeg
      )
      output.vision = decoded.vision
      let text =
        decoded.vision.map {
          "Read the screen of \(capture.deviceID) as \($0.rawValue) vision sees it.\(note)"
        } ?? "Read the screen of \(capture.deviceID).\(note)"
      return try TrailMCPResult.image(
        text: text,
        data: image.data,
        mimeType: image.mimeType,
        output: output
      )
    }
  }

  private struct ProtectedScreenOutput: Codable, Sendable {
    let deviceID: String
    let protectedScreen: ProtectedScreen?
    let captureShowsProtectedScreens: Bool
    let guidance: String
    let sessionID: String
    let generation: UInt64
    let metadata: ResponseMetadata

    private enum CodingKeys: String, CodingKey {
      case deviceID = "deviceId"
      case protectedScreen, captureShowsProtectedScreens, guidance
      case sessionID = "sessionId"
      case generation, metadata
    }
  }

  /// `get_screen`: the screen's geometry (`info`, the default) or whether the device keeps it out of
  /// every capture (`protection`). Both are reads of the same screen, so they are one tool.
  private static func getScreenDefinition(
    client: any TrailMCPClient,
    environmentDeviceID: String?
  ) -> TrailMCPToolDefinition {
    let info = screenInfoDefinition(client: client, environmentDeviceID: environmentDeviceID)
    let protection = protectedScreenDefinition(client: client, environmentDeviceID: environmentDeviceID)
    return TrailMCPToolDefinition(
      tool: Tool(
        name: "get_screen",
        title: "Get the screen",
        description:
          "Reads the screen of a Trail device. info (the default) is its geometry and capture provenance. protection says whether the screen is one the device keeps out of every capture (Android FLAG_SECURE): screenshots and the stream show it black while tap/type/key input still reaches it; see take_screenshot, which adds the same note.",
        inputSchema: TrailMCPSchema.rootObject(
          properties: [
            "operation": TrailMCPSchema.string(
              description: "info (default): geometry. protection: the protected-screen read.",
              enum: ["info", "protection"]
            ),
            "deviceId": TrailMCPSchema.string(
              description: "Device selector: canonical ID, short reference, exact name, or unique platform. Uses TRAIL_DEVICE or automatic selection when omitted."
            ),
          ]
        ),
        annotations: readOnlyAnnotations,
        outputSchema: TrailMCPSchema.rootAnyOf(
          [screenInfoOutputSchema, protectedScreenOutputSchema].map { schema in
            guard case .object(var fields) = schema else { return schema }
            fields.removeValue(forKey: "$schema")
            return .object(fields)
          }
        )
      )
    ) { arguments in
      var arguments = arguments
      let operation = arguments.removeValue(forKey: "operation")
      switch operation {
      case nil, .string("info")?:
        return try await info.handler(arguments)
      case .string("protection")?:
        return try await protection.handler(arguments)
      default:
        throw TrailMCPArgumentError(message: "get_screen operation must be one of: info, protection.")
      }
    }
  }

  private static func protectedScreenDefinition(
    client: any TrailMCPClient,
    environmentDeviceID: String?
  ) -> TrailMCPToolDefinition {
    TrailMCPToolDefinition(
      tool: Tool(
        name: "get_screen",
        title: "Protected screen",
        description:
          "Says whether the screen is one the device keeps out of every capture (Android FLAG_SECURE): screenshots and the stream show it black while tap/type/key input still reaches it. kind lockScreen is the lock screen's credential entry (credential pin, password or pattern); credentialConfirmation Android asking for the device's credential outside the lock screen (Settings before a security change, an app confirming the user; credential as for lockScreen); biometricPrompt the fingerprint sheet (packageName = the app that asked); application an app's secure window (packageName). keyboardShown: the on-screen keyboard is up over it, hidden too; the first Back only closes it. Absent protectedScreen: nothing is protected. captureShowsProtectedScreens: this device's screenshots and stream show protected screens anyway (the Android Emulator), so the image is not black; the screen is still reported because it asks for the device's credential. iOS Simulator always shows everything. Works while the device is locked. take_screenshot adds the same note when its image is of a protected screen.",
        inputSchema: deviceInputSchema,
        annotations: readOnlyAnnotations,
        outputSchema: protectedScreenOutputSchema
      )
    ) { arguments in
      let decoded = try decodeDeviceArguments(arguments)
      let deviceID = try client.deviceSelector(
        explicitDeviceID: decoded.deviceID,
        environmentDeviceID: environmentDeviceID
      )
      let result = try await client.protectedScreenResult(deviceID: deviceID)
      let guidance = result.protectedScreen.map {
        protectedScreenGuidance($0, captureShows: result.captureShowsProtectedScreens)
      } ?? "Nothing on the screen is protected: screenshots show what is there."
      let summary = result.protectedScreen.map {
        "The screen is protected (\($0.kind.rawValue)) on \(result.deviceID)."
      } ?? "Nothing on the screen of \(result.deviceID) is protected."
      return try TrailMCPResult.success(
        text: summary,
        output: ProtectedScreenOutput(
          deviceID: result.deviceID,
          protectedScreen: result.protectedScreen,
          captureShowsProtectedScreens: result.captureShowsProtectedScreens,
          guidance: guidance,
          sessionID: result.sessionID,
          generation: result.generation,
          metadata: result.metadata
        )
      )
    }
  }

  /// What an agent should do on a protected screen. Trail never unlocks a device nor enters a
  /// credential by itself.
  /// `captureShows`: the device's capture shows the screen anyway (Android Emulator), so it is
  /// read from the image like any other; only the credential is still the user's.
  static func protectedScreenGuidance(_ screen: ProtectedScreen, captureShows: Bool = false) -> String {
    if screen.isSwipeLock {
      return "The keyguard is up but the device is NOT locked (swipe up to continue; no credential is asked). It is not protected: screenshots show it. Trail never unlocks the device by itself; ask the user to swipe up before using applications."
    }
    var black = "Screenshots and the stream show it black; input still reaches it."
    if captureShows {
      black = "This device's screenshots and stream show it anyway; input reaches it."
    } else if screen.keyboardShown {
      black += " The on-screen keyboard is up (hidden too): the first Back only closes it."
    }
    switch screen.kind {
    case .lockScreen:
      let entry = switch screen.credential {
      case .pin: "PIN"
      case .password: "password"
      case .pattern: "pattern"
      case .swipe, nil: "credential"
      }
      if screen.credential == .pattern {
        let pattern = captureShows ? "Ask the user to unlock the device." : "A pattern can't be drawn blind: ask the user to unlock the device."
        return "The lock screen's pattern entry is protected. \(black) \(pattern)"
      }
      return "The lock screen's \(entry) entry is protected. \(black) Ask the user to unlock the device, or for the \(entry), and type it (then press Enter)."
    case .credentialConfirmation:
      let entry = switch screen.credential {
      case .pin: "PIN"
      case .password: "password"
      case .pattern: "pattern"
      case .swipe, nil: "credential"
      }
      if screen.credential == .pattern {
        let pattern = captureShows ? "Ask the user, or press Back to cancel." : "A pattern can't be drawn blind: ask the user, or press Back to cancel."
        return "Android asks for the device's pattern to go on, on a protected screen. \(black) \(pattern)"
      }
      return "Android asks for the device's \(entry) to go on, on a protected screen. \(black) Ask the user for the \(entry) and type it (then press Enter), or press Back to cancel."
    case .biometricPrompt:
      let app = screen.packageName.map { " for \($0)" } ?? ""
      return "A fingerprint prompt\(app) is showing and is protected. \(black) Use respond_biometric_prompt to match or fail the fingerprint, or ask the user."
    case .application:
      let app = screen.packageName.map { "\($0)'s" } ?? "An app's"
      return "\(app) screen is protected (FLAG_SECURE). \(black) snapshot may still read its elements; otherwise ask the user what it shows."
    }
  }

  /// Android only (the iOS Simulator shows everything): one more host read after the image, so
  /// an agent knows why it is black. Best effort: a failed read leaves the screenshot as it is.
  private static func protectedScreenNote(
    client: any TrailMCPClient,
    capture: ScreenCapture
  ) async -> ProtectedScreenResult? {
    guard capture.deviceID.hasPrefix("android-emulator:") else { return nil }
    do {
      return try await client.protectedScreenResult(deviceID: capture.deviceID)
    } catch {
      TrailLogger(.mcp, "screenshot").debug("mcp_screenshot_protected_screen_read_failed device=\(capture.deviceID, privacy: .id) \(error: error)")
      return nil
    }
  }

  private static func perceptionSnapshotDefinition(
    client: any TrailMCPClient,
    environmentDeviceID: String?,
    observations: TrailMCPObservationMemory
  ) -> TrailMCPToolDefinition {
    TrailMCPToolDefinition(
      tool: Tool(
        name: "snapshot",
        title: "Snapshot",
        description:
          "Captures Trail's bounded agent projection for an application. By default one line per element (format compact; full gives the JSON with frames). An application in the background or not running is refused (application_not_foreground / application_not_running, with its presence): bring it to the front first.",
        inputSchema: perceptionInputSchema,
        annotations: readOnlyAnnotations,
        outputSchema: perceptionOutputSchema
      )
    ) { arguments in
      let decoded = try TrailMCPArgumentDecoder.decode(
        PerceptionArguments.self,
        from: arguments,
        allowedKeys: ["deviceId", "applicationId", "format", "include"]
      )
      let deviceID = try client.deviceSelector(
        explicitDeviceID: decoded.deviceID,
        environmentDeviceID: environmentDeviceID
      )
      let snapshot = try await client.captureAgentPerceptionSnapshot(
        deviceID: deviceID,
        applicationID: decoded.applicationID,
        include: Set(decoded.include ?? [])
      )
      await observations.record(snapshot, deviceSelector: deviceID)
      return try TrailMCPResult.success(
        text: TrailMCPPerceptionFormat.summary(snapshot),
        output: TrailMCPPerceptionFormat.structured(
          snapshot,
          format: decoded.format ?? .compact
        )
      )
    }
  }

  private static func decodeDeviceArguments(
    _ arguments: [String: Value]
  ) throws -> DeviceArguments {
    try TrailMCPArgumentDecoder.decode(
      DeviceArguments.self,
      from: arguments,
      allowedKeys: ["deviceId"]
    )
  }

  private static let readOnlyAnnotations = Tool.Annotations(
    readOnlyHint: true,
    destructiveHint: false,
    idempotentHint: true,
    openWorldHint: false
  )

  private static let deviceInputSchema = TrailMCPSchema.rootObject(
    properties: [
      "deviceId": TrailMCPSchema.string(
        description: "Device selector: canonical ID, short reference, exact name, or unique platform. Uses TRAIL_DEVICE or automatic selection when omitted."
      )
    ]
  )

  private static let screenshotInputSchema = TrailMCPSchema.rootObject(
    properties: [
      "deviceId": TrailMCPSchema.string(
        description: "Device selector: canonical ID, short reference, exact name, or unique platform. Uses TRAIL_DEVICE or automatic selection when omitted."
      ),
      "vision": TrailMCPSchema.string(
        enum: VisualAccessibilityMode.allCases.map(\.rawValue)
      ),
      "level": TrailMCPSchema.integer(minimum: 0, maximum: 10),
      "resolution": TrailMCPSchema.string(
        description: "native: the full-size PNG.",
        enum: ScreenImageResolution.allCases.map(\.rawValue)
      ),
    ]
  )

  private static let perceptionInputSchema = TrailMCPSchema.rootObject(
    properties: [
      "deviceId": TrailMCPSchema.string(
        description: "Device selector: canonical ID, short reference, exact name, or unique platform. Uses TRAIL_DEVICE or automatic selection when omitted."
      ),
      "applicationId": TrailMCPSchema.string(
        description: "Application identifier whose canonical perception tree should be captured."
      ),
      "format": TrailMCPPerceptionFormat.inputSchema,
      "include": TrailMCPSchema.array(
        items: TrailMCPSchema.string(enum: PerceptionLayer.allCases.map(\.rawValue)),
        description: "Rarely needed. keyboard: the keyboard's keys as elements. offscreen: elements past the screen as elements with their side, instead of the [off-screen] summary."
      ),
    ],
    required: ["applicationId"]
  )

  private static let screenInfoInputSchema = TrailMCPSchema.rootObject(
    properties: [
      "deviceId": TrailMCPSchema.string(
        description: "Device selector: canonical ID, short reference, exact name, or unique platform. Uses TRAIL_DEVICE or automatic selection when omitted."
      ),
    ]
  )

  private static let screenInfoOutputSchema = TrailMCPSchema.rootObject(
    properties: [
      "viewport": TrailMCPSchema.array(items: TrailMCPSchema.number(minimum: 0)),
      "scale": TrailMCPSchema.number(minimum: 0),
      "orientation": TrailMCPSchema.string(enum: ScreenOrientation.allCases.map(\.rawValue)),
    ],
    required: ["viewport", "scale", "orientation"]
  )

  private static let screenshotOutputSchema = TrailMCPSchema.rootObject(
    properties: screenProvenanceProperties.merging([
      "sha256": TrailMCPSchema.string(),
      "vision": TrailMCPSchema.string(enum: VisualAccessibilityMode.allCases.map(\.rawValue)),
      "protectedScreen": protectedScreenSchema,
      "captureShowsProtectedScreens": TrailMCPSchema.boolean(),
      "guidance": TrailMCPSchema.string(),
    ]) { _, replacement in replacement },
    required: screenProvenanceRequired + ["sha256"]
  )

  private static let protectedScreenSchema = TrailMCPSchema.object(
    properties: [
      "kind": TrailMCPSchema.string(enum: ProtectedScreen.Kind.allCases.map(\.rawValue)),
      "credential": TrailMCPSchema.string(enum: ProtectedScreen.Credential.allCases.map(\.rawValue)),
      "packageName": TrailMCPSchema.string(),
      "keyboardShown": TrailMCPSchema.boolean(),
    ],
    required: ["kind"]
  )

  private static let protectedScreenOutputSchema = TrailMCPSchema.rootObject(
    properties: [
      "deviceId": TrailMCPSchema.string(),
      "protectedScreen": protectedScreenSchema,
      "captureShowsProtectedScreens": TrailMCPSchema.boolean(),
      "guidance": TrailMCPSchema.string(),
      "sessionId": TrailMCPSchema.string(),
      "generation": TrailMCPSchema.integer(minimum: 0),
      "metadata": metadataSchema,
    ],
    required: ["deviceId", "guidance", "sessionId", "generation", "metadata"]
  )

  private static let screenProvenanceProperties: [String: Value] = [
    "deviceId": TrailMCPSchema.string(),
    "geometry": geometrySchema,
    "sessionId": TrailMCPSchema.string(),
    "generation": TrailMCPSchema.integer(minimum: 0),
    "capturedAtMonotonicNanoseconds": TrailMCPSchema.integer(minimum: 0),
    "metadata": metadataSchema,
  ]

  private static let screenProvenanceRequired = [
    "deviceId",
    "geometry",
    "sessionId",
    "generation",
    "capturedAtMonotonicNanoseconds",
    "metadata",
  ]

  private static let perceptionOutputSchema = TrailMCPPerceptionFormat.rootOutputSchema

  private static let geometrySchema = TrailMCPSchema.object(
    properties: [
      "viewportInScreenPoints": rectSchema,
      "pixelSize": TrailMCPSchema.object(
        properties: [
          "width": TrailMCPSchema.integer(minimum: 0),
          "height": TrailMCPSchema.integer(minimum: 0),
        ],
        required: ["width", "height"]
      ),
      "scale": TrailMCPSchema.number(minimum: 0),
      "orientation": TrailMCPSchema.string(enum: ScreenOrientation.allCases.map(\.rawValue)),
      "devicePhysicalOrientation": TrailMCPSchema.string(
        enum: DevicePhysicalOrientation.allCases.map(\.rawValue)
      ),
      "display": TrailMCPCommonSchemas.screenDisplay,
      "cornerRadii": TrailMCPCommonSchemas.screenCornerRadii,
    ],
    required: ["viewportInScreenPoints", "scale", "orientation"]
  )

  private static let rectSchema = TrailMCPSchema.object(
    properties: [
      "x": TrailMCPSchema.number(),
      "y": TrailMCPSchema.number(),
      "width": TrailMCPSchema.number(minimum: 0),
      "height": TrailMCPSchema.number(minimum: 0),
    ],
    required: ["x", "y", "width", "height"]
  )

  private static let metadataSchema = TrailMCPSchema.object(
    properties: [
      "protocolVersion": TrailMCPSchema.object(
        properties: [
          "major": TrailMCPSchema.integer(minimum: 0),
          "minor": TrailMCPSchema.integer(minimum: 0),
        ],
        required: ["major", "minor"]
      ),
      "correlationId": TrailMCPSchema.string(),
    ],
    required: ["protocolVersion", "correlationId"]
  )
}

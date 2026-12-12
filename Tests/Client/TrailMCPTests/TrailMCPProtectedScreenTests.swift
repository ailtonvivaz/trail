import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP protected screen")
struct TrailMCPProtectedScreenTests {
    @Test("get_screen protection returns the screen and what the agent should do")
    func protectedTool() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.protectedScreen = { deviceID in
            protectedResult(deviceID: deviceID, ProtectedScreen(kind: .lockScreen, credential: .pin))
        }
        let tool = try #require(
            OutputPerceptionTools.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: androidDevice
            ).first { $0.tool.name == "get_screen" }
        )
        let result = try await tool.handler(["operation": "protection"])
        let content = try #require(result.structuredContent?.objectValue)
        #expect(content["protectedScreen"]?.objectValue?["kind"] == "lockScreen")
        #expect(content["protectedScreen"]?.objectValue?["credential"] == "pin")
        #expect(content["guidance"]?.stringValue?.contains("Let the owner unlock the device privately.") == true)
        #expect(text(result) == "The screen is protected (lockScreen) on \(androidDevice).")
        #expect(
            TrailMCPSchemaConformance.violations(
                of: try #require(result.structuredContent),
                against: try #require(tool.tool.outputSchema)
            ) == []
        )
    }

    @Test("Nothing protected answers so, with no protectedScreen")
    func notProtected() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.protectedScreen = { protectedResult(deviceID: $0, nil) }
        let tool = try #require(
            OutputPerceptionTools.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: androidDevice
            ).first { $0.tool.name == "get_screen" }
        )
        let result = try await tool.handler(["operation": "protection"])
        #expect(result.structuredContent?.objectValue?["protectedScreen"] == nil)
        #expect(result.structuredContent?.objectValue?["guidance"]?.stringValue?.hasPrefix("Nothing on the screen is protected") == true)
    }

    @Test("An Android screenshot of a protected screen says why it is black")
    func screenshotNote() async throws {
        let client = FakeTrailMCPClient(handlers: screenshotHandlers(
            deviceID: androidDevice,
            protected: ProtectedScreen(kind: .biometricPrompt, packageName: "com.trail.sample")
        ))
        let tool = try screenshotTool(client: client)
        let result = try await tool.handler(["resolution": "native"])
        #expect(result.structuredContent?.objectValue?["protectedScreen"]?.objectValue?["kind"] == "biometricPrompt")
        #expect(
            result.structuredContent?.objectValue?["guidance"]?.stringValue?
                .contains("A fingerprint prompt for com.trail.sample is showing") == true
        )
        #expect(text(result)?.contains("Protected screen: biometricPrompt.") == true)
        #expect(
            TrailMCPSchemaConformance.violations(
                of: try #require(result.structuredContent),
                against: try #require(tool.tool.outputSchema)
            ) == []
        )
    }

    @Test("iOS screenshots never read it; a failed Android read leaves the screenshot as is")
    func screenshotWithoutNote() async throws {
        let iOS = FakeTrailMCPClient(handlers: screenshotHandlers(deviceID: "ios-simulator:A", protected: nil))
        _ = try await screenshotTool(client: iOS).handler(["resolution": "native"])
        #expect(await !iOS.invocations.contains { if case .protectedScreen = $0 { true } else { false } })

        var failing = screenshotHandlers(deviceID: androidDevice, protected: nil)
        failing.protectedScreen = { _ in throw TrailClientError(code: .protocolMismatch, message: "old daemon") }
        let result = try await screenshotTool(client: FakeTrailMCPClient(handlers: failing)).handler(["resolution": "native"])
        #expect(result.structuredContent?.objectValue?["protectedScreen"] == nil)
        #expect(result.isError != true)
    }

    @Test("Only the owner handles device credentials, even when they are visible",
          arguments: [false, true])
    func credentialGuidance(visible: Bool) {
        for screen in [
            ProtectedScreen(kind: .lockScreen, credential: .pattern),
            ProtectedScreen(kind: .lockScreen, credential: .password),
            ProtectedScreen(kind: .credentialConfirmation, credential: .pin),
        ] {
            let guidance = OutputPerceptionTools.protectedScreenGuidance(screen, captureShows: visible)
            #expect(guidance.contains("Never request, enter or store the credential."))
        }
    }

    @Test("On a device whose capture shows protected screens, guidance never says the image is black")
    func shownGuidance() {
        for screen in [
            ProtectedScreen(kind: .lockScreen, credential: .pin),
            ProtectedScreen(kind: .lockScreen, credential: .pattern),
            ProtectedScreen(kind: .biometricPrompt, packageName: "com.app"),
            ProtectedScreen(kind: .application, packageName: "com.bank"),
        ] {
            let guidance = OutputPerceptionTools.protectedScreenGuidance(screen, captureShows: true)
            #expect(!guidance.contains("black"))
            #expect(!guidance.contains("blind"))
        }
    }
}

private let androidDevice = "android-emulator:Pixel_API_36"

private func protectedResult(deviceID: String, _ screen: ProtectedScreen?) -> ProtectedScreenResult {
    ProtectedScreenResult(
        deviceID: deviceID,
        sessionID: "session",
        generation: 1,
        protectedScreen: screen,
        metadata: .init(protocolVersion: .current, correlationID: "protected")
    )
}

private func screenshotHandlers(deviceID: String, protected: ProtectedScreen?) -> FakeTrailMCPClient.Handlers {
    let capture = ScreenCapture(
        deviceID: deviceID,
        png: Data([0x89, 0x50, 0x4E, 0x47]),
        geometry: ScreenGeometry(
            viewportInScreenPoints: .init(x: 0, y: 0, width: 4, height: 4),
            pixelSize: .init(width: 4, height: 4),
            scale: 1,
            orientation: .portrait,
            devicePhysicalOrientation: .portrait
        ),
        sha256: String(repeating: "a", count: 64),
        sessionID: "session",
        generation: 1,
        capturedAtMonotonicNanoseconds: 1,
        metadata: .init(protocolVersion: .current, correlationID: "protected")
    )
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.captureScreenImage = { _ in capture }
    handlers.protectedScreen = { protectedResult(deviceID: $0, protected) }
    return handlers
}

private func screenshotTool(client: FakeTrailMCPClient) throws -> TrailMCPToolDefinition {
    try #require(
        OutputPerceptionTools.definitions(client: client, environmentDeviceID: "unused")
            .first { $0.tool.name == "take_screenshot" }
    )
}

private func text(_ result: CallTool.Result) -> String? {
    guard case let .text(text, _, _)? = result.content.first else { return nil }
    return text
}

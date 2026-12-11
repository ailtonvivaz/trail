import Foundation
import MCP
import Synchronization
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP device Wi-Fi tools")
struct TrailMCPDevicePairingToolTests {
    private static let secretPayload = "WIFI:T:ADB;S:trail-1a2b3c4d;P:9f8e7d6c5b4a;;"
    private static let secretCode = "482916"

    /// QR codes are drawn with Core Image: off the Mac, pairing by QR answers capability_unavailable.
    private static let hostDrawsQRCodes = (try? PhysicalDevicePairingQRCode(payload: "trail")) != nil

    @Test(
        "the pair tool returns the QR code as a PNG image and keeps the payload out of every text",
        .enabled(if: hostDrawsQRCodes, "QR codes are drawn only on the Mac")
    )
    func qrPairing() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.startPhysicalDevicePairing = { method, _, _ in
            ticket(method: method, state: .waitingForScan, qrPayload: Self.secretPayload)
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let pair = try tool("connect_device", client: client)

        let result = try await pair.handler(["operation": "pair", "method": "qr"])

        let image = try #require(result.content.compactMap { content -> (String, String)? in
            if case let .image(data, mimeType, _, _) = content { return (data, mimeType) }
            return nil
        }.first)
        #expect(image.1 == "image/png")
        let png = try #require(Data(base64Encoded: image.0))
        #expect(png.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))

        let output = try #require(result.structuredContent)
        let schema = try #require(pair.tool.outputSchema)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        #expect(output.objectValue?["qrCodeShown"] == true)
        #expect(output.objectValue?["pairing"]?.objectValue?["state"] == "waitingForScan")
        #expect(output.objectValue?["nextStep"]?.stringValue?.contains("QR image") == true)

        let texts = result.content.compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }
        let everything = texts.joined() + String(describing: output)
        #expect(!everything.contains("9f8e7d6c5b4a"))
        #expect(!everything.contains("WIFI:T:ADB"))
        #expect(!everything.contains("trail-1a2b3c4d"))
        #expect(
            await client.invocations == [.startPhysicalDevicePairing(method: .qr, hasCode: false, address: nil)]
        )
    }

    @Test("a code pairing passes the code and address through and returns no image")
    func codePairing() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.startPhysicalDevicePairing = { method, code, address in
            #expect(code == Self.secretCode)
            #expect(address == "192.168.1.20:37099")
            return ticket(method: method, state: .pairing, qrPayload: nil)
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let pair = try tool("connect_device", client: client)

        let result = try await pair.handler([
            "operation": "pair", "method": "code", "code": .string(Self.secretCode), "address": "192.168.1.20:37099",
        ])

        #expect(!result.content.contains { if case .image = $0 { true } else { false } })
        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(pair.tool.outputSchema)) == [])
        #expect(!String(describing: output).contains(Self.secretCode))
        #expect(
            await client.invocations == [
                .startPhysicalDevicePairing(method: .code, hasCode: true, address: "192.168.1.20:37099")
            ]
        )
    }

    @Test("display desktop opens the pairing link and returns no image or secret")
    func displayDesktopOpensLinkAndReturnsNoImage() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.startPhysicalDevicePairing = { method, _, _ in
            ticket(method: method, state: .waitingForScan, qrPayload: Self.secretPayload)
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let opened = OpenedLinks()
        let pair = try #require(
            DevicePairingTool.definitions(
                client: client,
                environmentDeviceID: nil,
                includesPairing: true,
                openDesktopLink: { opened.append($0) }
            ).first { $0.tool.name == "connect_device" }
        )

        let result = try await pair.handler(["operation": "pair", "method": "qr", "display": "desktop"])

        #expect(opened.urls.map(\.absoluteString) == ["trail://pairing?id=pairing-1"])
        let hasImage = result.content.contains { content in
            if case .image = content { return true }
            return false
        }
        #expect(!hasImage)
        let output = try #require(result.structuredContent)
        let schema = try #require(pair.tool.outputSchema)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        #expect(output.objectValue?["qrCodeShown"] == nil)
        let texts = result.content.compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }
        #expect(texts.joined().contains("shown in Trail Desktop"))
        let everything = texts.joined() + String(describing: output)
        #expect(!everything.contains("9f8e7d6c5b4a"))
        #expect(!everything.contains("WIFI:T:ADB"))
        #expect(
            await client.invocations == [.startPhysicalDevicePairing(method: .qr, hasCode: false, address: nil)]
        )
    }

    @Test("display is rejected for a code pairing and never reaches the daemon")
    func displayRejectedForCode() async throws {
        let client = FakeTrailMCPClient()
        let pair = try tool("connect_device", client: client)
        do {
            _ = try await pair.handler(
                ["operation": "pair", "method": "code", "code": .string(Self.secretCode), "display": "desktop"]
            )
            Issue.record("Expected display with a code pairing to be rejected")
        } catch {
            #expect(!String(describing: error).contains(Self.secretCode))
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("pair rejects a code that is missing or malformed, and a QR with a code, without echoing it")
    func pairArguments() async throws {
        let client = FakeTrailMCPClient()
        let pair = try tool("connect_device", client: client)
        for arguments: [String: Value] in [
            ["method": "code"],
            ["method": "code", "code": "12345"],
            ["method": "code", "code": "12ab56"],
            ["method": "qr", "code": .string(Self.secretCode)],
            ["method": "qr", "address": "192.168.1.20:37099"],
            ["method": "sms"],
            [:],
        ] {
            do {
                var arguments = arguments
                arguments["operation"] = "pair"
                _ = try await pair.handler(arguments)
                Issue.record("Expected \(arguments.keys.sorted()) to be rejected")
            } catch {
                #expect(!String(describing: error).contains(Self.secretCode))
            }
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("a failed QR payload read never reaches the agent: the daemon returning none fails the call")
    func missingPayload() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.startPhysicalDevicePairing = { method, _, _ in
            ticket(method: method, state: .waitingForScan, qrPayload: nil)
        }
        let pair = try tool("connect_device", client: FakeTrailMCPClient(handlers: handlers))

        await #expect(throws: TrailClientError.self) { _ = try await pair.handler(["operation": "pair", "method": "qr"]) }
    }

    @Test("pairing reads an attempt once and never returns its QR payload")
    func pairingRead() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.physicalDevicePairing = { id in
            ticket(id: id, method: .qr, state: .waitingForScan, qrPayload: Self.secretPayload)
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let pairing = try tool("get_pairing", client: client)

        let result = try await pairing.handler(["id": "pairing-1"])

        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(pairing.tool.outputSchema)) == [])
        #expect(output.objectValue?["terminal"] == false)
        #expect(!String(describing: output).contains("9f8e7d6c5b4a"))
        #expect(!result.content.contains { if case .image = $0 { true } else { false } })
        #expect(await client.invocations == [.physicalDevicePairing(id: "pairing-1")])
    }

    @Test("pairing with waitSeconds follows the topic to the terminal state")
    func pairingWaits() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.physicalDevicePairing = { id in ticket(id: id, method: .qr, state: .waitingForScan, qrPayload: nil) }
        handlers.observeDevicePairings = {
            AsyncThrowingStream { continuation in
                continuation.yield(.value(PhysicalDevicePairingList(
                    pairings: [attempt(id: "pairing-1", state: .waitingForScan)], metadata: metadata
                ), revision: 1))
                continuation.yield(.value(PhysicalDevicePairingList(
                    pairings: [attempt(id: "other", state: .failed), attempt(id: "pairing-1", state: .pairing)],
                    metadata: metadata
                ), revision: 2))
                continuation.yield(.value(PhysicalDevicePairingList(
                    pairings: [attempt(id: "pairing-1", state: .pairedNotConnected, deviceID: "android-device:MOTO")],
                    metadata: metadata
                ), revision: 3))
            }
        }
        let pairing = try tool("get_pairing", client: FakeTrailMCPClient(handlers: handlers))

        let result = try await pairing.handler(["id": "pairing-1", "waitSeconds": 30])

        let output = try #require(result.structuredContent?.objectValue)
        #expect(output["terminal"] == true)
        #expect(output["timedOut"] == nil)
        #expect(output["pairing"]?.objectValue?["state"] == "pairedNotConnected")
        #expect(output["pairing"]?.objectValue?["deviceId"] == "android-device:MOTO")
        #expect(output["nextStep"]?.stringValue?.contains("connect_device") == true)
        #expect(TrailMCPSchemaConformance.violations(of: .object(output), against: try #require(pairing.tool.outputSchema)) == [])
    }

    @Test("a wait that ends before the attempt does says so and keeps the last state")
    func pairingTimesOut() async throws {
        let waited = try await DevicePairingTool.waitForTerminal(
            id: "pairing-1",
            initial: attempt(id: "pairing-1", state: .discovering),
            stream: AsyncThrowingStream { continuation in
                continuation.yield(.value(PhysicalDevicePairingList(
                    pairings: [attempt(id: "pairing-1", state: .pairing)], metadata: metadata
                ), revision: 1))
            },
            timeout: .milliseconds(50)
        )

        #expect(waited.timedOut)
        #expect(waited.pairing.state == .pairing)
    }

    @Test("cancel_pairing ends an attempt; get_pairing refuses cancel, a bad wait or a bad id")
    func pairingCancel() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.cancelPhysicalDevicePairing = { id in attempt(id: id, state: .cancelled) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let cancel = try tool("cancel_pairing", client: client)
        let get = try tool("get_pairing", client: client)

        let result = try await cancel.handler(["id": "pairing-1"])

        #expect(result.structuredContent?.objectValue?["pairing"]?.objectValue?["state"] == "cancelled")
        for arguments: [String: Value] in [
            ["id": "pairing-1", "waitSeconds": 5],
            ["id": ""],
            [:],
        ] {
            await #expect(throws: (any Error).self) { _ = try await cancel.handler(arguments) }
        }
        for arguments: [String: Value] in [
            ["id": "pairing-1", "cancel": true],
            ["id": "pairing-1", "waitSeconds": 121],
            ["id": ""],
            ["waitSeconds": 5],
        ] {
            await #expect(throws: (any Error).self) { _ = try await get.handler(arguments) }
        }
        #expect(await client.invocations == [.cancelPhysicalDevicePairing(id: "pairing-1")])
    }

    @Test("wifi, connect and disconnect dispatch once and answer the schema")
    func connections() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.useDeviceOverWifi = { _ in PhysicalDeviceConnectionResult(deviceID: "android-device:MOTO", metadata: metadata) }
        handlers.connectPhysicalDevice = { _ in PhysicalDeviceConnectionResult(deviceID: "android-device:MOTO", metadata: metadata) }
        handlers.disconnectPhysicalDevice = { _ in PhysicalDeviceConnectionResult(deviceID: nil, metadata: metadata) }
        let client = FakeTrailMCPClient(handlers: handlers)

        let wifi = try tool("connect_device", client: client, environmentDeviceID: "android-device:MOTO")
        let connect = wifi
        let disconnect = try tool("disconnect_device", client: client)

        let wifiResult = try await wifi.handler(["operation": "wifi_on_device"])
        let connectResult = try await connect.handler(["operation": "address", "address": "192.168.1.20:41555"])
        let disconnectResult = try await disconnect.handler(["address": "[fe80::1]:41555"])

        for (definition, result) in [(wifi, wifiResult), (connect, connectResult), (disconnect, disconnectResult)] {
            let output = try #require(result.structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
        }
        #expect(wifiResult.structuredContent?.objectValue?["deviceId"] == "android-device:MOTO")
        #expect(disconnectResult.structuredContent?.objectValue?["deviceId"] == nil)
        #expect(
            await client.invocations == [
                .useDeviceOverWifi(deviceID: "android-device:MOTO"),
                .connectPhysicalDevice(address: "192.168.1.20:41555"),
                .disconnectPhysicalDevice(address: "[fe80::1]:41555"),
            ])
        for arguments: [String: Value] in [
            ["operation": "address"], ["operation": "address", "address": ""],
            ["operation": "address", "address": "a", "port": 1], [:], ["operation": "scan"],
        ] {
            await #expect(throws: (any Error).self) { _ = try await connect.handler(arguments) }
        }
        for arguments: [String: Value] in [[:], ["address": ""], ["address": "a", "port": 1]] {
            await #expect(throws: (any Error).self) { _ = try await disconnect.handler(arguments) }
        }
    }

    @Test("disconnect by deviceId drops every Wi-Fi route of the device")
    func disconnectByDeviceID() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.disconnectDeviceWifi = { id in PhysicalDeviceConnectionResult(deviceID: id, metadata: metadata) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let disconnect = try tool("disconnect_device", client: client)

        let result = try await disconnect.handler(["deviceId": "android-device:MOTO"])

        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(disconnect.tool.outputSchema)) == [])
        #expect(output.objectValue?["deviceId"] == "android-device:MOTO")
        #expect(await client.invocations == [.disconnectDeviceWifi(deviceID: "android-device:MOTO")])
    }

    @Test("disconnect takes exactly one of address or deviceId")
    func disconnectRejectsBoth() async throws {
        let client = FakeTrailMCPClient()
        let disconnect = try tool("disconnect_device", client: client)
        for arguments: [String: Value] in [
            ["address": "10.0.0.2:5555", "deviceId": "android-device:MOTO"], ["deviceId": ""],
        ] {
            await #expect(throws: (any Error).self) { _ = try await disconnect.handler(arguments) }
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("every tool states honest hints and takes a closed input")
    func catalog() {
        let tools = DevicePairingTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil, includesPairing: true).map(\.tool)
        #expect(
            tools.map(\.name) == ["connect_device", "get_pairing", "cancel_pairing", "disconnect_device"])
        for tool in tools {
            // Only reading a pairing changes nothing.
            #expect(tool.annotations.readOnlyHint == (tool.name == "get_pairing"), "\(tool.name)")
            // Only disconnecting drops a route other clients use.
            #expect(tool.annotations.destructiveHint == (tool.name == "disconnect_device"), "\(tool.name)")
            #expect(tool.outputSchema != nil, "\(tool.name)")
        }
        // pair starts a new attempt every call.
        #expect(tools[0].annotations.idempotentHint == false)
        #expect(tools[2].annotations.idempotentHint == true)
    }

    @Test("the pair operation and the pairing tools are not exposed while the feature switch is off")
    func pairingHiddenByDefault() async throws {
        #expect(!TrailClientFeatures.androidWirelessPairing)
        let definitions = DevicePairingTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil)
        #expect(definitions.map(\.tool.name) == ["connect_device", "disconnect_device"])
        let connect = try #require(definitions.first)
        await #expect(throws: (any Error).self) {
            _ = try await connect.handler(["operation": "pair", "method": "qr"])
        }
    }

    // MARK: Fixtures

    private func tool(
        _ name: String,
        client: FakeTrailMCPClient,
        environmentDeviceID: String? = nil
    ) throws -> TrailMCPToolDefinition {
        try #require(
            DevicePairingTool.definitions(client: client, environmentDeviceID: environmentDeviceID, includesPairing: true)
                .first { $0.tool.name == name }
        )
    }
}

private let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "mcp-pairing-test")

private func attempt(
    id: String,
    state: PhysicalDevicePairingState,
    method: PhysicalDevicePairingMethod = .qr,
    deviceID: String? = nil
) -> PhysicalDevicePairing {
    PhysicalDevicePairing(
        id: id,
        platform: .android,
        method: method,
        state: state,
        deviceID: deviceID,
        diagnostic: state == .failed
            ? SafeDiagnostic(code: "pairing_rejected", message: "The device refused the pairing.") : nil,
        startedAt: Date(timeIntervalSince1970: 1_800_000_000),
        expiresAt: Date(timeIntervalSince1970: 1_800_000_120)
    )
}

private func ticket(
    id: String = "pairing-1",
    method: PhysicalDevicePairingMethod,
    state: PhysicalDevicePairingState,
    qrPayload: String?
) -> PhysicalDevicePairingTicket {
    PhysicalDevicePairingTicket(
        pairing: attempt(id: id, state: state, method: method),
        qrPayload: qrPayload,
        metadata: metadata
    )
}


private final class OpenedLinks: Sendable {
    private let storage = Mutex<[URL]>([])
    var urls: [URL] { storage.withLock { $0 } }
    func append(_ url: URL) { storage.withLock { $0.append(url) } }
}

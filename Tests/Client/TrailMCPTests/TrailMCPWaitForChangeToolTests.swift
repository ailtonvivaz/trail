import Foundation
import MCP
import Synchronization
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP wait for change tool")
struct TrailMCPWaitForChangeToolTests {
    @Test("schema is closed, bounded like the synchronization wait, and read-only")
    func schemaAndAnnotations() throws {
        let definition = try makeDefinition(client: FakeTrailMCPClient())
        let input = try #require(definition.tool.inputSchema.objectValue)
        let properties = try #require(input["properties"]?.objectValue)
        let topics = try #require(properties["topic"]?.objectValue?["enum"]?.arrayValue)
        let timeout = try #require(properties["timeoutMs"]?.objectValue)

        #expect(definition.tool.name == "wait_for_state_change")
        #expect(input["additionalProperties"] == false)
        #expect(topics == [
            "devices", "sessions", "applicationContext", "permissions", "camera", "microphone", "soundOutput", "locationTrip",
            "locationTripPath", "deviceDrivers",
            "screenReader", "screenReaderCursor", "networkCondition", "hostCameras", "screenGeometry", "location", "locationPlaces",
            "deepLinks", "microphonePresets", "appDataSources", "appDataContent", "appDataTable", "perception", "accessibilityTree",
            "screenGate", "fold", "performance", "simulatorServices", "accessibilitySettings", "reactNative",
            "networkTraffic", "biometricEnrollment", "captures", "commandLink", "applications", "regional", "rotationLock", "crashes",
        ])
        #expect(input["required"] == ["topic"])
        #expect(timeout["maximum"] == .int(Int(SynchronizationLimits.maximumTimeoutMilliseconds)))
        #expect(definition.tool.annotations.readOnlyHint == true)
        #expect(definition.tool.annotations.destructiveHint == false)
        #expect(definition.tool.annotations.openWorldHint == false)
        #expect(definition.tool.outputSchema?.objectValue?["additionalProperties"] == false)
    }

    @Test("without sinceRevision the current value and revision come back at once")
    func currentValue() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeDevices = {
            observedStream([.value(changeDevices(["ios:one"]), revision: 7)])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let result = try await definition.handler(["topic": "devices"])
        let structured = try #require(result.structuredContent?.objectValue)

        #expect(result.isError == false)
        #expect(structured["changed"] == false)
        #expect(structured["revision"] == 7)
        let devices = try #require(structured["value"]?.objectValue?["devices"]?.arrayValue)
        #expect(devices.count == 1)
    }

    @Test("with sinceRevision it waits past stale and old revisions for a greater one")
    func waitsForGreaterRevision() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeDevices = {
            observedStream([
                .value(changeDevices(["ios:one"]), revision: 3),
                .stale(TrailClientError(code: .daemonUnavailable, message: "lost")),
                .current,
                .value(changeDevices(["ios:one", "ios:two"]), revision: 4),
            ])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let result = try await definition.handler([
            "topic": "devices", "sinceRevision": 3, "timeoutMs": 5_000,
        ])
        let structured = try #require(result.structuredContent?.objectValue)

        #expect(structured["changed"] == true)
        #expect(structured["revision"] == 4)
        let devices = try #require(structured["value"]?.objectValue?["devices"]?.arrayValue)
        #expect(devices.count == 2)
    }

    @Test("a lower revision after a stale is a re-read after a daemon restart and counts as a change")
    func restartedDaemon() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeDevices = {
            observedStream([
                .value(changeDevices(["ios:one"]), revision: 40),
                .stale(TrailClientError(code: .daemonUnavailable, message: "lost")),
                .value(changeDevices(["ios:one", "ios:two"]), revision: 1),
            ])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let result = try await definition.handler([
            "topic": "devices", "sinceRevision": 40, "timeoutMs": 5_000,
        ])
        let structured = try #require(result.structuredContent?.objectValue)

        #expect(structured["changed"] == true)
        #expect(structured["revision"] == 1)
    }

    @Test("a timeout answers changed false with the current revision and no value")
    func timeout() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeSessions = {
            observedStream([.value([changeSession("ios:one")], revision: 5)], keepOpen: true)
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let result = try await definition.handler([
            "topic": "sessions", "sinceRevision": 5, "timeoutMs": 50,
        ])
        let structured = try #require(result.structuredContent?.objectValue)

        #expect(result.isError == false)
        #expect(structured["changed"] == false)
        #expect(structured["revision"] == 5)
        #expect(structured["value"] == nil)
    }

    @Test("sessions are wrapped like the sessions tool's list")
    func sessionsShape() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeSessions = {
            observedStream([.value([changeSession("ios:one")], revision: 1)])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let result = try await definition.handler(["topic": "sessions"])
        let sessions = try #require(
            result.structuredContent?.objectValue?["value"]?.objectValue?["sessions"]?.arrayValue
        )

        #expect(sessions.count == 1)
    }

    @Test("applicationContext observes the selected device")
    func applicationContextDevice() async throws {
        let seen = SeenDevices()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeApplicationContext = { deviceID in
            seen.append(deviceID)
            return observedStream([.value(changeContext(deviceID), revision: 2)])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let result = try await definition.handler(["topic": "applicationContext", "deviceId": "ios:one"])

        #expect(result.isError == false)
        #expect(seen.all == ["ios:one"])
        #expect(result.structuredContent?.objectValue?["revision"] == 2)
    }

    @Test("permissions observes the selected device and app and keeps the reading shape")
    func permissionsReading() async throws {
        let seen = SeenDevices()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeAppPermissions = { deviceID, applicationID in
            seen.append("\(deviceID) \(applicationID)")
            return observedStream([
                .value(.available(changePermissions(deviceID, status: .denied)), revision: 3),
                .value(
                    .unavailable(TrailClientError(code: .daemonUnavailable, message: "off", retryable: true)),
                    revision: 4
                ),
                .value(.available(changePermissions(deviceID, status: .granted)), revision: 5),
            ])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let current = try await definition.handler([
            "topic": "permissions", "deviceId": "ios:one", "applicationId": "dev.trail.Sample",
        ])
        let currentValue = try #require(current.structuredContent?.objectValue?["value"]?.objectValue)
        #expect(currentValue["state"] == "available")
        #expect(currentValue["data"]?.objectValue?["bundleID"] == "dev.trail.Sample")

        let unavailable = try await definition.handler([
            "topic": "permissions", "deviceId": "ios:one", "applicationId": "dev.trail.Sample",
            "sinceRevision": 3, "timeoutMs": 5_000,
        ])
        let unavailableStructured = try #require(unavailable.structuredContent?.objectValue)
        #expect(unavailableStructured["changed"] == true)
        #expect(unavailableStructured["revision"] == 4)
        let reading = try #require(unavailableStructured["value"]?.objectValue)
        #expect(reading["state"] == "unavailable")
        #expect(reading["data"] == nil)
        #expect(reading["error"]?.objectValue?["code"] == "daemon_unavailable")
        #expect(seen.all == ["ios:one dev.trail.Sample", "ios:one dev.trail.Sample"])
    }

    @Test("permissions requires applicationId, and applicationId belongs to permissions only")
    func permissionsArguments() async throws {
        let definition = try makeDefinition(client: FakeTrailMCPClient())
        let invalid: [[String: Value]] = [
            ["topic": "permissions", "deviceId": "ios:one"],
            ["topic": "permissions", "deviceId": "ios:one", "applicationId": ""],
            ["topic": "devices", "applicationId": "dev.trail.Sample"],
            ["topic": "applicationContext", "deviceId": "ios:one", "applicationId": "dev.trail.Sample"],
        ]
        for arguments in invalid {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await definition.handler(arguments)
            }
        }
    }

    @Test("each screen and tool topic waits on its reading, with its parameters")
    func screenAndToolTopics() async throws {
        let seen = SeenDevices()
        let missing = TrailClientError(code: .capabilityUnavailable, message: "not here")
        @Sendable func first<Value: Sendable>(_ label: String) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<Value>>, any Error> {
            seen.append(label)
            return observedStream([.value(.unavailable(missing), revision: 5)])
        }
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observePerception = { first("perception \($0) \($1) \($2.map { String($0) } ?? "-")") }
        handlers.observeAccessibilityTree = { deviceID, detail, app, layers, interval in
            first("accessibilityTree \(deviceID) \(detail.rawValue) \(app ?? "-") "
                + "\(layers.map(\.rawValue).sorted().joined(separator: ",")) \(interval.map { String($0) } ?? "-")")
        }
        handlers.observeFold = { first("fold \($0)") }
        handlers.observePerformance = { first("performance \($0) \($1 ?? "-") \($2.map { String($0) } ?? "-")") }
        handlers.observeSimulatorServices = { first("simulatorServices \($0) \($1 ?? "-")") }
        handlers.observeAccessibilitySettings = { first("accessibilitySettings \($0) \($1.rawValue)") }
        handlers.observeReactNative = { first("reactNative \($0) \($1)") }
        handlers.observeNetworkTraffic = { first("networkTraffic \($0)") }
        handlers.observeBiometricEnrollment = { first("biometricEnrollment \($0)") }
        handlers.observeApplications = { first("applications \($0)") }
        handlers.observeRegional = { first("regional \($0)") }
        handlers.observeRotationLock = { first("rotationLock \($0)") }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let cases: [([String: Value], String)] = [
            (
                ["topic": "perception", "applicationId": "dev.trail.Sample", "intervalMs": 500],
                "perception ios:one dev.trail.Sample 500"
            ),
            (
                ["topic": "accessibilityTree", "detail": "full", "include": ["system", "keyboard"]],
                "accessibilityTree ios:one full - keyboard,system -"
            ),
            (["topic": "fold"], "fold ios:one"),
            (["topic": "performance", "processId": 42], "performance ios:one - 42"),
            (["topic": "simulatorServices", "applicationId": "dev.trail.Sample"], "simulatorServices ios:one dev.trail.Sample"),
            (["topic": "accessibilitySettings", "mode": "fast"], "accessibilitySettings ios:one fast"),
            (["topic": "reactNative", "applicationId": "dev.trail.Sample"], "reactNative ios:one dev.trail.Sample"),
            (["topic": "networkTraffic"], "networkTraffic ios:one"),
            (["topic": "biometricEnrollment"], "biometricEnrollment ios:one"),
            (["topic": "applications"], "applications ios:one"),
            (["topic": "regional"], "regional ios:one"),
            (["topic": "rotationLock"], "rotationLock ios:one"),
        ]
        for (arguments, expected) in cases {
            var withDevice = arguments
            withDevice["deviceId"] = "ios:one"
            let result = try await definition.handler(withDevice)
            let value = try #require(result.structuredContent?.objectValue)
            #expect(value["revision"] == 5)
            #expect(value["value"]?.objectValue?["state"] == "unavailable")
            #expect(value["value"]?.objectValue?["error"]?.objectValue?["code"] == "capability_unavailable")
            #expect(seen.all.last == expected)
        }
        #expect(seen.all.count == cases.count)
    }

    @Test("screenGate carries three readings; captures is the gallery without a device")
    func screenGateAndCaptures() async throws {
        let seen = SeenDevices()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeScreenGate = { deviceID in
            seen.append("screenGate \(deviceID)")
            return observedStream([.value(ScreenGate(
                protectedScreen: .available(ProtectedScreenResult(
                    deviceID: deviceID,
                    sessionID: "s1",
                    generation: 1,
                    protectedScreen: nil,
                    metadata: changeMetadata
                )),
                deviceLock: .unavailable(TrailClientError(code: .deviceNotReady, message: "no Session")),
                biometricPrompt: .available(BiometricPromptResult(
                    deviceID: deviceID,
                    sessionID: "s1",
                    generation: 1,
                    active: true,
                    modality: .face,
                    anchor: nil,
                    metadata: changeMetadata
                ))
            ), revision: 8)])
        }
        handlers.observeCaptures = {
            seen.append("captures")
            return observedStream([.value(CaptureListResult(captures: [], metadata: changeMetadata), revision: 2)])
        }
        handlers.observeCommandLink = {
            seen.append("commandLink")
            return observedStream([.value(
                CommandLinkState(
                    location: "/tmp/bin/trail",
                    state: .pointsToAnotherTrail,
                    target: "/Applications/Trail.app/Contents/MacOS/trail",
                    targetExists: true,
                    targetVersion: "1.2.0",
                    channel: .app,
                    message: nil
                ),
                revision: 4
            )])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let gate = try await definition.handler(["topic": "screenGate", "deviceId": "ios:one"])
        let gateValue = try #require(gate.structuredContent?.objectValue?["value"]?.objectValue)
        #expect(gateValue["protectedScreen"]?.objectValue?["state"] == "available")
        #expect(gateValue["deviceLock"]?.objectValue?["state"] == "unavailable")
        #expect(gateValue["biometricPrompt"]?.objectValue?["data"]?.objectValue?["active"] == true)

        let captures = try await definition.handler(["topic": "captures"])
        #expect(captures.structuredContent?.objectValue?["revision"] == 2)
        #expect(captures.structuredContent?.objectValue?["value"]?.objectValue?["captures"] == [])
        #expect(seen.all == ["screenGate ios:one", "captures"])

        let link = try await definition.handler(["topic": "commandLink"])
        #expect(link.structuredContent?.objectValue?["revision"] == 4)
        let linkValue = try #require(link.structuredContent?.objectValue?["value"]?.objectValue)
        #expect(linkValue["state"] == "points_to_another_trail")
        #expect(linkValue["targetVersion"] == "1.2.0")
        #expect(linkValue["targetExists"] == true)
        #expect(seen.all.last == "commandLink")
    }

    @Test("the screen and tool topics refuse arguments they do not take")
    func screenAndToolArguments() async throws {
        let definition = try makeDefinition(client: FakeTrailMCPClient())
        let invalid: [[String: Value]] = [
            ["topic": "perception", "deviceId": "ios:one"],
            ["topic": "reactNative", "deviceId": "ios:one"],
            ["topic": "fold", "deviceId": "ios:one", "applicationId": "dev.trail.Sample"],
            ["topic": "captures", "deviceId": "ios:one"],
            ["topic": "commandLink", "deviceId": "ios:one"],
            ["topic": "perception", "deviceId": "ios:one", "applicationId": "dev.trail.Sample", "intervalMs": 100],
            ["topic": "fold", "deviceId": "ios:one", "intervalMs": 500],
            ["topic": "fold", "deviceId": "ios:one", "detail": "full"],
            ["topic": "perception", "deviceId": "ios:one", "applicationId": "dev.trail.Sample", "include": ["keyboard"]],
            ["topic": "applications", "deviceId": "ios:one", "processId": 12],
            ["topic": "performance", "deviceId": "ios:one", "processId": 0],
            ["topic": "fold", "deviceId": "ios:one", "mode": "fast"],
        ]
        for arguments in invalid {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await definition.handler(arguments)
            }
        }
    }

    @Test("camera observes the selected device and keeps the reading shape")
    func cameraReading() async throws {
        let seen = SeenDevices()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeCamera = { deviceID in
            seen.append(deviceID)
            return observedStream([
                .value(.available(changeCamera(deviceID, state: .off)), revision: 2),
                .value(.available(changeCamera(deviceID, state: .active)), revision: 3),
            ])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let current = try await definition.handler(["topic": "camera", "deviceId": "ios:one"])
        let currentValue = try #require(current.structuredContent?.objectValue?["value"]?.objectValue)
        #expect(currentValue["state"] == "available")
        #expect(currentValue["data"]?.objectValue?["runtime"]?.objectValue?["state"] == "off")

        let changed = try await definition.handler([
            "topic": "camera", "deviceId": "ios:one", "sinceRevision": 2, "timeoutMs": 5_000,
        ])
        let structured = try #require(changed.structuredContent?.objectValue)
        #expect(structured["changed"] == true)
        #expect(structured["revision"] == 3)
        #expect(
            structured["value"]?.objectValue?["data"]?.objectValue?["runtime"]?.objectValue?["state"] == "active"
        )
        #expect(seen.all == ["ios:one", "ios:one"])
    }

    @Test("locationTrip observes the selected device and takes no applicationId")
    func locationTripStatus() async throws {
        let seen = SeenDevices()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeLocationTrip = { deviceID in
            seen.append(deviceID)
            return observedStream([.value(changeTrip(deviceID, phase: .playing), revision: 9)])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let result = try await definition.handler(["topic": "locationTrip", "deviceId": "ios:one"])
        let structured = try #require(result.structuredContent?.objectValue)
        #expect(structured["revision"] == 9)
        #expect(structured["value"]?.objectValue?["phase"] == "playing")
        #expect(seen.all == ["ios:one"])

        for topic in ["camera", "microphone", "locationTrip"] {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await definition.handler([
                    "topic": .string(topic), "deviceId": "ios:one", "applicationId": "dev.trail.Sample",
                ])
            }
        }
    }

    @Test("screenReader and screenReaderCursor observe the selected device as readings")
    func screenReaderTopics() async throws {
        let seen = SeenDevices()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeScreenReader = { deviceID in
            seen.append(deviceID)
            return observedStream([.value(
                .unavailable(TrailClientError(code: .capabilityUnavailable, message: "no reader")),
                revision: 3
            )])
        }
        handlers.observeScreenReaderCursor = { deviceID in
            seen.append("cursor \(deviceID)")
            return observedStream([.value(
                .unavailable(TrailClientError(code: .screenReaderStateMismatch, message: "off")),
                revision: 5
            )])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let state = try await definition.handler(["topic": "screenReader", "deviceId": "ios:one"])
        let stateValue = try #require(state.structuredContent?.objectValue)
        #expect(stateValue["revision"] == 3)
        #expect(stateValue["value"]?.objectValue?["state"] == "unavailable")
        #expect(stateValue["value"]?.objectValue?["error"]?.objectValue?["code"] == "capability_unavailable")

        let cursor = try await definition.handler(["topic": "screenReaderCursor", "deviceId": "ios:one"])
        #expect(cursor.structuredContent?.objectValue?["revision"] == 5)
        #expect(seen.all == ["ios:one", "cursor ios:one"])

        for topic in ["screenReader", "screenReaderCursor", "networkCondition", "hostCameras", "screenGeometry", "location"] {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await definition.handler([
                    "topic": .string(topic), "deviceId": "ios:one", "applicationId": "dev.trail.Sample",
                ])
            }
        }
    }

    @Test("hostCameras waits on one device's Mac camera catalog")
    func hostCamerasTopic() async throws {
        let seen = SeenDevices()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeHostCameras = { deviceID in
            seen.append(deviceID)
            return observedStream([.value(
                .available(HostCameraCatalogResult(
                    deviceID: deviceID,
                    sessionID: "s1",
                    generation: 1,
                    catalog: HostCameraCatalog(authorization: .authorized, devices: [], diagnostics: []),
                    metadata: ResponseMetadata(protocolVersion: .current, correlationID: "c")
                )),
                revision: 4
            )])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let result = try await definition.handler(["topic": "hostCameras", "deviceId": "ios:one"])
        let value = try #require(result.structuredContent?.objectValue)
        #expect(value["revision"] == 4)
        #expect(value["value"]?.objectValue?["state"] == "available")
        #expect(seen.all == ["ios:one"])
    }

    @Test("screenGeometry waits on one device's screen geometry")
    func screenGeometryTopic() async throws {
        let seen = SeenDevices()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeScreenGeometry = { deviceID in
            seen.append(deviceID)
            return observedStream([.value(
                .available(ScreenInfo(
                    deviceID: deviceID,
                    geometry: ScreenGeometry(
                        viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 874, height: 402),
                        scale: 3,
                        orientation: .landscape
                    ),
                    sessionID: "s1",
                    generation: 1,
                    capturedAtMonotonicNanoseconds: 1,
                    metadata: ResponseMetadata(protocolVersion: .current, correlationID: "c")
                )),
                revision: 6
            )])
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        let result = try await definition.handler(["topic": "screenGeometry", "deviceId": "ios:one"])
        let value = try #require(result.structuredContent?.objectValue)
        #expect(value["revision"] == 6)
        #expect(value["value"]?.objectValue?["state"] == "available")
        #expect(seen.all == ["ios:one"])
    }

    @Test("crashes is refused and points to the crash tools")
    func crashesRefused() async throws {
        let definition = try makeDefinition(client: FakeTrailMCPClient())

        do {
            _ = try await definition.handler(["topic": "crashes"])
            Issue.record("crashes unexpectedly succeeded.")
        } catch let error as TrailMCPArgumentError {
            #expect(error.message.contains("list_crashes"))
        }
    }

    @Test("a device on a global topic and an unbounded timeout are invalid arguments")
    func invalidArguments() async throws {
        let definition = try makeDefinition(client: FakeTrailMCPClient())
        let invalid: [[String: Value]] = [
            ["topic": "devices", "deviceId": "ios:one"],
            ["topic": "devices", "timeoutMs": 0],
            ["topic": "devices", "timeoutMs": .int(Int(SynchronizationLimits.maximumTimeoutMilliseconds) + 1)],
            ["topic": "unknown"],
            ["topic": "devices", "extra": true],
        ]
        for arguments in invalid {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await definition.handler(arguments)
            }
        }
    }

    @Test("a stream failure reaches the caller as its typed error")
    func streamFailure() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeDevices = {
            AsyncThrowingStream { $0.finish(throwing: TrailClientError(code: .daemonUnavailable, message: "gone")) }
        }
        let definition = try makeDefinition(client: FakeTrailMCPClient(handlers: handlers))

        await #expect(throws: TrailClientError.self) {
            _ = try await definition.handler(["topic": "devices"])
        }
    }

    private func makeDefinition(client: any TrailMCPClient) throws -> TrailMCPToolDefinition {
        try #require(WaitForChangeTool.definitions(client: client, environmentDeviceID: nil).first)
    }
}

private final class SeenDevices: Sendable {
    private let state = Mutex<[String]>([])
    var all: [String] { state.withLock { $0 } }
    func append(_ deviceID: String) { state.withLock { $0.append(deviceID) } }
}

private func observedStream<Value: Sendable>(
    _ elements: [TrailObserved<Value>],
    keepOpen: Bool = false
) -> AsyncThrowingStream<TrailObserved<Value>, any Error> {
    AsyncThrowingStream { continuation in
        for element in elements { continuation.yield(element) }
        guard keepOpen else {
            continuation.finish()
            return
        }
        // Stays open like a live connection; cancelling the consumer ends it.
        let idle = Task {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                // Cancelled: the consumer is done.
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in idle.cancel() }
    }
}

private let changeMetadata = ResponseMetadata(protocolVersion: .current, correlationID: "corr-change")

private func changeDevices(_ identifiers: [String]) -> DeviceList {
    DeviceList(
        devices: identifiers.map { identifier in
            DeviceDescriptor(
                deviceID: identifier,
                reference: identifier,
                platform: .ios,
                environment: .simulator,
                name: identifier,
                runtime: "iOS 27.2",
                observedState: .started,
                bootIdentity: "boot-\(identifier)",
                sessionReadiness: .ready,
                diagnostic: nil,
                observedMonotonicNanoseconds: 1
            )
        },
        diagnostics: [],
        metadata: changeMetadata
    )
}

private func changeSession(_ deviceID: String) -> SessionSnapshot {
    SessionSnapshot(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        daemonBootID: "daemon-test",
        generation: 1,
        bootIdentity: "boot-\(deviceID)",
        state: .ready,
        readiness: .ready,
        owners: [],
        claims: [],
        refcount: 0,
        health: .healthy,
        createdMonotonicNanoseconds: 100,
        idleSinceMonotonicNanoseconds: 101,
        lastFailure: nil,
        staleReleaseCount: 0
    )
}

private func changePermissions(_ deviceID: String, status: PermissionStatus) -> AppPermissionsResult {
    AppPermissionsResult(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        generation: 1,
        bundleID: "dev.trail.Sample",
        permissions: [
            AppPermission(
                kind: .camera,
                status: status,
                settableStatuses: [.notDetermined, .denied, .granted],
                nativeIdentifiers: ["kTCCServiceCamera"],
                impacts: [.notDetermined: .none, .denied: .none, .granted: .none]
            ),
        ],
        note: nil,
        metadata: changeMetadata
    )
}

private func changeCamera(_ deviceID: String, state: CameraRuntimeState) -> CameraRuntimeHealthResult {
    CameraRuntimeHealthResult(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        generation: 1,
        healthy: true,
        runtime: CameraRuntimeSnapshot(state: state),
        metadata: changeMetadata
    )
}

private func changeTrip(_ deviceID: String, phase: LocationTripPhase) -> LocationTripStatus {
    LocationTripStatus(
        deviceID: deviceID,
        phase: phase,
        currentSegmentIndex: nil,
        currentCoordinates: nil,
        elapsedMilliseconds: 0,
        distanceMeters: 0,
        pathDistanceMeters: 0,
        remainingMeters: 0,
        fractionCompleted: 0,
        mode: nil,
        effectiveSpeedMetersPerSecond: nil,
        failureDescription: nil,
        metadata: changeMetadata
    )
}

private func changeContext(_ deviceID: String) -> ApplicationContextSnapshot {
    ApplicationContextSnapshot(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        sessionGeneration: 1,
        surface: .home,
        surfaceApplicationID: nil,
        selectedApplicationID: nil,
        applicationPresence: nil,
        observationGeneration: nil,
        observationSequence: nil,
        observedAtMonotonicNanoseconds: nil,
        health: .healthy,
        lastFailureCode: nil,
        metrics: ApplicationContextMetrics(
            eventCount: 0,
            pullCount: 0,
            recoveryCount: 0,
            ignoredObservationCount: 0
        ),
        metadata: changeMetadata
    )
}

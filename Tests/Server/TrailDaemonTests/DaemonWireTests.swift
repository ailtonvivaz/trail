import Foundation
import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
import TrailAPITypes
@testable import TrailDaemon

@Suite("Daemon REST and WebSocket wire")
struct DaemonWireTests {
    @Test("Device stop route invalidates the active hold before provider shutdown")
    func deviceStopQuiescesHoldBeforeProvider() async throws {
        let fixture = try Fixture.make()
        let hold = try await fixture.application.openSessionHold(
            connectionID: "device-stop-hold",
            deviceID: fixture.device.deviceID,
            owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "device-stop-tests",
                operation: "hold",
                correlationID: "corr-device-stop-hold"
            )
        )
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-device-stop")
        )

        let output = try await handler.stopDevice(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: fixture.device.deviceID.rawValue))
        ))

        guard case let .ok(response) = output else {
            Issue.record("Expected device stop to succeed.")
            _ = await (await fixture.application.beginShutdown()).value
            return
        }
        let responseBody = try response.body.json
        #expect(responseBody.device.observedState == .stopped)
        #expect(!responseBody.alreadyStopped)
        let release = await hold.close(reason: .clientRequest)
        #expect(release.reason == .invalidated)

        let events = await fixture.adapter.recordedEvents()
        let teardown = try #require(events.first { $0.stage == .shutdownComplete })
        let providerStop = try #require(events.first { $0.stage == .stop })
        #expect(teardown.sequence < providerStop.sequence)
        #expect(try await fixture.application.sessionSnapshots().isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A session can filter crash history by a disconnected device's canonical ID")
    func disconnectedCrashHistory() async throws {
        let fixture = try Fixture.make()
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-crash-history")
        )
        let output = try await handler.listCrashes(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: "@session:mcp-reader:ios-simulator:disconnected"))
        ))
        if case .default = output {
            Issue.record("A canonical crash filter required a connected device")
        }
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Device stop resolves a human selector to the canonical device")
    func deviceStopResolvesSelector() async throws {
        let fixture = try Fixture.make()
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-device-stop-name")
        )

        let output = try await handler.stopDevice(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: fixture.device.name))
        ))

        guard case let .ok(response) = output else {
            Issue.record("Expected device stop by name to succeed.")
            _ = await (await fixture.application.beginShutdown()).value
            return
        }
        let responseBody = try response.body.json
        #expect(responseBody.device.deviceId == fixture.device.deviceID.rawValue)
        #expect(responseBody.device.observedState == .stopped)

        // A stopped device is still named by its human selector.
        let restart = try await handler.startDevice(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: fixture.device.name))
        ))
        guard case let .ok(startResponse) = restart else {
            Issue.record("Expected starting the stopped device by name to succeed.")
            _ = await (await fixture.application.beginShutdown()).value
            return
        }
        let started = try startResponse.body.json
        #expect(started.device.deviceId == fixture.device.deviceID.rawValue)
        #expect(!started.alreadyStarted)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Device restart route invalidates the active hold before the provider restarts")
    func deviceRestartQuiescesHoldBeforeProvider() async throws {
        let fixture = try Fixture.make()
        let hold = try await fixture.application.openSessionHold(
            connectionID: "device-restart-hold",
            deviceID: fixture.device.deviceID,
            owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "device-restart-tests",
                operation: "hold",
                correlationID: "corr-device-restart-hold"
            )
        )
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-device-restart")
        )

        let output = try await handler.restartDevice(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: fixture.device.name))
        ))

        guard case let .ok(response) = output else {
            Issue.record("Expected device restart to succeed.")
            _ = await (await fixture.application.beginShutdown()).value
            return
        }
        let responseBody = try response.body.json
        #expect(response.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(responseBody.device.deviceId == fixture.device.deviceID.rawValue)
        #expect(responseBody.device.observedState == .started)
        #expect(!responseBody.wasStopped)
        let release = await hold.close(reason: .clientRequest)
        #expect(release.reason == .invalidated)

        let events = await fixture.adapter.recordedEvents()
        let teardown = try #require(events.first { $0.stage == .shutdownComplete })
        let providerStop = try #require(events.first { $0.stage == .stop })
        let providerStart = try #require(events.first { $0.stage == .start })
        #expect(teardown.sequence < providerStop.sequence)
        #expect(providerStop.sequence < providerStart.sequence)
        #expect(try await fixture.application.sessionSnapshots().isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A device that restarts inside its Session keeps the hold (and the stream) through the reboot")
    func deviceRestartInsideSessionKeepsHold() async throws {
        let fixture = try Fixture.make()
        await fixture.adapter.setRestartsInSession(true)
        let hold = try await fixture.application.openSessionHold(
            connectionID: "device-warm-restart-hold",
            deviceID: fixture.device.deviceID,
            owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "device-restart-tests",
                operation: "hold",
                correlationID: "corr-device-warm-restart-hold"
            )
        )
        let before = try #require(try await fixture.application.sessionSnapshots().first)
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-device-warm-restart")
        )

        let output = try await handler.restartDevice(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: fixture.device.name))
        ))

        guard case .ok = output else {
            Issue.record("Expected device restart to succeed.")
            _ = await (await fixture.application.beginShutdown()).value
            return
        }
        let after = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(after.sessionID == before.sessionID)
        #expect(after.generation == before.generation)
        #expect(await fixture.adapter.inSessionRestarts() == [before.sessionID])
        let release = await hold.close(reason: .clientRequest)
        #expect(release.reason == .clientRequest)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("device selectors resolve to canonical identity across Tools and Application")
    func selectorsResolveForToolsAndApplication() async throws {
        let applicationFixture = try Fixture.make()
        let applicationHandler = DaemonOpenAPIHandler(
            application: applicationFixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-selector")
        )
        let applicationOutput = try await applicationHandler.listApplications(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: applicationFixture.device.name,
                clientKind: .test,
                clientInstanceId: "selector-application"
            ))
        ))
        guard case let .default(statusCode, response) = applicationOutput else {
            Issue.record("The fake Runtime should reject Application after selector resolution")
            _ = await (await applicationFixture.application.beginShutdown()).value
            return
        }
        #expect(statusCode == 503)
        #expect(try response.body.json.error.code == .capabilityUnavailable)
        let applicationCreates = await applicationFixture.adapter.recordedEvents().filter {
            $0.stage == .create && $0.deviceID == applicationFixture.device.deviceID
        }
        #expect(applicationCreates.count == 1)
        let sessions = try await applicationFixture.application.sessionSnapshots()
        #expect(sessions.count == 1)
        #expect(sessions[0].deviceID == applicationFixture.device.deviceID)
        #expect(sessions[0].refcount == 0)
        _ = await (await applicationFixture.application.beginShutdown()).value

        let toolsFixture = try Fixture.make()
        let toolsHandler = DaemonOpenAPIHandler(
            application: toolsFixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-selector")
        )
        let toolsOutput = try await toolsHandler.listToolCapabilities(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: DeviceCatalog.automaticSelector,
                clientKind: .test,
                clientInstanceId: "selector-tools"
            ))
        ))
        let tools = try #require(Self.okToolCapabilities(toolsOutput)).body.json
        #expect(tools.deviceId == toolsFixture.device.deviceID.rawValue)
        _ = await (await toolsFixture.application.beginShutdown()).value
    }

    @Test("log follow resolves an automatic selector and emits canonical Session identity")
    func logFollowSelectorResolvesCanonicalIdentity() async throws {
        let fixture = try Fixture.make()
        let wire = try DaemonLogFollowWireSession(
            application: fixture.application,
            connectionID: "selector-log-follow",
            selectedProtocolVersion: .current,
            maximumMessageBytes: 16_384,
            logger: TrailLogger(.daemon, "tests")
        )
        var outbound = wire.outbound.makeAsyncIterator()
        let version = ProtocolVersion.current

        await wire.receiveText(
            #"{"version":{"major":\#(version.major),"minor":\#(version.minor)},"type":"logs.follow","requestId":"selector-log-request","deviceId":"@started","clientKind":"test","clientInstanceId":"selector-log-client","scope":"device"}"#
        )

        let response = try #require(try await outbound.next())
        let opened = try JSONDecoder().decode(LogOpenedEnvelope.self, from: Data(response.text.utf8))
        #expect(!response.terminal)
        #expect(opened.type == "logs.opened")
        #expect(opened.session.deviceId == fixture.device.deviceID.rawValue)
        #expect(!opened.session.sessionId.isEmpty)
        #expect(opened.session.generation > 0)

        await wire.disconnect()
        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.deviceID == fixture.device.deviceID)
        #expect(snapshot.refcount == 0)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("request guard applies exact Host, absent Origin, bearer auth, and version negotiation")
    func requestGuardPolicy() async throws {
        let token = DaemonBearerToken.generate()
        let guardPolicy = DaemonRequestGuard(
            policy: DaemonRequestSecurityPolicy(
                expectedHost: "127.0.0.1:49152",
                bearerToken: token
            )
        )

        let selected = try await guardPolicy.authorize(
            host: "127.0.0.1:49152",
            origin: nil,
            authorization: "Bearer \(token.rawValue)",
            requestedProtocolVersion: "\(ProtocolVersion.current.major).\(ProtocolVersion.current.minor)"
        )
        #expect(selected == .current)

        await Self.expectWireError(.forbidden) {
            _ = try await guardPolicy.authorize(
                host: "localhost:49152",
                origin: nil,
                authorization: "Bearer \(token.rawValue)",
                requestedProtocolVersion: DaemonWireProtocol.currentText
            )
        }
        await Self.expectWireError(.forbidden) {
            _ = try await guardPolicy.authorize(
                host: "127.0.0.1:49152",
                origin: "",
                authorization: "Bearer \(token.rawValue)",
                requestedProtocolVersion: DaemonWireProtocol.currentText
            )
        }
        await Self.expectWireError(.unauthenticated) {
            _ = try await guardPolicy.authorize(
                host: "127.0.0.1:49152",
                origin: nil,
                authorization: "Bearer wrong",
                requestedProtocolVersion: DaemonWireProtocol.currentText
            )
        }
    }

    @Test("REST handlers map health, discovery, probe, Tools, Session snapshots, and shutdown")
    func restHandlersMapTheDomain() async throws {
        let fixture = try Fixture.make()
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-rest")
        )

        let healthOutput = try await handler.getHealth(.init(headers: .init(
            xTrailProtocolVersion: DaemonWireProtocol.currentText
        )))
        let healthResponse = try #require(Self.okHealth(healthOutput))
        let health = try healthResponse.body.json
        #expect(healthResponse.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(health.daemonBootId == "daemon-wire-boot")
        #expect(health.metadata.correlationId == "corr-rest")
        #expect(health.metadata.protocolVersion == DaemonWireMapper.protocolVersion(.current))
        #expect(health.adapters.map(\.adapterId) == ["fake-ios-simulator"])

        let readinessOutput = try await handler.getHostReadiness(.init(headers: .init(
            xTrailProtocolVersion: DaemonWireProtocol.currentText
        )))
        guard case let .ok(readinessResponse) = readinessOutput else {
            Issue.record("Expected host readiness to succeed.")
            _ = await (await fixture.application.beginShutdown()).value
            return
        }
        let readiness = try readinessResponse.body.json
        #expect(readinessResponse.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(readiness.canUseTrail)
        #expect(readiness.probes.map(\.adapterId) == ["fake-ios-simulator"])
        #expect(readiness.probes.map(\.platform) == [.ios])
        #expect(readiness.probes.map(\.status) == [.ready])
        #expect(readiness.probes.map(\.availableDeviceCount) == [1])
        #expect(try await fixture.application.sessionSnapshots().isEmpty)

        let devicesOutput = try await handler.listDevices(.init(headers: .init(
            xTrailProtocolVersion: DaemonWireProtocol.currentText
        )))
        let devices = try #require(Self.okDevices(devicesOutput)).body.json
        #expect(devices.devices.count == 1)
        #expect(devices.devices[0].deviceId == fixture.device.deviceID.rawValue)
        #expect(devices.devices[0].platform == .ios)
        #expect(devices.devices[0].environment == .simulator)
        #expect(devices.devices[0].observedMonotonicNanoseconds == 7)

        let startOutput = try await handler.startDevice(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: fixture.device.deviceID.rawValue))
        ))
        guard case let .ok(startResponse) = startOutput else {
            Issue.record("Expected the canonical device-start route to succeed.")
            _ = await (await fixture.application.beginShutdown()).value
            return
        }
        let started = try startResponse.body.json
        #expect(startResponse.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(started.device.deviceId == fixture.device.deviceID.rawValue)
        #expect(started.alreadyStarted)
        #expect(try await fixture.application.sessionSnapshots().isEmpty)

        let probeOutput = try await handler.probeSession(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "wire-tests"
            ))
        ))
        let probe = try #require(Self.okProbe(probeOutput)).body.json
        #expect(probe.released)
        #expect(probe.session.refcount == 1)
        #expect(probe.session.owners.first?.operation == "session.probe")
        #expect(probe.session.owners.first?.correlationId == "corr-rest")
        #expect(probe.roundTripMilliseconds >= 0)
        // The fake platform has no lock that holds a Session back.
        #expect(probe.deviceLock == nil)

        // Nor protected screens: the read answers through a Session, with no protectedScreen.
        let protectedOutput = try await handler.getProtectedScreen(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "wire-tests"
            ))
        ))
        guard case let .ok(protectedResponse) = protectedOutput else {
            Issue.record("Expected the protected-screen read to succeed.")
            _ = await (await fixture.application.beginShutdown()).value
            return
        }
        let protected = try protectedResponse.body.json
        #expect(protected.deviceId == fixture.device.deviceID.rawValue)
        #expect(protected.protectedScreen == nil)
        #expect(protected.generation >= 1)
        // A platform without protected screens shows everything in its capture.
        #expect(protected.captureShowsProtectedScreens == true)
        let currentProtectedOutput = try await handler.getProtectedScreen(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "wire-tests"
            ))
        ))
        guard case let .ok(currentProtectedResponse) = currentProtectedOutput else {
            Issue.record("Expected the 1.52 protected-screen read to succeed.")
            _ = await (await fixture.application.beginShutdown()).value
            return
        }
        // A platform without protected screens shows everything in its capture.
        #expect(try currentProtectedResponse.body.json.captureShowsProtectedScreens == true)

        let toolsOutput = try await handler.listToolCapabilities(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "wire-tests"
            ))
        ))
        let toolsResponse = try #require(Self.okToolCapabilities(toolsOutput))
        let tools = try toolsResponse.body.json
        #expect(toolsResponse.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(tools.providerId == "wire-ios-tools")
        #expect(tools.deviceId == fixture.device.deviceID.rawValue)
        #expect(tools.capabilities.map(\.capabilityId) == [.appData, .logs])
        let logs = try #require(tools.capabilities.first(where: { $0.capabilityId == .logs }))
        #expect(logs.status == .degraded)
        #expect(logs.operations.map(\.operationId) == ["backfill", "follow"])
        #expect(logs.operations.map(\.status) == [.ready, .unavailable])
        #expect(tools.metadata.correlationId == "corr-rest")
        #expect(tools.metadata.protocolVersion == DaemonWireMapper.protocolVersion(.current))

        let sessionsOutput = try await handler.listSessions(.init(headers: .init(
            xTrailProtocolVersion: DaemonWireProtocol.currentText
        )))
        let sessions = try #require(Self.okSessions(sessionsOutput)).body.json.sessions
        #expect(sessions.count == 1)
        #expect(sessions[0].refcount == 0)
        #expect(sessions[0].owners.isEmpty)

        let shutdownOutput = try await handler.shutdownDaemon(.init(headers: .init(
            xTrailProtocolVersion: DaemonWireProtocol.currentText
        )))
        let shutdown = try #require(Self.acceptedShutdown(shutdownOutput)).body.json
        #expect(shutdown.accepted)
        #expect(shutdown.daemonBootId == "daemon-wire-boot")
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("log backfill forwards request/session metadata")
    func logBackfillWireContract() async throws {
        let fixture = try Fixture.make()
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-log")
        )
        let request = Components.Schemas.LogBackfillRequest(
            deviceId: fixture.device.deviceID.rawValue,
            clientKind: .test,
            clientInstanceId: "wire-log-tests",
            scope: .application,
            applicationId: "com.example.trail",
            limit: 2,
            lookbackSeconds: 17
        )

        let output = try await handler.readLogBackfill(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(request)
        ))
        let response = try #require(Self.okLogBackfill(output))
        #expect(response.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        let body = try response.body.json
        #expect(body.deviceId == fixture.device.deviceID.rawValue)
        #expect(body.scope == .application)
        #expect(body.applicationId == "com.example.trail")
        #expect(body.limit == 2)
        #expect(body.lookbackSeconds == 17)
        #expect(body.entries.map(\.raw) == ["recent", "older"])
        #expect(body.metadata.correlationId == "corr-log")
        #expect(body.metadata.protocolVersion == DaemonWireMapper.protocolVersion(.current))

        let observation = try #require(await fixture.logProbe.observation())
        let expectedRequest = try LogBackfillRequest(
            scope: .application,
            applicationID: "com.example.trail",
            limit: 2,
            lookbackSeconds: 17
        )
        #expect(observation.request == expectedRequest)
        #expect(body.sessionId == observation.context.sessionID)
        #expect(body.generation == Int(observation.context.generation))

        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)

        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("App Data handlers preserve request and Session identity")
    func appDataWireContract() async throws {
        let fixture = try Fixture.make()
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-app-data")
        )
        let output = try await handler.listAppDataSources(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "wire-app-data",
                applicationId: "com.example.trail"
            ))
        ))
        guard case let .ok(response) = output else {
            Issue.record("Expected App Data source response")
            return
        }
        let body = try response.body.json
        #expect(response.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(body.deviceId == fixture.device.deviceID.rawValue)
        #expect(body.applicationId == "com.example.trail")
        #expect(body.sources.map(\.sourceId) == ["Library/Preferences/com.example.trail.plist"])
        #expect(body.metadata.protocolVersion == DaemonWireMapper.protocolVersion(.current))

        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("log backfill maps application_not_running without retaining a Session")
    func logBackfillApplicationNotRunning() async throws {
        let fixture = try Fixture.make(logError: TrailError(
            code: .applicationNotRunning,
            message: "The requested application is not running.",
            retryable: true,
            details: [.init(key: "applicationId", value: "com.example.trail")],
            causes: [.applicationNotRunning]
        ))
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-log-failure")
        )
        let output = try await handler.readLogBackfill(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "wire-log-failure",
                scope: .application,
                applicationId: "com.example.trail",
                limit: 1,
                lookbackSeconds: 5
            ))
        ))

        let failure = try #require(Self.defaultLogBackfill(output))
        let failureEnvelope = try failure.response.body.json
        #expect(failure.statusCode == 409)
        #expect(failureEnvelope.ok == false)
        #expect(failureEnvelope.error.code == .applicationNotRunning)
        #expect(failureEnvelope.error.retryable)
        #expect(failureEnvelope.error.correlationId == "corr-log-failure")
        #expect(failureEnvelope.error.details == [
            .init(key: "applicationId", value: "com.example.trail")
        ])
        #expect(failureEnvelope.error.causes == [.applicationNotRunning])

        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A 0.2 client cannot authorize a Scenario on a 0.3 daemon")
    func scenarioRequiresCompatibleClient() async throws {
        let fixture = try Fixture.make()
        try await closingOnExit({ _ = await (await fixture.application.beginShutdown()).value }) {
            let handler = DaemonOpenAPIHandler(
                application: fixture.application,
                correlationGenerator: FixedCorrelationIDGenerator(value: "corr-scenario")
            )
            let output = try await SessionCallConfirmation.$isConfirmed.withValue(true) {
                try await handler.startScenarioRun(.init(
                    headers: .init(xTrailProtocolVersion: "0.2", trailConfirm: true),
                    body: .json(.init(
                        deviceId: fixture.device.deviceID.rawValue, clientKind: .mcp, clientInstanceId: "example",
                        source: "name: Example\napp: com.example.app\nsteps:\n  - erase_app: { operation: clear_data }",
                        fileName: "example.trail", env: .init(additionalProperties: [:])
                    ))
                ))
            }
            guard case let .default(statusCode, response) = output else {
                Issue.record("Expected the daemon to refuse the incompatible client.")
                return
            }
            #expect(statusCode == 426)
            #expect(response.headers.xTrailProtocolVersion == "0.3")
            #expect(try response.body.json.error.code == .protocolMismatch)
            #expect(await fixture.adapter.recordedEvents().isEmpty)
        }
    }

    @Test("major mismatch and malformed protocol versions use the stable error envelope")
    func protocolErrorsAreStable() async throws {
        let fixture = try Fixture.make()
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-version")
        )

        let mismatch = try await handler.getHealth(.init(headers: .init(
            xTrailProtocolVersion: "2.0"
        )))
        let mismatchFailure = try #require(Self.defaultHealth(mismatch))
        #expect(mismatchFailure.statusCode == 426)
        let mismatchEnvelope = try mismatchFailure.response.body.json
        #expect(!mismatchEnvelope.ok)
        #expect(mismatchEnvelope.error.code == .protocolMismatch)
        #expect(mismatchEnvelope.error.correlationId == "corr-version")
        #expect(mismatchFailure.response.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)

        let malformed = try await handler.getHealth(.init(headers: .init(
            xTrailProtocolVersion: "one"
        )))
        let malformedFailure = try #require(Self.defaultHealth(malformed))
        #expect(malformedFailure.statusCode == 400)
        #expect(try malformedFailure.response.body.json.error.code == .invalidArgument)

        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("wire errors retain safe context and redact unapproved detail keys")
    func errorMappingRedactsDetails() throws {
        let mapped = DaemonWireMapper.wireError(
            TrailError(
                code: .runnerUnavailable,
                message: "The Runner is unavailable.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: "ios-simulator:device"),
                    .init(key: "cleanupResource", value: "android-emulator-frames"),
                    .init(key: "cleanupCode", value: "timeout"),
                    .init(key: "token", value: "must-not-cross-wire"),
                    .init(key: "path", value: "/private/path"),
                ],
                causes: [.timeout]
            ),
            correlationID: "corr-redaction"
        )

        #expect(mapped.statusCode == 503)
        #expect(mapped.envelope.error.retryable)
        #expect(mapped.envelope.error.details == [
            .init(key: "deviceId", value: "ios-simulator:device"),
            .init(key: "cleanupResource", value: "android-emulator-frames"),
            .init(key: "cleanupCode", value: "timeout"),
        ])
        #expect(mapped.envelope.error.causes == [.timeout])
    }

    @Test("an accessibility node carries its activation point across the wire")
    func accessibilityNodeCarriesActivationPoint() throws {
        // The point UIKit itself would tap. The centre of the frame is NOT the same place: on a
        // Settings switch row the frame spans the row (centre x 201) and the switch sits at
        // x 336. Measured on iOS 26.2 — tapping the centre toggled 0 of 4 switches,
        // tapping the activation point toggled 4 of 4.
        let node = try TrailTools.AccessibilityNode(
            index: 0,
            depth: 0,
            role: "AXCheckBox",
            label: "Texto em Negrito",
            frameInScreenPoints: try ScreenRect(x: 36, y: 146, width: 330, height: 28),
            activationPointInScreenPoints: try ScreenPoint(x: 336.5, y: 160.3),
            secure: false
        )
        let wire = try DaemonWireMapper.accessibilityHitTest(
            TrailTools.AccessibilityHitTestResult(
                deviceID: try DeviceID(validating: "ios-simulator:device"),
                sessionID: "session-ax",
                generation: 1,
                point: try NormalizedPoint(x: 0.5, y: 0.2),
                geometry: try ScreenGeometry(
                    viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 402, height: 874),
                    scale: 3
                ),
                node: node
            ),
            correlationID: "corr-ax-activation",
            protocolVersion: .init(major: 0, minor: 1)
        )
        let point = try #require(wire.node?.activationPointInScreenPoints)
        #expect(point.x == 336.5)
        #expect(point.y == 160.3)
    }

    @Test("the canonical tree crosses the wire nested, with traits, reading order and no empty keys")
    func canonicalAccessibilityTreeCrossesTheWire() throws {
        let payload = try TrailTools.AccessibilityTreePayload(
            geometry: try ScreenGeometry(
                viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 402, height: 874),
                scale: 3
            ),
            nodes: [
                TrailTools.AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Sample"),
                TrailTools.AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXGroup"),
                TrailTools.AccessibilityNode(
                    index: 2, parentIndex: 1, depth: 2, role: "AXCheckBox", subrole: "AXSwitch",
                    label: "Wi-Fi", value: "1", checkable: true, checked: true
                ),
            ],
            applicationID: "com.trail.sample",
            truncationReason: "probe_limit"
        )
        let result = TrailTools.AccessibilityTreeResult(
            deviceID: try DeviceID(validating: "ios-simulator:device"),
            sessionID: "session-ax",
            generation: 1,
            document: TrailTools.AccessibilityTreeBuilder.document(
                from: payload,
                namespace: .iOSSimulator,
                options: .standard
            )
        )
        let wire = try DaemonWireMapper.accessibilityTree(
            result,
            correlationID: "corr-ax-tree",
            protocolVersion: .init(major: 0, minor: 1)
        )
        #expect(wire.platform.rawValue == "ios")
        #expect(wire.applicationId == "com.trail.sample")
        #expect(wire.collapsedElements == 1)
        #expect(wire.elementCount == 2)
        #expect(wire.truncation?.rawValue == "probe_limit")
        let app = try #require(wire.elements.first)
        let toggle = try #require(app.children?.first)
        #expect(toggle.id == "e2")
        #expect(toggle.role.rawValue == "switch")
        #expect(toggle.traits == ["checkable", "checked"])
        #expect(toggle.readingOrder == 1)
        #expect(app.traits == nil)
        #expect(toggle.children == nil)
    }

    @Test("heading and check state cross the wire")
    func accessibilitySemanticFlagsCrossTheWire() throws {
        let node = try TrailTools.AccessibilityNode(
            index: 0,
            depth: 0,
            role: "AXCheckBox",
            value: "1",
            heading: false,
            checkable: true,
            checked: true
        )
        func tree() throws -> Components.Schemas.AccessibilityHitTestResponse {
            try DaemonWireMapper.accessibilityHitTest(
                TrailTools.AccessibilityHitTestResult(
                    deviceID: try DeviceID(validating: "ios-simulator:device"),
                    sessionID: "session-ax",
                    generation: 1,
                    point: try NormalizedPoint(x: 0.5, y: 0.5),
                    geometry: try ScreenGeometry(
                        viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 402, height: 874),
                        scale: 3
                    ),
                    node: node
                ),
                correlationID: "corr-ax-flags",
                protocolVersion: .init(major: 0, minor: 1)
            )
        }
        let current = try #require(try tree().node)
        #expect(current.heading == false)
        #expect(current.checkable == true)
        #expect(current.checked == true)
    }

    @Test("a subprocess timeout names the program that hung")
    func subprocessTimeoutNamesTheExecutable() throws {
        // This is the shape `SubprocessCommandExecutor` produces, and on a machine that is not
        // the author's it is the whole report: a colleague's Runner failed three times and the
        // evidence said only "The operation exceeded its deadline." with `operation=subprocess`,
        // which cannot distinguish a stalled xcodebuild from a stalled simctl.
        let mapped = DaemonWireMapper.wireError(
            TrailError(
                code: .timeout,
                message: "The operation exceeded its deadline.",
                retryable: true,
                details: [
                    .init(key: "operation", value: "subprocess"),
                    .init(key: "executable", value: "/usr/bin/xcodebuild"),
                ]
            ),
            correlationID: "corr-subprocess-timeout"
        )

        let details = Dictionary(
            uniqueKeysWithValues: mapped.envelope.error.details.map { ($0.key, $0.value) }
        )
        #expect(details == [
            "operation": "subprocess",
            "executable": "/usr/bin/xcodebuild",
        ])
    }

    @Test("text the iOS keyboard cannot type says which character and where")
    func untypeableCharacterKeepsCharacterAndOffset() throws {
        let mapped = DaemonWireMapper.wireError(
            TrailError(
                code: .inputUnsupported,
                message: "The iOS keyboard has no key for this character.",
                details: [
                    .init(key: "reason", value: "untypeable_character"),
                    .init(key: "unsupportedCharacter", value: "😀"),
                    .init(key: "characterOffset", value: "4"),
                ]
            ),
            correlationID: "corr-untypeable"
        )

        let details = Dictionary(
            uniqueKeysWithValues: mapped.envelope.error.details.map { ($0.key, $0.value) }
        )
        #expect(details == [
            "reason": "untypeable_character",
            "unsupportedCharacter": "😀",
            "characterOffset": "4",
        ])
    }

    @Test("a failed fill says what was asked and what the field kept")
    func fillVerificationFailureKeepsExpectedAndObserved() throws {
        // Measured on a simulator: the error reached the CLI with only `actionId`,
        // because the detail allowlist dropped the two keys that say what went wrong.
        let mapped = DaemonWireMapper.wireError(
            TrailError(
                code: .fillVerificationFailed,
                message: "The field does not hold the requested text after the fill.",
                details: [
                    .init(key: "actionId", value: "a-1"),
                    .init(key: "expectedText", value: "GRU"),
                    .init(key: "observedText", value: "Florianopolis - FLGRU"),
                    .init(key: "attempts", value: "2"),
                ]
            ),
            correlationID: "corr-fill"
        )

        let details = Dictionary(
            uniqueKeysWithValues: mapped.envelope.error.details.map { ($0.key, $0.value) }
        )
        #expect(mapped.statusCode == 409)
        #expect(details == [
            "actionId": "a-1",
            "expectedText": "GRU",
            "observedText": "Florianopolis - FLGRU",
            "attempts": "2",
        ])
    }

    @Test("an agent projection travels lean; a canonical snapshot travels whole")
    func agentProjectionWireForm() throws {
        let canonical = try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: "app.vivaz.sample",
                geometry: try ScreenGeometry(
                    viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 393, height: 852),
                    scale: 3
                ),
                nodes: [
                    PlatformPerceptionNode(
                        index: 0, parentIndex: nil, role: .application, platformRole: "Application",
                        frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 393, height: 852), enabled: true
                    ),
                    PlatformPerceptionNode(
                        index: 1, parentIndex: 0, role: .button, platformRole: "Button", label: "Go",
                        frameInScreenPoints: try ScreenRect(x: 10.04, y: 20.06, width: 80, height: 44), enabled: true
                    ),
                ]
            ),
            request: PerceptionRequest(applicationID: "app.vivaz.sample"),
            snapshotID: "snapshot-1",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "lean"),
            sessionID: "session-1",
            generation: 1,
            mutationSequence: 1,
            capturedAtMonotonicNanoseconds: 1
        )
        let agent = AgentPerceptionProjector().project(canonical)
        let lean = try DaemonWireMapper.perceptionSnapshot(
            agent, correlationID: "c", protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        let leanButton = try #require(lean.elements.first)
        #expect(leanButton.index == nil)
        #expect(leanButton.depth == nil)
        #expect(leanButton.stableId.count == 23)
        #expect(leanButton.frameInScreenPoints.x == 10)
        // A canonical snapshot is never cut down.
        let tree = try DaemonWireMapper.perceptionSnapshot(
            canonical, correlationID: "c", protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(tree.elements.allSatisfy { $0.index != nil && $0.depth != nil && $0.stableId.count == 71 })
    }

    @Test("a fill receipt reports its attempts")
    func fillAttempts() {
        let refilled = TrailRuntime.FillVerification(outcome: .matched, observedValue: "GRU", attempts: 2)
        let current = DaemonWireMapper.fillVerification(refilled)
        #expect(current.attempts == 2)
        #expect(current.observedValue == "GRU")
    }

    @Test("unknown location readback preserves its complete typed identity")
    func unknownLocationReadbackErrorRoundTrips() throws {
        let mapped = DaemonWireMapper.wireError(
            TrailError(
                code: .capabilityUnavailable,
                message: "The current location is unknown.",
                details: [
                    .init(key: "operation", value: "current"),
                    .init(key: "capability", value: "location"),
                    .init(key: "deviceId", value: "ios-simulator:device"),
                    .init(key: "sessionId", value: "session-location"),
                    .init(key: "generation", value: "7"),
                    .init(key: "state", value: "unknown"),
                ]
            ),
            correlationID: "corr-location-current"
        )

        let details = Dictionary(
            uniqueKeysWithValues: mapped.envelope.error.details.map { ($0.key, $0.value) }
        )
        #expect(mapped.statusCode == 503)
        #expect(mapped.envelope.error.code == .capabilityUnavailable)
        #expect(details == [
            "operation": "current",
            "capability": "location",
            "deviceId": "ios-simulator:device",
            "sessionId": "session-location",
            "generation": "7",
            "state": "unknown",
        ])
    }

    @Test("Session hold pings before acquired sequence one and releases at sequence two")
    func sessionHoldLifecycle() async throws {
        let fixture = try Fixture.make()
        let wire = try DaemonSessionHoldWireSession(
            application: fixture.application,
            connectionID: "connection-lifecycle",
            selectedProtocolVersion: .current
        )

        let acquiredResponse = try #require(
            try await wire.receiveText(
                Self.acquireText(deviceID: fixture.device.deviceID.rawValue)
            )
        )
        #expect(!acquiredResponse.terminal)
        let acquired = try JSONDecoder().decode(
            Components.Schemas.SessionAcquiredEvent.self,
            from: Data(acquiredResponse.text.utf8)
        )
        #expect(acquired.sequence == 1)
        #expect(acquired.correlationId == "request-acquire")
        #expect(acquired.session.refcount == 1)
        #expect(acquired.version == DaemonWireMapper.protocolVersion(.current))

        let pingEvents = await fixture.adapter.recordedEvents().filter { $0.stage == .ping }
        #expect(pingEvents.count == 2)

        let releasedResponse = try #require(
            try await wire.receiveText(Self.releaseText(requestID: "request-release"))
        )
        #expect(releasedResponse.terminal)
        let released = try JSONDecoder().decode(
            Components.Schemas.SessionReleasedEvent.self,
            from: Data(releasedResponse.text.utf8)
        )
        #expect(released.sequence == 2)
        #expect(released.correlationId == "request-release")
        #expect(released.reason == .clientRequest)

        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("a second acquire is terminal and releases the one connection lease")
    func oneHoldPerConnection() async throws {
        let fixture = try Fixture.make()
        let wire = try DaemonSessionHoldWireSession(
            application: fixture.application,
            connectionID: "connection-one-hold",
            selectedProtocolVersion: .current
        )
        _ = try #require(
            try await wire.receiveText(
                Self.acquireText(deviceID: fixture.device.deviceID.rawValue)
            )
        )

        let failureResponse = try #require(
            try await wire.receiveText(
                Self.acquireText(deviceID: fixture.device.deviceID.rawValue)
            )
        )
        #expect(failureResponse.terminal)
        let failure = try JSONDecoder().decode(
            Components.Schemas.SessionErrorEvent.self,
            from: Data(failureResponse.text.utf8)
        )
        #expect(failure.sequence == 2)
        #expect(failure.error.code == .invalidArgument)

        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("disconnect and shutdown preserve the first terminal reason exactly once")
    func terminalCloseIsIdempotent() async throws {
        let fixture = try Fixture.make()
        let disconnectedWire = try DaemonSessionHoldWireSession(
            application: fixture.application,
            connectionID: "connection-disconnect",
            selectedProtocolVersion: .current
        )
        _ = try #require(
            try await disconnectedWire.receiveText(
                Self.acquireText(deviceID: fixture.device.deviceID.rawValue)
            )
        )
        let disconnected = try #require(await disconnectedWire.disconnect())
        #expect(disconnected.reason == .disconnected)
        #expect(await disconnectedWire.disconnect() == nil)

        let shutdownWire = try DaemonSessionHoldWireSession(
            application: fixture.application,
            connectionID: "connection-shutdown",
            selectedProtocolVersion: .current
        )
        _ = try #require(
            try await shutdownWire.receiveText(
                Self.acquireText(deviceID: fixture.device.deviceID.rawValue)
            )
        )
        _ = await (await fixture.application.beginShutdown()).value
        let shutdownRelease = try #require(await shutdownWire.cancel())
        #expect(shutdownRelease.reason == .daemonShutdown)
        #expect(await shutdownWire.cancel() == nil)
        #expect((await fixture.adapter.activeSessionCount()) == 0)
    }

    @Test("first message, binary frames, and size limits fail closed with versioned sequence one")
    func invalidFramesFailClosed() async throws {
        let fixture = try Fixture.make()

        let firstRelease = try DaemonSessionHoldWireSession(
            application: fixture.application,
            connectionID: "connection-first-release",
            selectedProtocolVersion: .current
        )
        let firstReleaseResponse = try #require(
            try await firstRelease.receiveText(
                Self.releaseText(requestID: "release-first")
            )
        )
        let firstReleaseError = try JSONDecoder().decode(
            Components.Schemas.SessionErrorEvent.self,
            from: Data(firstReleaseResponse.text.utf8)
        )
        #expect(firstReleaseResponse.terminal)
        #expect(firstReleaseError.sequence == 1)
        #expect(firstReleaseError.version == DaemonWireMapper.protocolVersion(.current))

        let binary = try DaemonSessionHoldWireSession(
            application: fixture.application,
            connectionID: "connection-binary",
            selectedProtocolVersion: .current
        )
        let binaryResponse = try #require(try await binary.receiveBinary())
        let binaryError = try JSONDecoder().decode(
            Components.Schemas.SessionErrorEvent.self,
            from: Data(binaryResponse.text.utf8)
        )
        #expect(binaryError.error.code == .invalidArgument)

        let limited = try DaemonSessionHoldWireSession(
            application: fixture.application,
            connectionID: "connection-size",
            selectedProtocolVersion: .current,
            maxMessageBytes: 8
        )
        let limitedResponse = try #require(try await limited.receiveText(String(repeating: "x", count: 9)))
        let limitedError = try JSONDecoder().decode(
            Components.Schemas.SessionErrorEvent.self,
            from: Data(limitedResponse.text.utf8)
        )
        #expect(limitedError.error.code == .invalidArgument)

        _ = await (await fixture.application.beginShutdown()).value
    }

    private static func expectWireError(
        _ expectedCode: TrailErrorCode,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            Issue.record("Expected a Trail wire error")
        } catch let error as TrailError {
            #expect(error.code == expectedCode)
        } catch {
            Issue.record("Expected TrailError, received \(String(reflecting: type(of: error)))")
        }
    }

    private static func acquireText(deviceID: String) throws -> String {
        try Self.text(Components.Schemas.SessionHoldAcquire(
            _type: .session_acquire,
            requestId: "request-acquire",
            deviceId: deviceID,
            clientKind: .test,
            clientInstanceId: "wire-tests"
        ))
    }

    private static func releaseText(requestID: String) throws -> String {
        try Self.text(Components.Schemas.SessionHoldRelease(
            _type: .session_release,
            requestId: requestID
        ))
    }

    private static func text<Model: Encodable>(_ model: Model) throws -> String {
        let data = try JSONEncoder().encode(model)
        return try #require(String(data: data, encoding: .utf8))
    }

    private static func okHealth(
        _ output: Operations.GetHealth.Output
    ) -> Operations.GetHealth.Output.Ok? {
        if case let .ok(response) = output { return response }
        return nil
    }

    private static func defaultHealth(
        _ output: Operations.GetHealth.Output
    ) -> (statusCode: Int, response: Components.Responses.ErrorResponse)? {
        if case let .default(statusCode, response) = output {
            return (statusCode, response)
        }
        return nil
    }

    private static func okDevices(
        _ output: Operations.ListDevices.Output
    ) -> Operations.ListDevices.Output.Ok? {
        if case let .ok(response) = output { return response }
        return nil
    }

    private static func okSessions(
        _ output: Operations.ListSessions.Output
    ) -> Operations.ListSessions.Output.Ok? {
        if case let .ok(response) = output { return response }
        return nil
    }

    private static func okProbe(
        _ output: Operations.ProbeSession.Output
    ) -> Operations.ProbeSession.Output.Ok? {
        if case let .ok(response) = output { return response }
        return nil
    }

    private static func okToolCapabilities(
        _ output: Operations.ListToolCapabilities.Output
    ) -> Operations.ListToolCapabilities.Output.Ok? {
        if case let .ok(response) = output { return response }
        return nil
    }

    private static func okLogBackfill(
        _ output: Operations.ReadLogBackfill.Output
    ) -> Operations.ReadLogBackfill.Output.Ok? {
        if case let .ok(response) = output { return response }
        return nil
    }

    private static func defaultLogBackfill(
        _ output: Operations.ReadLogBackfill.Output
    ) -> (statusCode: Int, response: Components.Responses.ErrorResponse)? {
        if case let .default(statusCode, response) = output {
            return (statusCode, response)
        }
        return nil
    }

    private static func acceptedShutdown(
        _ output: Operations.ShutdownDaemon.Output
    ) -> Operations.ShutdownDaemon.Output.Accepted? {
        if case let .accepted(response) = output { return response }
        return nil
    }

    private struct FixedCorrelationIDGenerator: DaemonCorrelationIDGenerating {
        let value: String

        func makeCorrelationID() -> String { value }
    }

    private struct LogOpenedEnvelope: Decodable {
        struct Session: Decodable {
            let deviceId: String
            let sessionId: String
            let generation: UInt64
        }

        let type: String
        let session: Session
    }

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let application: DaemonApplication
        let logProbe: DaemonLogBackfillProbe

        static func make(logError: TrailError? = nil) throws -> Fixture {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(
                    namespace: .iOSSimulator,
                    nativeIdentifier: "wire-device"
                ),
                platform: .iOS,
                environment: .simulator,
                name: "Wire iPhone",
                runtime: "iOS Test",
                observedState: .started,
                bootIdentity: "wire-boot",
                observedMonotonicNanoseconds: 7
            )
            let adapter = FakeSessionAdapter(devices: [device])
            let logProbe = DaemonLogBackfillProbe()
            let runtimeService = try DaemonRuntimeService(
                daemonBootID: "daemon-wire-boot",
                adapters: [adapter],
                toolProviders: [WireToolProvider(logProbe: logProbe, logError: logError)],
                clock: FakeRuntimeClock(),
                idGenerator: FakeIDGenerator()
            )
            return Fixture(
                device: device,
                adapter: adapter,
                application: DaemonApplication(runtimeService: runtimeService),
                logProbe: logProbe
            )
        }
    }
}

private struct WireToolProvider: LogsToolProvider, AppDataToolProvider {
    let providerID = "wire-ios-tools"
    let namespace = DeviceNamespace.iOSSimulator
    let logProbe: DaemonLogBackfillProbe
    let logError: TrailError?

    init(logProbe: DaemonLogBackfillProbe, logError: TrailError? = nil) {
        self.logProbe = logProbe
        self.logError = logError
    }

    func capabilities(
        for context: ToolSessionContext
    ) async throws -> [TrailTools.ToolCapabilityAvailability] {
        #expect(context.deviceID.namespace == .iOSSimulator)
        return [
            TrailTools.ToolCapabilityAvailability(
                id: .appData,
                status: .ready,
                operations: [
                    .init(id: "listSources", status: .ready),
                    .init(id: "readContent", status: .ready),
                    .init(id: "readTable", status: .ready),
                ]
            ),
            TrailTools.ToolCapabilityAvailability(
                id: .logs,
                status: .degraded,
                operations: [
                    TrailTools.ToolOperationAvailability(
                        id: "follow",
                        status: .unavailable,
                        diagnostic: SafeDiagnostic(
                            code: "follow_unavailable",
                            message: "Live log streaming is unavailable in this fixture."
                        )
                    ),
                    TrailTools.ToolOperationAvailability(
                        id: "backfill",
                        status: .ready
                    ),
                ],
                diagnostic: SafeDiagnostic(
                    code: "logs_degraded",
                    message: "Only log backfill is available in this fixture."
                )
            ),
        ]
    }

    func readLogBackfill(
        _ request: LogBackfillRequest,
        for context: ToolSessionContext
    ) async throws -> LogBackfillProviderPayload {
        await logProbe.record(request: request, context: context)
        if let logError {
            throw logError
        }
        return LogBackfillProviderPayload(
            entries: [
                daemonTestLogEntry(raw: "recent", message: "recent log"),
                daemonTestLogEntry(raw: "older", message: "older log"),
            ]
        )
    }

    func followLogs(
        _ request: LogFollowRequest,
        for context: ToolSessionContext
    ) async throws -> LogFollowProviderSubscription {
        let pair = AsyncThrowingStream<LogFollowProviderEvent, any Error>.makeStream()
        return LogFollowProviderSubscription(events: pair.stream) {
            pair.continuation.finish()
        }
    }

    func listAppDataSources(
        _ request: AppDataListSourcesRequest,
        for context: ToolSessionContext
    ) async throws -> AppDataSourceListPayload {
        AppDataSourceListPayload(sources: [
            .init(
                kind: .userDefaults,
                name: "UserDefaults",
                sourceID: "Library/Preferences/\(request.applicationID).plist"
            )
        ])
    }

    func readAppDataContent(
        _ request: AppDataReadContentRequest,
        for context: ToolSessionContext
    ) async throws -> TrailTools.AppDataContent {
        .keyValue(groups: [], note: nil, truncated: false)
    }

    func readAppDataTable(
        _ request: AppDataReadTableRequest,
        for context: ToolSessionContext
    ) async throws -> AppDataTablePage {
        .init(columns: [], rows: [], totalRows: 0, offset: request.offset)
    }
}

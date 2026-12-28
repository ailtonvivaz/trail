import Foundation
import Testing
@testable import TrailClient

@Suite("TrailClient public façade")
struct TrailClientFacadeTests {
    @Test("A Scenario start requires compatible registry and endpoint versions, even after validation",
          arguments: [(1, 1), (2, 2), (2, 3), (3, 2)])
    func scenarioProtocol(registryMinor: Int, endpointMinor: Int) async throws {
        for validated in [false, true] {
            let old = LoadedDaemonState(
                registry: loadedState(token: "old", version: .init(major: 0, minor: UInt16(registryMinor))).registry,
                endpoint: loadedState(token: "old", version: .init(major: 0, minor: UInt16(endpointMinor))).endpoint
            )
            let lifecycle = LifecycleStub(ensureStates: validated ? [loadedState(token: "current"), old] : [old])
            let wire = WireRecorder()
            let client = makeClient(lifecycle: lifecycle, wire: wire)
            if validated { _ = try await client.validateScenario(source: "source", fileName: "example") }
            let error = await #expect(throws: TrailClientError.self) {
                try await TrailCallConfirmation.$isConfirmed.withValue(true) {
                    try await client.startScenarioRun(deviceID: "device", source: "source", fileName: "example", environment: [:])
                }
            }
            #expect(error?.code == .protocolMismatch)
            #expect(await wire.callCount() == 0)
        }
    }

    @Test("Scenario start is never resent after an authentication failure")
    func scenarioSingleAttempt() async {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "first"), loadedState(token: "second")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)
        let error = await #expect(throws: TrailClientError.self) {
            try await client.startScenarioRun(deviceID: "device", source: "source", fileName: "example", environment: [:])
        }
        #expect(error?.code == .unauthenticated)
        #expect(await wire.tokens() == ["first"])
    }

    @Test("daemonStatus is read-only")
    func daemonStatusDoesNotEnsureOrResolveAnEndpoint() async {
        let lifecycle = LifecycleStub(status: .stopped)
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let status = await client.daemonStatus()
        let counts = await lifecycle.counts()

        #expect(status == .stopped)
        #expect(counts.status == 1)
        #expect(counts.ensure == 0)
        #expect(counts.existing == 0)
        #expect(await wire.callCount() == 0)
    }

    @Test("daemonHealth is existing-only and returns nil when the daemon is absent")
    func daemonHealthAbsentDoesNotEnsure() async throws {
        let lifecycle = LifecycleStub(existingStates: [nil])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let health = try await client.daemonHealth()
        let counts = await lifecycle.counts()

        #expect(health == nil)
        #expect(counts.ensure == 0)
        #expect(counts.existing == 1)
        #expect(await wire.callCount() == 0)
    }

    @Test("daemonHealth validates the registered boot identity")
    func daemonHealthValidatesBootIdentity() async throws {
        let lifecycle = LifecycleStub(existingStates: [
            loadedState(token: "health-token", bootID: "boot-one"),
        ])
        let wire = WireRecorder(healthBootID: "boot-one")
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let health = try #require(try await client.daemonHealth())

        #expect(health.daemonBootID == "boot-one")
        #expect(await lifecycle.counts().ensure == 0)
        #expect(await wire.tokens() == ["health-token"])
    }

    @Test("daemonHealth rejects a stale daemon response")
    func daemonHealthRejectsBootMismatch() async {
        let lifecycle = LifecycleStub(existingStates: [
            loadedState(token: "health-token", bootID: "registered-boot"),
        ])
        let wire = WireRecorder(healthBootID: "different-boot")
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        do {
            _ = try await client.daemonHealth()
            Issue.record("Expected the boot identity mismatch to fail")
        } catch let error as TrailClientError {
            #expect(error.code == .daemonUnavailable)
            #expect(error.details.contains {
                $0.key == "reason" && $0.value == "daemon_boot_identity_mismatch"
            })
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await lifecycle.counts().ensure == 0)
    }

    @Test("daemonHealth refreshes credentials without spawning")
    func daemonHealthRefreshesExistingCredentialOnce() async throws {
        let initial = loadedState(token: "expired-token", bootID: "boot-one")
        let refreshed = loadedState(token: "fresh-token", bootID: "boot-one")
        let lifecycle = LifecycleStub(existingStates: [initial, refreshed])
        let wire = WireRecorder(
            unauthorizedTokens: ["expired-token"],
            healthBootID: "boot-one"
        )
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        _ = try #require(try await client.daemonHealth())

        let counts = await lifecycle.counts()
        #expect(counts.ensure == 0)
        #expect(counts.existing == 2)
        #expect(await wire.tokens() == ["expired-token", "fresh-token"])
    }

    @Test("host readiness uses the ensured daemon and returns typed probes")
    func hostReadinessUsesEnsuredDaemon() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "doctor-token")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let report = try await client.hostReadiness()

        #expect(report.canUseTrail)
        #expect(report.probes.map(\.status) == [.ready])
        #expect(report.probes.map(\.platform) == [.ios])
        #expect(await lifecycle.counts().ensure == 1)
        #expect(await wire.tokens() == ["doctor-token"])
    }

    @Test("ensureDaemon exposes the verified registered daemon")
    func ensureDaemonMapsLifecycleState() async throws {
        let state = loadedState(token: "token-one", bootID: "boot-one", processID: 41)
        let lifecycle = LifecycleStub(ensureStates: [state])
        let client = makeClient(lifecycle: lifecycle)

        let daemon = try await client.ensureDaemon()

        #expect(daemon.daemonBootID == "boot-one")
        #expect(daemon.processID == 41)
        #expect(daemon.baseURL == state.registry.baseURL)
        #expect(daemon.protocolVersion == state.registry.protocolVersion)
    }

    @Test("Exiting before the first subscription prevents even a copy of the client from reconnecting")
    func exitClosesObservationStore() async throws {
        let lifecycle = LifecycleStub()
        let client = makeClient(lifecycle: lifecycle)
        let copy = client
        await client.finishObservationsForExit()

        var iterator = copy.observe(TrailObservationTopic<DeviceList>.devices).makeAsyncIterator()
        let end = try await iterator.next()
        #expect(end == nil)
        #expect(await lifecycle.counts().ensure == 0)
    }

    @Test("Retirement never starts an absent daemon or follows a replacement during token refresh")
    func retirementPinsTheConnectedBoot() async throws {
        let initial = loadedState(token: "expired-token", bootID: "boot-one")
        let replacement = loadedState(token: "fresh-token", bootID: "boot-two")
        let lifecycle = LifecycleStub(existingStates: [nil, initial, replacement])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)
        let absent = try await client.retireDaemonIfIdle(bootID: "boot-one") { _ in
            Issue.record("There is no registered daemon to retire")
        }
        #expect(!absent)
        let replaced = try await client.retireDaemonIfIdle(bootID: "boot-one") { endpoint in
            #expect(endpoint.daemonBootID == "boot-one")
            throw TrailClientError(code: .unauthenticated, message: "Expired")
        }
        #expect(!replaced)
        #expect(await lifecycle.counts().ensure == 0)
        #expect(await lifecycle.counts().existing == 3)
        #expect(await wire.callCount() == 0)
    }

    @Test("A retirement refusal is returned without trying an unconditional shutdown")
    func retirementRefusalNeverFallsBack() async throws {
        let lifecycle = LifecycleStub(existingStates: [loadedState(token: "token", bootID: "boot-one")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)
        let error = await #expect(throws: TrailClientError.self) {
            try await client.retireDaemonIfIdle(bootID: "boot-one") { _ in
                throw TrailClientError(
                    code: .daemonUnavailable, message: "Busy", details: [.init(key: "reason", value: "daemon_busy")]
                )
            }
        }
        #expect(error?.details.first?.value == "daemon_busy")
        #expect(await lifecycle.counts().ensure == 0)
        #expect(await lifecycle.counts().existing == 1)
        #expect(await wire.callCount() == 0)
    }

    @Test("shutdown does not start an absent daemon")
    func shutdownAbsentDaemonUsesExistingOnly() async throws {
        let lifecycle = LifecycleStub(existingStates: [nil])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let result = try await client.shutdownDaemon()
        let counts = await lifecycle.counts()

        #expect(result == nil)
        #expect(counts.ensure == 0)
        #expect(counts.existing == 1)
        #expect(await wire.callCount() == 0)
    }

    @Test("Shutting down with devices stops the virtual ones and leaves physical devices on")
    func shutdownWithDevicesSkipsPhysicalDevices() async throws {
        // Guards the Desktop's "Quit Trail Completely" with its checkbox and `trail daemon stop
        // --shutdown-devices`: a started physical device must not abort the shutdown.
        let state = loadedState(token: "token")
        let running = RunningDaemon(
            daemonBootID: "boot-one",
            processID: 40,
            baseURL: state.registry.baseURL,
            protocolVersion: state.registry.protocolVersion
        )
        let lifecycle = LifecycleStub(status: .running(running), ensureStates: [state, state, state], existingStates: [state])
        let wire = WireRecorder(deviceList: mixedDeviceList())
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let result = try await client.shutdownDaemonAndDevices()

        #expect(result?.accepted == true)
        #expect(await wire.deviceStopCalls() == [sampleDeviceID])
        #expect(await wire.shutdownCount() == 1)
    }

    @Test("A device whose shutdown fails once is retried and the daemon still stops")
    func shutdownRetriesATransientDeviceFailure() async throws {
        let state = loadedState(token: "token")
        let running = RunningDaemon(
            daemonBootID: "boot-one",
            processID: 40,
            baseURL: state.registry.baseURL,
            protocolVersion: state.registry.protocolVersion
        )
        let lifecycle = LifecycleStub(
            status: .running(running), ensureStates: Array(repeating: state, count: 8), existingStates: [state]
        )
        let wire = WireRecorder(deviceList: mixedDeviceList(), stopFailuresPerDevice: 1)
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let result = try await client.shutdownDaemonAndDevices()

        #expect(result?.accepted == true)
        #expect(await wire.deviceStopCalls() == [sampleDeviceID, sampleDeviceID])
        #expect(await wire.shutdownCount() == 1)
    }

    @Test("A device that still fails is named, and the daemon stays up")
    func shutdownNamesTheDeviceThatFailedTwice() async throws {
        let state = loadedState(token: "token")
        let running = RunningDaemon(
            daemonBootID: "boot-one",
            processID: 40,
            baseURL: state.registry.baseURL,
            protocolVersion: state.registry.protocolVersion
        )
        let lifecycle = LifecycleStub(
            status: .running(running), ensureStates: Array(repeating: state, count: 8), existingStates: [state]
        )
        let wire = WireRecorder(deviceList: mixedDeviceList(), stopFailuresPerDevice: 2)
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        do {
            _ = try await client.shutdownDaemonAndDevices()
            Issue.record("A device that did not shut down must fail the shutdown")
        } catch let error as TrailClientError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(error.details.filter { $0.key == "failedDevice" }.map(\.value) == [sampleDeviceList().devices[0].name])
            #expect(error.details.filter { $0.key == "failedDeviceId" }.map(\.value) == [sampleDeviceID])
        }
        #expect(await wire.deviceStopCalls() == [sampleDeviceID, sampleDeviceID])
        #expect(await wire.shutdownCount() == 0)
    }

    @Test("an operation reloads credentials and retries once after 401")
    func devicesRefreshCredentialOnce() async throws {
        let initial = loadedState(token: "expired-token", bootID: "boot-one")
        let refreshed = loadedState(token: "fresh-token", bootID: "boot-one")
        let lifecycle = LifecycleStub(ensureStates: [initial, refreshed])
        let wire = WireRecorder(unauthorizedTokens: ["expired-token"])
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let result = try await client.devices()

        #expect(result.devices == sampleDeviceList().devices)
        #expect(await wire.tokens() == ["expired-token", "fresh-token"])
        #expect(await lifecycle.counts().ensure == 2)
    }

    @Test("a second 401 is terminal and never loops")
    func secondUnauthorizedResponseIsTerminal() async {
        let initial = loadedState(token: "expired-one", bootID: "boot-one")
        let refreshed = loadedState(token: "expired-two", bootID: "boot-one")
        let lifecycle = LifecycleStub(ensureStates: [initial, refreshed])
        let wire = WireRecorder(unauthorizedTokens: ["expired-one", "expired-two"])
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        do {
            _ = try await client.devices()
            Issue.record("Expected the refreshed request to remain unauthorized")
        } catch let error as TrailClientError {
            #expect(error.code == .unauthenticated)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await wire.tokens() == ["expired-one", "expired-two"])
        #expect(await lifecycle.counts().ensure == 2)
    }

    @Test("Device start validates and forwards the canonical identity")
    func startDeviceForwardsIdentity() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let receipt = try await client.startDevice(deviceID: sampleDeviceID)

        #expect(await wire.deviceStartCalls() == [sampleDeviceID])
        #expect(receipt.device.deviceID == sampleDeviceID)
        #expect(receipt.alreadyStarted == true)
    }

    @Test("Invalid device start identity fails before daemon startup")
    func invalidStartDeviceDoesNotEnsureDaemon() async {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        do {
            _ = try await client.startDevice(deviceID: "")
            Issue.record("Expected an invalid argument error")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await lifecycle.counts().ensure == 0)
        #expect(await wire.callCount() == 0)
    }

    @Test("shutdown refreshes through existingEndpoint without ensure")
    func shutdownRefreshNeverSpawns() async throws {
        let initial = loadedState(token: "expired-token", bootID: "boot-one")
        let refreshed = loadedState(token: "fresh-token", bootID: "boot-one")
        let lifecycle = LifecycleStub(existingStates: [initial, refreshed])
        let wire = WireRecorder(unauthorizedTokens: ["expired-token"])
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        let result = try await client.shutdownDaemon()
        let counts = await lifecycle.counts()

        #expect(result?.accepted == true)
        #expect(counts.ensure == 0)
        #expect(counts.existing == 2)
        #expect(await wire.tokens() == ["expired-token", "fresh-token"])
    }

    @Test("probe sends the stable client identity in its request body")
    func probeForwardsClientIdentity() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(
            lifecycle: lifecycle,
            wire: wire,
            clientKind: .test,
            clientInstanceID: "test-client-01",
        )

        _ = try await client.probeSession(deviceID: sampleDeviceID)

        let probe = try #require(await wire.probeCalls().first)
        #expect(probe.deviceID == sampleDeviceID)
        #expect(probe.clientKind == .test)
        #expect(probe.clientInstanceID == "test-client-01")
    }

    @Test("Tool discovery sends the stable client identity through the façade")
    func toolsForwardClientIdentity() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(
            lifecycle: lifecycle,
            wire: wire,
            clientKind: .test,
            clientInstanceID: "test-tools-01",
        )

        let report = try await client.toolCapabilities(deviceID: sampleDeviceID)

        let call = try #require(await wire.toolCalls().first)
        #expect(call.deviceID == sampleDeviceID)
        #expect(call.clientKind == .test)
        #expect(call.clientInstanceID == "test-tools-01")
        #expect(report.providerID == "test-tools")
    }

    @Test("Application install accepts a local APK and forwards its standardized path")
    func applicationInstallAcceptsAPK() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)
        let apkURL = URL(fileURLWithPath: "/tmp/trail-client-install-boundary.apk")

        let receipt = try await client.installApplication(
            deviceID: sampleDeviceID,
            bundleURL: apkURL,
        )

        let call = try #require(await wire.applicationCalls().first)
        guard case let .install(bundlePath) = call.operation else {
            Issue.record("Expected an Application install operation.")
            return
        }
        #expect(bundlePath == apkURL.standardizedFileURL.path)
        #expect(call.deviceID == sampleDeviceID)
        #expect(receipt.operation == .install)
    }

    @Test("Application install rejects a non-local URL before daemon startup")
    func applicationInstallRejectsRemoteURL() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)
        let remoteURL = try #require(URL(string: "https://example.com/sample.apk"))

        do {
            _ = try await client.installApplication(
                deviceID: sampleDeviceID,
                bundleURL: remoteURL,
            )
            Issue.record("A non-local Application artifact should be rejected.")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
            #expect(error.message == "Application installation requires a local application artifact.")
            #expect(error.details == [.init(key: "field", value: "bundlePath")])
        }

        #expect(await lifecycle.counts().ensure == 0)
        #expect(await wire.callCount() == 0)
    }

    @Test("Log backfill applies public defaults and forwards its complete identity")
    func logBackfillForwardsIdentity() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(
            lifecycle: lifecycle,
            wire: wire,
            clientKind: .cli,
            clientInstanceID: "cli-logs-01",
        )

        let result = try await client.readLogBackfill(
            deviceID: sampleDeviceID,
            scope: .application,
            applicationID: androidApplicationID,
        )

        let call = try #require(await wire.logBackfillCalls().first)
        #expect(call.deviceID == sampleDeviceID)
        #expect(call.scope == .application)
        #expect(call.applicationID == androidApplicationID)
        #expect(call.limit == 200)
        #expect(call.lookbackSeconds == 30)
        #expect(call.clientKind == .cli)
        #expect(call.clientInstanceID == "cli-logs-01")
        #expect(result.limit == 200)
        #expect(result.lookbackSeconds == 30)
    }

    @Test(
        "Logs, follow, and performance accept canonical Android application IDs",
        arguments: [androidApplicationID, "com.example_.release_"],
        ObservabilityApplicationOperation.allCases,
    )
    fileprivate func observabilityAcceptsAndroidApplicationID(
        applicationID: String,
        operation: ObservabilityApplicationOperation,
    ) async {
        let lifecycle = LifecycleStub()
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        do {
            try await operation.perform(client: client, applicationID: applicationID)
            Issue.record("Expected the unconfigured daemon lifecycle to stop the test call")
        } catch let error as TrailClientError {
            #expect(error.code == .internal)
            #expect(error.message == "Unexpected ensure call in test.")
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await lifecycle.counts().ensure == 1)
        #expect(await wire.callCount() == 0)
    }

    @Test("Invalid log backfill input fails before daemon startup")
    func invalidLogBackfillDoesNotEnsureDaemon() async {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        do {
            _ = try await client.readLogBackfill(
                deviceID: sampleDeviceID,
                scope: .device,
                applicationID: "com.example.Sample",
            )
            Issue.record("Expected an invalid argument error")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
            #expect(error.details == [
                .init(key: "scope", value: "device"),
                .init(key: "field", value: "applicationId"),
            ])
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await lifecycle.counts().ensure == 0)
        #expect(await wire.callCount() == 0)
    }

    @Test(
        "Every invalid log backfill request fails before daemon startup",
        arguments: InvalidLogBackfillRequest.allCases,
    )
    fileprivate func everyInvalidLogBackfillRequestFailsBeforeDaemonStartup(
        invalid: InvalidLogBackfillRequest,
    ) async {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)
        let request = invalid.request

        do {
            _ = try await client.readLogBackfill(
                deviceID: request.deviceID,
                scope: request.scope,
                applicationID: request.applicationID,
                limit: request.limit,
                lookbackSeconds: request.lookbackSeconds,
            )
            Issue.record("Expected an invalid argument error")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await lifecycle.counts().ensure == 0)
        #expect(await wire.callCount() == 0)
    }

    @Test(
        "Unsafe application IDs fail before daemon startup for logs, follow, and performance",
        arguments: UnsafeApplicationID.allCases,
        ObservabilityApplicationOperation.allCases,
    )
    fileprivate func unsafeObservabilityApplicationIDFailsBeforeDaemonStartup(
        unsafe: UnsafeApplicationID,
        operation: ObservabilityApplicationOperation,
    ) async {
        let lifecycle = LifecycleStub()
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        do {
            try await operation.perform(client: client, applicationID: unsafe.value)
            Issue.record("Expected an invalid argument error")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
            #expect(error.details.contains(.init(key: "field", value: "applicationId")))
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await lifecycle.counts().ensure == 0)
        #expect(await wire.callCount() == 0)
    }

    @Test("output operations send the stable client and application identities")
    func outputOperationsForwardIdentity() async throws {
        let lifecycle = LifecycleStub(ensureStates: [
            loadedState(token: "token"),
            loadedState(token: "token"),
            loadedState(token: "token"),
        ])
        let wire = WireRecorder()
        let client = makeClient(
            lifecycle: lifecycle,
            wire: wire,
            clientKind: .test,
            clientInstanceID: "test-client-01",
        )

        _ = try await client.screenInfo(deviceID: sampleDeviceID)
        _ = try await client.captureScreenImage(deviceID: sampleDeviceID)
        _ = try await client.capturePerceptionSnapshot(
            deviceID: sampleDeviceID,
            applicationID: "com.example.Sample",
        )

        let calls = await wire.outputCalls()
        #expect(calls.map(\.operation) == [.screenInfo, .screenshot, .perception])
        #expect(calls.allSatisfy { $0.deviceID == sampleDeviceID })
        #expect(calls.allSatisfy { $0.clientKind == .test })
        #expect(calls.allSatisfy { $0.clientInstanceID == "test-client-01" })
        #expect(calls.last?.applicationID == "com.example.Sample")
    }

    @Test("invalid perception application identity fails before daemon startup")
    func invalidApplicationIDDoesNotEnsureDaemon() async {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let client = makeClient(lifecycle: lifecycle)

        do {
            _ = try await client.capturePerceptionSnapshot(
                deviceID: sampleDeviceID,
                applicationID: "invalid application",
            )
            Issue.record("Expected an invalid argument error")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
            #expect(error.details == [.init(key: "field", value: "applicationId")])
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await lifecycle.counts().ensure == 0)
    }

    @Test("Input generates one canonical action ID and forwards the stable client identity")
    func inputIdentity() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(
            lifecycle: lifecycle,
            wire: wire,
            clientKind: .cli,
            clientInstanceID: "cli-r3",
        )

        let receipt = try await client.performInput(
            deviceID: sampleDeviceID,
            action: .physical(.home),
        )

        let call = try #require(await wire.inputCalls().first)
        #expect(call.deviceID == sampleDeviceID)
        #expect(call.clientKind == .cli)
        #expect(call.clientInstanceID == "cli-r3")
        #expect(UUID(uuidString: call.actionID)?.uuidString.lowercased() == call.actionID)
        #expect(call.action == .physical(.home))
        #expect(receipt.actionID == call.actionID)
    }

    @Test("Scroll forwards the request and the client identity, and the agent variant asks for the agent projection")
    func scrollForwardsRequest() async throws {
        // Two calls, two daemon ensures.
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token"), loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(
            lifecycle: lifecycle,
            wire: wire,
            clientKind: .mcp,
            clientInstanceID: "mcp-scroll",
        )
        let request = try ScrollRequest(
            applicationID: "app.example",
            until: ElementWaitCondition(query: ElementQuery(value: "Pagar"), until: .actionable),
            direction: .down,
            maxSwipes: 5,
            timeoutMilliseconds: 4_000
        )

        let result = try await client.scroll(deviceID: sampleDeviceID, request: request)
        _ = try await client.scrollAgent(deviceID: sampleDeviceID, request: request)

        let calls = await wire.scrollCalls()
        #expect(calls.count == 2)
        #expect(calls.map(\.agentEvidence) == [false, true])
        let call = try #require(calls.first)
        #expect(call.deviceID == sampleDeviceID)
        #expect(call.clientKind == .mcp)
        #expect(call.clientInstanceID == "mcp-scroll")
        #expect(call.request == request)
        #expect(result.scroll.swipes == 2)
        #expect(result.applicationID == "app.example")
    }

    @Test("A scroll never waits for an element to disappear, and keeps maxSwipes in range")
    func scrollRequestValidation() throws {
        let disappears = try ElementWaitCondition(query: ElementQuery(value: "Loading"), until: .disappears)
        #expect(throws: TrailClientError.self) { _ = try ScrollRequest(until: disappears) }
        #expect(throws: TrailClientError.self) { _ = try ScrollRequest(maxSwipes: 0) }
        #expect(throws: TrailClientError.self) { _ = try ScrollRequest(maxSwipes: ScrollLimits.maximumSwipes + 1) }
        #expect(throws: TrailClientError.self) { _ = try ScrollRequest(timeoutMilliseconds: 0) }
    }

    @Test("scrollIntoView reaches the wire for an element action and is refused for a physical one")
    func inputScrollIntoView() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder()
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        _ = try await client.performInput(
            deviceID: sampleDeviceID,
            action: .element(.tap(
                application: .identifier("app.example"),
                query: ElementQuery(value: "Pagar")
            )),
            scrollIntoView: true
        )
        let sent = try #require(await wire.inputCalls().first)
        #expect(sent.scrollIntoView)

        await #expect(throws: TrailClientError.self) {
            _ = try await client.performInput(
                deviceID: sampleDeviceID,
                action: .physical(.home),
                scrollIntoView: true
            )
        }
        #expect(await wire.inputCalls().count == 1)
    }

    @Test("Input transport failure is terminal and is not retried")
    func inputTransportFailureIsNotRetried() async {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let wire = WireRecorder(terminalError: TrailClientError(
            code: .timeout,
            message: "Timed out after admission.",
        ))
        let client = makeClient(lifecycle: lifecycle, wire: wire)

        do {
            _ = try await client.performInput(
                deviceID: sampleDeviceID,
                action: .physical(.home),
            )
            Issue.record("Expected a timeout")
        } catch let error as TrailClientError {
            #expect(error.code == .timeout)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await lifecycle.counts().ensure == 1)
        #expect(await wire.callCount() == 1)
    }

    @Test("Session hold uses the same identity and 401 refresh rule")
    func holdRefreshesAndForwardsIdentity() async throws {
        let initial = loadedState(token: "expired-token")
        let refreshed = loadedState(token: "fresh-token")
        let lifecycle = LifecycleStub(ensureStates: [initial, refreshed])
        let opener = HoldOpener(unauthorizedTokens: ["expired-token"])
        let client = makeClient(
            lifecycle: lifecycle,
            holdOpener: opener,
            clientKind: .cli,
            clientInstanceID: "cli-01",
        )

        let hold = try await client.openSessionHold(deviceID: sampleDeviceID)
        let calls = await opener.calls()

        #expect(hold.acquiredSession.deviceID == sampleDeviceID)
        #expect(calls.map(\.token) == ["expired-token", "fresh-token"])
        #expect(calls.last?.clientKind == .cli)
        #expect(calls.last?.clientInstanceID == "cli-01")
    }

    @Test("Screen stream forwards the ensured endpoint and stable client identity")
    func screenStreamForwardsIdentity() async throws {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "stream-token")])
        let opener = RecordingStreamOpener()
        let client = makeClient(
            lifecycle: lifecycle,
            streamOpener: opener,
            clientKind: .cli,
            clientInstanceID: "cli-stream-01",
        )

        do {
            _ = try await client.openScreenStream(deviceID: sampleDeviceID)
            Issue.record("Expected the recording stream opener to stop after admission")
        } catch let error as TrailClientError {
            #expect(error.code == .timeout)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        let call = try #require(await opener.calls().first)
        #expect(call.token == "stream-token")
        #expect(call.deviceID == sampleDeviceID)
        #expect(call.clientKind == .cli)
        #expect(call.clientInstanceID == "cli-stream-01")
        #expect(await lifecycle.counts().ensure == 1)
    }

    @Test("invalid operation identity fails before daemon startup")
    func emptyDeviceIDDoesNotEnsureDaemon() async {
        let lifecycle = LifecycleStub(ensureStates: [loadedState(token: "token")])
        let client = makeClient(lifecycle: lifecycle)

        do {
            _ = try await client.probeSession(deviceID: "")
            Issue.record("Expected an invalid argument error")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(await lifecycle.counts().ensure == 0)
    }

    @Test("TRAIL_HOME remains the highest-priority data directory")
    func explicitDataDirectoryOverride() {
        let configuration = TrailClientConfiguration.developmentDefault(
            environment: [
                "TRAIL_HOME": "/tmp/trail-test",
                "LOCALAPPDATA": "/ignored/local-app-data",
                "XDG_DATA_HOME": "/ignored/xdg",
            ],
            homeDirectory: URL(fileURLWithPath: "/ignored/home", isDirectory: true),
        )

        #expect(configuration.dataDirectory.path == "/tmp/trail-test")
    }
}

private let sampleDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let androidApplicationID = "com.example_app.release"

private struct LifecycleCounts: Sendable {
    let status: Int
    let ensure: Int
    let existing: Int
}

private actor LifecycleStub: TrailClientDaemonLifecycle {
    private let statusValue: DaemonStatus
    private var ensureStates: [LoadedDaemonState]
    private var existingStates: [LoadedDaemonState?]
    private var statusCount = 0
    private var ensureCount = 0
    private var existingCount = 0

    init(
        status: DaemonStatus = .stopped,
        ensureStates: [LoadedDaemonState] = [],
        existingStates: [LoadedDaemonState?] = [],
    ) {
        statusValue = status
        self.ensureStates = ensureStates
        self.existingStates = existingStates
    }

    func status() async -> DaemonStatus {
        statusCount += 1
        return statusValue
    }

    func ensure() async throws -> LoadedDaemonState {
        ensureCount += 1
        guard !ensureStates.isEmpty else {
            throw TrailClientError(code: .internal, message: "Unexpected ensure call in test.")
        }
        return ensureStates.removeFirst()
    }

    func existingEndpoint() async throws -> LoadedDaemonState? {
        existingCount += 1
        guard !existingStates.isEmpty else { return nil }
        return existingStates.removeFirst()
    }

    func counts() -> LifecycleCounts {
        LifecycleCounts(status: statusCount, ensure: ensureCount, existing: existingCount)
    }
}

private struct ProbeCall: Sendable {
    let deviceID: String
    let clientKind: TrailClientKind
    let clientInstanceID: String
}

private struct ToolCall: Sendable {
    let deviceID: String
    let clientKind: TrailClientKind
    let clientInstanceID: String
}

private struct LogBackfillCall: Sendable {
    let deviceID: String
    let scope: LogBackfillScope
    let applicationID: String?
    let limit: Int
    let lookbackSeconds: Int
    let clientKind: TrailClientKind
    let clientInstanceID: String
}

private enum ObservabilityApplicationOperation: CaseIterable, Sendable {
    case logBackfill
    case logFollow
    case performance

    func perform(client: TrailClient, applicationID: String) async throws {
        switch self {
        case .logBackfill:
            _ = try await client.readLogBackfill(
                deviceID: sampleDeviceID,
                scope: .application,
                applicationID: applicationID,
            )
        case .logFollow:
            _ = try await client.followLogs(
                deviceID: sampleDeviceID,
                scope: .application,
                applicationID: applicationID,
            )
        case .performance:
            _ = try await client.samplePerformance(
                deviceID: sampleDeviceID,
                applicationID: applicationID,
            )
        }
    }
}

private enum UnsafeApplicationID: CaseIterable, Sendable {
    case semicolon
    case commandSubstitution
    case whitespace
    case emptyLabel
    case leadingUnderscore
    case trailingHyphen
    case oversized

    var value: String {
        switch self {
        case .semicolon:
            "com.example;id"
        case .commandSubstitution:
            "com.example$(id)"
        case .whitespace:
            "com.example app"
        case .emptyLabel:
            "com..example"
        case .leadingUnderscore:
            "com._example"
        case .trailingHyphen:
            "com.example-"
        case .oversized:
            String(repeating: "a", count: 256)
        }
    }
}

private enum InvalidLogBackfillRequest: CaseIterable, Sendable {
    case emptyDeviceID
    case deviceScopeWithApplicationID
    case applicationScopeWithoutApplicationID
    case nonCanonicalApplicationID
    case oversizedApplicationID
    case limitTooSmall
    case limitTooLarge
    case lookbackTooSmall
    case lookbackTooLarge

    var request: (
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        limit: Int,
        lookbackSeconds: Int
    ) {
        switch self {
        case .emptyDeviceID:
            ("", .device, nil, 1, 1)
        case .deviceScopeWithApplicationID:
            (sampleDeviceID, .device, "com.example.Sample", 1, 1)
        case .applicationScopeWithoutApplicationID:
            (sampleDeviceID, .application, nil, 1, 1)
        case .nonCanonicalApplicationID:
            (sampleDeviceID, .application, "com..example", 1, 1)
        case .oversizedApplicationID:
            (sampleDeviceID, .application, String(repeating: "a", count: 256), 1, 1)
        case .limitTooSmall:
            (sampleDeviceID, .device, nil, 0, 1)
        case .limitTooLarge:
            (sampleDeviceID, .device, nil, 2001, 1)
        case .lookbackTooSmall:
            (sampleDeviceID, .device, nil, 1, 0)
        case .lookbackTooLarge:
            (sampleDeviceID, .device, nil, 1, 301)
        }
    }
}

private enum OutputOperation: Sendable {
    case screenInfo
    case screenshot
    case perception
}

private struct OutputCall: Sendable {
    let operation: OutputOperation
    let deviceID: String
    let applicationID: String?
    let clientKind: TrailClientKind
    let clientInstanceID: String
}

private struct InputCall: Sendable {
    let deviceID: String
    let clientKind: TrailClientKind
    let clientInstanceID: String
    let actionID: String
    let action: InputAction
    let completion: InputCompletionPolicy
    var scrollIntoView = false
}

private struct ScrollCall: Sendable {
    let deviceID: String
    let request: ScrollRequest
    let clientKind: TrailClientKind
    let clientInstanceID: String
    let agentEvidence: Bool
}

private struct ApplicationCall: Sendable {
    let deviceID: String
    let operation: ClientApplicationOperation
    let clientKind: TrailClientKind
    let clientInstanceID: String
}

private actor WireRecorder {
    private let unauthorizedTokens: Set<String>
    private let terminalError: TrailClientError?
    private let healthBootID: String
    private let deviceList: DeviceList
    private let stopFailuresPerDevice: Int
    private var observedTokens: [String] = []
    private var observedDeviceStartCalls: [String] = []
    private var observedDeviceStopCalls: [String] = []
    private var observedShutdownCount = 0
    private var observedProbeCalls: [ProbeCall] = []
    private var observedToolCalls: [ToolCall] = []
    private var observedApplicationCalls: [ApplicationCall] = []
    private var observedLogBackfillCalls: [LogBackfillCall] = []
    private var observedOutputCalls: [OutputCall] = []
    private var observedInputCalls: [InputCall] = []
    private var observedScrollCalls: [ScrollCall] = []

    init(
        unauthorizedTokens: Set<String> = [],
        terminalError: TrailClientError? = nil,
        healthBootID: String = "boot-one",
        deviceList: DeviceList = sampleDeviceList(),
        stopFailuresPerDevice: Int = 0,
    ) {
        self.stopFailuresPerDevice = stopFailuresPerDevice
        self.unauthorizedTokens = unauthorizedTokens
        self.terminalError = terminalError
        self.healthBootID = healthBootID
        self.deviceList = deviceList
    }

    func health(token: String) throws -> DaemonHealth {
        try admit(token)
        return DaemonHealth(
            daemonBootID: healthBootID,
            adapters: [],
            metadata: sampleMetadata()
        )
    }

    func hostReadiness(token: String) throws -> HostReadinessReport {
        try admit(token)
        return HostReadinessReport(
            canUseTrail: true,
            probes: [
                HostReadinessProbe(
                    adapterID: "ios-simulator",
                    platform: .ios,
                    status: .ready,
                    availableDeviceCount: 1,
                    diagnostic: nil
                ),
            ],
            metadata: sampleMetadata()
        )
    }

    func devices(token: String) throws -> DeviceList {
        try admit(token)
        return deviceList
    }

    /// Answers as the daemon does: real hardware is never stopped (`capability_unavailable`).
    func stopDevice(token: String, deviceID: String) throws -> DeviceStopReceipt {
        try admit(token)
        observedDeviceStopCalls.append(deviceID)
        if observedDeviceStopCalls.filter({ $0 == deviceID }).count <= stopFailuresPerDevice {
            throw TrailClientError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator shutdown command failed.",
                retryable: true
            )
        }
        guard let device = deviceList.devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailClientError(code: .deviceNotFound, message: "Unknown device in test.")
        }
        guard device.environment != .physical else {
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "This Session adapter cannot stop the selected device."
            )
        }
        return DeviceStopReceipt(device: device, alreadyStopped: false, metadata: sampleMetadata())
    }

    func startDevice(token: String, deviceID: String) throws -> DeviceStartReceipt {
        try admit(token)
        observedDeviceStartCalls.append(deviceID)
        return DeviceStartReceipt(
            device: sampleDeviceList().devices[0],
            alreadyStarted: true,
            metadata: sampleMetadata()
        )
    }

    func sessions(token: String) throws -> SessionList {
        try admit(token)
        return SessionList(sessions: [], metadata: sampleMetadata())
    }

    func probe(
        token: String,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) throws -> SessionProbeResult {
        try admit(token)
        observedProbeCalls.append(ProbeCall(
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        ))
        return SessionProbeResult(
            session: sampleSession(),
            released: true,
            roundTripMilliseconds: 1,
            metadata: sampleMetadata(),
        )
    }

    func toolCapabilities(
        token: String,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) throws -> ToolCapabilityReport {
        try admit(token)
        observedToolCalls.append(.init(
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        ))
        return ToolCapabilityReport(
            providerID: "test-tools",
            deviceID: deviceID,
            sessionID: "session-tools",
            generation: 1,
            capabilities: [],
            metadata: sampleMetadata(),
        )
    }

    func performApplicationOperation(
        token: String,
        deviceID: String,
        operation: ClientApplicationOperation,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) throws -> ApplicationOperationReceipt {
        try admit(token)
        observedApplicationCalls.append(.init(
            deviceID: deviceID,
            operation: operation,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        ))
        let (receiptOperation, applicationID): (ApplicationOperation, String?) = switch operation {
        case let .select(value): (.select, value)
        case .install: (.install, nil)
        case let .uninstall(value): (.uninstall, value)
        case let .launch(value, _): (.launch, value)
        case let .activate(value): (.activate, value)
        case let .terminate(value): (.terminate, value)
        case let .reset(value): (.reset, value)
        case let .clearData(value): (.clearData, value)
        case .openURL: (.openURL, nil)
        }
        return ApplicationOperationReceipt(
            operation: receiptOperation,
            deviceID: deviceID,
            applicationID: applicationID,
            selectedApplicationID: nil,
            sessionID: "session-application",
            generation: 1,
            sequence: 1,
            metadata: sampleMetadata(),
        )
    }

    func logBackfill(
        token: String,
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        limit: Int,
        lookbackSeconds: Int,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) throws -> LogBackfillResult {
        try admit(token)
        observedLogBackfillCalls.append(.init(
            deviceID: deviceID,
            scope: scope,
            applicationID: applicationID,
            limit: limit,
            lookbackSeconds: lookbackSeconds,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        ))
        return LogBackfillResult(
            deviceID: deviceID,
            sessionID: "session-logs",
            generation: 1,
            scope: scope,
            applicationID: applicationID,
            limit: limit,
            lookbackSeconds: lookbackSeconds,
            entries: [],
            truncated: false,
            droppedLineCount: 0,
            diagnostics: [],
            metadata: sampleMetadata(),
        )
    }

    func shutdown(token: String) throws -> DaemonShutdownResult {
        try admit(token)
        observedShutdownCount += 1
        return DaemonShutdownResult(
            accepted: true,
            daemonBootID: "boot-one",
            metadata: sampleMetadata(),
        )
    }

    func screenInfo(
        token: String,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) throws -> ScreenInfo {
        try admit(token)
        observedOutputCalls.append(.init(
            operation: .screenInfo,
            deviceID: deviceID,
            applicationID: nil,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        ))
        return sampleScreenInfo()
    }

    func screenshot(
        token: String,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) throws -> ScreenCapture {
        try admit(token)
        observedOutputCalls.append(.init(
            operation: .screenshot,
            deviceID: deviceID,
            applicationID: nil,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        ))
        return sampleScreenCapture()
    }

    func perception(
        token: String,
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) throws -> PerceptionSnapshot {
        try admit(token)
        observedOutputCalls.append(.init(
            operation: .perception,
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        ))
        return samplePerceptionSnapshot(applicationID: applicationID ?? "com.example.app")
    }

    func performInput(
        token: String,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        actionID: String,
        action: InputAction,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool = false,
    ) throws -> ActionReceipt {
        try admit(token)
        observedInputCalls.append(.init(
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            actionID: actionID,
            action: action,
            completion: completion,
            scrollIntoView: scrollIntoView,
        ))
        return sampleActionReceipt(deviceID: deviceID, actionID: actionID)
    }

    func scroll(
        token: String,
        deviceID: String,
        request: ScrollRequest,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        agentEvidence: Bool,
    ) throws -> ScrollResult {
        try admit(token)
        observedScrollCalls.append(.init(
            deviceID: deviceID,
            request: request,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            agentEvidence: agentEvidence,
        ))
        return ScrollResult(
            deviceID: deviceID,
            applicationID: request.applicationID ?? "app.selected",
            scroll: ScrollOutcome(swipes: 2, direction: .down, containerID: "node-3", reachedEnd: false),
            metadata: sampleMetadata(),
        )
    }

    func tokens() -> [String] { observedTokens }
    func deviceStartCalls() -> [String] { observedDeviceStartCalls }
    func deviceStopCalls() -> [String] { observedDeviceStopCalls }
    func shutdownCount() -> Int { observedShutdownCount }
    func probeCalls() -> [ProbeCall] { observedProbeCalls }
    func toolCalls() -> [ToolCall] { observedToolCalls }
    func applicationCalls() -> [ApplicationCall] { observedApplicationCalls }
    func logBackfillCalls() -> [LogBackfillCall] { observedLogBackfillCalls }
    func outputCalls() -> [OutputCall] { observedOutputCalls }
    func inputCalls() -> [InputCall] { observedInputCalls }
    func scrollCalls() -> [ScrollCall] { observedScrollCalls }
    func recordStart(_ token: String) { observedTokens.append(token) }
    func callCount() -> Int { observedTokens.count }

    private func admit(_ token: String) throws {
        observedTokens.append(token)
        if unauthorizedTokens.contains(token) {
            throw TrailClientError(
                code: .unauthenticated,
                message: "Credential rejected by test wire.",
            )
        }
        if let terminalError { throw terminalError }
    }
}

private struct RecordingWireFactory: TrailClientWireFactory {
    let recorder: WireRecorder

    func makeClient(for endpoint: DaemonEndpoint) -> any TrailClientWire {
        RecordingWire(endpoint: endpoint, recorder: recorder)
    }
}

private struct RecordingWire: TrailClientWire {
    func validateScenario(source: String, fileName: String) async throws -> TrailScenarioValidation {
        .init(valid: true, diagnostics: [], summary: nil)
    }

    func startScenarioRun(
        deviceID: String, source: String, fileName: String, environment: [String: String],
        clientKind: TrailClientKind, clientInstanceID: String
    ) async throws -> TrailScenarioRunStart {
        await recorder.recordStart(endpoint.bearerToken)
        throw TrailClientError(code: .unauthenticated, message: "Expired credentials.")
    }

    func simulatorProfileCatalog() async throws -> TrailSimulatorProfileCatalog {
        throw TrailClientError(code: .internal, message: "unused")
    }

    func simulatorProfile(
        deviceID _: String?,
        bundleID _: String?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> TrailSimulatorProfile {
        throw TrailClientError(code: .internal, message: "unused")
    }

    func changeSimulatorProfile(
        _: TrailSimulatorProfileChange,
        deviceID _: String?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> TrailSimulatorProfile {
        throw TrailClientError(code: .internal, message: "unused")
    }

    func measureSimulatorProfile(
        deviceID _: String,
        topCount _: Int,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> TrailSimulatorMeasurement {
        throw TrailClientError(code: .internal, message: "unused")
    }

    let endpoint: DaemonEndpoint
    let recorder: WireRecorder

    func health() async throws -> DaemonHealth {
        try await recorder.health(token: endpoint.bearerToken)
    }

    func hostReadiness() async throws -> HostReadinessReport {
        try await recorder.hostReadiness(token: endpoint.bearerToken)
    }

    func devices() async throws -> DeviceList {
        try await recorder.devices(token: endpoint.bearerToken)
    }

    func startDevice(deviceID: String, coldBoot _: Bool) async throws -> DeviceStartReceipt {
        try await recorder.startDevice(
            token: endpoint.bearerToken,
            deviceID: deviceID
        )
    }

    func stopDevice(deviceID: String) async throws -> DeviceStopReceipt {
        try await recorder.stopDevice(token: endpoint.bearerToken, deviceID: deviceID)
    }

    func sessions() async throws -> SessionList {
        try await recorder.sessions(token: endpoint.bearerToken)
    }

    func probeSession(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> SessionProbeResult {
        try await recorder.probe(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }

    func toolCapabilities(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ToolCapabilityReport {
        try await recorder.toolCapabilities(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }

    func listApplications(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> ApplicationList {
        throw TrailClientError(code: .internal, message: "Application call was not configured.")
    }

    func performApplicationOperation(
        deviceID: String,
        operation: ClientApplicationOperation,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ApplicationOperationReceipt {
        try await recorder.performApplicationOperation(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            operation: operation,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }

    func readLogBackfill(
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        limit: Int,
        lookbackSeconds: Int,
        source: LogSource?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LogBackfillResult {
        try await recorder.logBackfill(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            scope: scope,
            applicationID: applicationID,
            limit: limit,
            lookbackSeconds: lookbackSeconds,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }

    func captureAccessibilityTree(
        deviceID _: String,
        detail _: AccessibilityTreeDetail,
        applicationID _: String?,
        include _: Set<AccessibilityTreeLayer>,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> AccessibilityTreeResult {
        throw TrailClientError(
            code: .internal,
            message: "Accessibility tree capture is not configured in this test wire.",
        )
    }

    func accessibilityHitTest(
        deviceID _: String,
        point _: NormalizedPoint,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> AccessibilityHitTestResult {
        throw TrailClientError(
            code: .internal,
            message: "Accessibility hit-test is not configured in this test wire.",
        )
    }

    func readAccessibilitySettings(
        deviceID _: String,
        mode _: AccessibilitySettingsReadMode,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> AccessibilitySettingsResult {
        throw TrailClientError(code: .internal, message: "Settings read is not configured.")
    }

    func applyAccessibilitySetting(
        deviceID _: String,
        key _: AccessibilitySettingKey,
        value _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> AccessibilitySettingMutationResult {
        throw TrailClientError(code: .internal, message: "Settings set is not configured.")
    }

    func restartAccessibilityService(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> AccessibilityServiceRestartResult {
        throw TrailClientError(code: .internal, message: "Accessibility service restart is not configured.")
    }

    func restoreAccessibilitySettings(
        deviceID _: String,
        settings _: [AccessibilitySettingState],
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> AccessibilitySettingsResult {
        throw TrailClientError(code: .internal, message: "Settings restore is not configured.")
    }

    func screenInfo(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ScreenInfo {
        try await recorder.screenInfo(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }

    func captureScreenImage(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ScreenCapture {
        try await recorder.screenshot(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }

    func capturePerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> PerceptionSnapshot {
        try await recorder.perception(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }

    func performInput(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        actionID: String,
        action: InputAction,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool,
        expectScreenReader _: ScreenReaderExpectation?,
        agentEvidence _: Bool
    ) async throws -> ActionReceipt {
        try await recorder.performInput(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            actionID: actionID,
            action: action,
            completion: completion,
            scrollIntoView: scrollIntoView,
        )
    }

    func scroll(
        deviceID: String,
        request: ScrollRequest,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        agentEvidence: Bool
    ) async throws -> ScrollResult {
        try await recorder.scroll(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            request: request,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            agentEvidence: agentEvidence,
        )
    }

    func waitForSynchronization(
        deviceID _: String,
        applicationID _: String?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
        policy _: InputCompletionPolicy,
        baseline _: ObservationReference?,
        visualBaseline _: VisualObservationReference?,
    ) async throws -> SynchronizationWaitResult {
        throw TrailClientError(code: .internal, message: "Unexpected synchronization wait.")
    }

    func shutdown() async throws -> DaemonShutdownResult {
        try await recorder.shutdown(token: endpoint.bearerToken)
    }
}

private struct HoldOpenCall: Sendable {
    let token: String
    let deviceID: String
    let clientKind: TrailClientKind
    let clientInstanceID: String
}

private actor HoldOpener: TrailClientSessionHoldOpening {
    private let unauthorizedTokens: Set<String>
    private var observedCalls: [HoldOpenCall] = []

    init(unauthorizedTokens: Set<String> = []) {
        self.unauthorizedTokens = unauthorizedTokens
    }

    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> SessionHold {
        observedCalls.append(HoldOpenCall(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        ))
        if unauthorizedTokens.contains(endpoint.bearerToken) {
            throw TrailClientError(code: .unauthenticated, message: "Expired hold token.")
        }
        let (events, continuation) = AsyncThrowingStream<SessionHoldEvent, any Error>.makeStream()
        continuation.finish()
        return SessionHold(acquiredSession: sampleSession(), events: events, release: {})
    }

    func calls() -> [HoldOpenCall] { observedCalls }
}

private struct NeverHoldOpener: TrailClientSessionHoldOpening {
    func open(
        endpoint _: DaemonEndpoint,
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> SessionHold {
        throw TrailClientError(code: .internal, message: "Unexpected hold open in test.")
    }
}

private struct StreamOpenCall: Sendable {
    let token: String
    let deviceID: String
    let clientKind: TrailClientKind
    let clientInstanceID: String
}

private actor RecordingStreamOpener: TrailClientScreenStreamOpening {
    private var observedCalls: [StreamOpenCall] = []

    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ScreenStream {
        observedCalls.append(StreamOpenCall(
            token: endpoint.bearerToken,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        ))
        throw TrailClientError(
            code: .timeout,
            message: "The recording stream opener stops after admission.",
        )
    }

    func calls() -> [StreamOpenCall] { observedCalls }
}

private struct NeverStreamOpener: TrailClientScreenStreamOpening {
    func open(
        endpoint _: DaemonEndpoint,
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> ScreenStream {
        throw TrailClientError(code: .internal, message: "Unexpected stream open in test.")
    }
}

private func makeClient(
    lifecycle: LifecycleStub,
    wire: WireRecorder = WireRecorder(),
    holdOpener: any TrailClientSessionHoldOpening = NeverHoldOpener(),
    streamOpener: any TrailClientScreenStreamOpening = NeverStreamOpener(),
    clientKind: TrailClientKind = .test,
    clientInstanceID: String = "test-client",
) -> TrailClient {
    TrailClient(
        configuration: TrailClientConfiguration(
            dataDirectory: URL(fileURLWithPath: "/tmp/trail-client-facade-tests", isDirectory: true),
        ),
        clientKind: clientKind,
        clientInstanceID: clientInstanceID,
        lifecycle: lifecycle,
        wireFactory: RecordingWireFactory(recorder: wire),
        sessionHoldOpener: holdOpener,
        screenStreamOpener: streamOpener,
    )
}

private func loadedState(
    token: String,
    bootID: String = "boot-one",
    processID: Int32 = 40,
    version: TrailProtocolVersion = .current,
) -> LoadedDaemonState {
    let baseURL = URL(string: "http://127.0.0.1:43123")!
    let registry = ClientDaemonRegistry(
        schemaVersion: ClientDaemonRegistry.currentSchemaVersion,
        protocolVersion: version,
        pid: processID,
        processStartIdentity: "darwin:\(processID):100:1",
        daemonBootID: bootID,
        baseURL: baseURL,
        canonicalHost: "127.0.0.1:43123",
        tokenRelativePath: "credentials/\(bootID).token",
        createdAt: Date(timeIntervalSince1970: 1),
        readyAt: Date(timeIntervalSince1970: 2),
        buildIdentity: nil,
    )
    return LoadedDaemonState(
        registry: registry,
        endpoint: DaemonEndpoint(
            baseURL: baseURL,
            canonicalHost: registry.canonicalHost,
            bearerToken: token,
            daemonBootID: bootID,
            processID: processID,
            protocolVersion: version,
        ),
    )
}

private func sampleMetadata() -> ResponseMetadata {
    ResponseMetadata(protocolVersion: .current, correlationID: "corr-test")
}

private func sampleActionReceipt(deviceID: String, actionID: String) -> ActionReceipt {
    ActionReceipt(
        actionID: actionID,
        deviceID: deviceID,
        sessionID: "session-test",
        generation: 1,
        sequence: 1,
        kind: .home,
        scope: .physical,
        outcome: .performed,
        action: .init(kind: .home, scope: .physical),
        resolution: nil,
        timing: .init(
            queueNanoseconds: 1,
            resolutionNanoseconds: 0,
            dispatchNanoseconds: 1,
            totalNanoseconds: 2,
        ),
        metadata: sampleMetadata(),
    )
}

private func sampleGeometry() -> ScreenGeometry {
    ScreenGeometry(
        viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
        pixelSize: .init(width: 1170, height: 2532),
        scale: 3,
        orientation: .portrait,
        devicePhysicalOrientation: .portrait,
    )
}

private func sampleScreenInfo() -> ScreenInfo {
    ScreenInfo(
        deviceID: sampleDeviceID,
        geometry: sampleGeometry(),
        sessionID: "session-test",
        generation: 1,
        capturedAtMonotonicNanoseconds: 20,
        metadata: sampleMetadata(),
    )
}

private func sampleScreenCapture() -> ScreenCapture {
    ScreenCapture(
        deviceID: sampleDeviceID,
        png: Data([137, 80, 78, 71]),
        geometry: sampleGeometry(),
        sha256: String(repeating: "0", count: 64),
        sessionID: "session-test",
        generation: 1,
        capturedAtMonotonicNanoseconds: 20,
        metadata: sampleMetadata(),
    )
}

private func samplePerceptionSnapshot(applicationID: String) -> PerceptionSnapshot {
    PerceptionSnapshot(
        snapshotID: "snapshot-test",
        deviceID: sampleDeviceID,
        applicationID: applicationID,
        geometry: sampleGeometry(),
        quality: .complete,
        truncated: false,
        elements: [
            .init(
                elementID: "node-0",
                stableID: "stable-" + String(repeating: "1", count: 64),
                index: 0,
                depth: 0,
                role: .application,
                platformRole: "Application",
                frameInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
                enabled: true,
            ),
        ],
        sessionID: "session-test",
        generation: 1,
        mutationSequence: 0,
        capturedAtMonotonicNanoseconds: 20,
        semanticFingerprint: String(repeating: "2", count: 64),
        metadata: sampleMetadata(),
    )
}

private func sampleDeviceList() -> DeviceList {
    DeviceList(
        devices: [
            DeviceDescriptor(
                deviceID: sampleDeviceID,
                reference: "ios-1111111",
                platform: .ios,
                environment: .simulator,
                name: "iPhone Test",
                runtime: "iOS Test",
                observedState: .started,
                bootIdentity: "boot-device",
                sessionReadiness: .ready,
                diagnostic: nil,
                observedMonotonicNanoseconds: 10,
            ),
        ],
        diagnostics: [],
        metadata: sampleMetadata(),
    )
}

/// A started simulator and a started physical iPhone.
private func mixedDeviceList() -> DeviceList {
    DeviceList(
        devices: sampleDeviceList().devices + [
            DeviceDescriptor(
                deviceID: "ios-device:00008150-001A2B3C4D5E6F70",
                reference: "ios-0000815",
                platform: .ios,
                environment: .physical,
                name: "Ada's iPhone",
                runtime: "iOS Test",
                observedState: .started,
                bootIdentity: nil,
                sessionReadiness: .ready,
                diagnostic: nil,
                observedMonotonicNanoseconds: 10,
            ),
        ],
        diagnostics: [],
        metadata: sampleMetadata(),
    )
}

private func sampleSession() -> SessionSnapshot {
    SessionSnapshot(
        deviceID: sampleDeviceID,
        sessionID: "session-test",
        daemonBootID: "boot-one",
        generation: 1,
        bootIdentity: "boot-device",
        state: .ready,
        readiness: .ready,
        owners: [],
        claims: [],
        refcount: 1,
        health: .healthy,
        createdMonotonicNanoseconds: 10,
        idleSinceMonotonicNanoseconds: nil,
        lastFailure: nil,
        staleReleaseCount: 0,
    )
}

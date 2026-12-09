import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailTools

@Suite("Trail Tools foundation")
struct TrailToolboxTests {
    @Test("Capability catalog has stable public identifiers")
    func stableCapabilityCatalog() {
        #expect(
            ToolCapabilityID.allCases.map(\.rawValue) == [
                "logs",
                "performance",
                "accessibility",
                "location",
                "permissions",
                "biometrics",
                "clipboard",
                "appData",
                "network",
                "camera",
                "screenReader",
                "regional",
            ]
        )
        #expect(ToolCapabilityStatus.allCases == [.ready, .degraded, .unavailable])
    }

    @Test("Availability and reports canonicalize provider ordering")
    func deterministicModels() throws {
        let deviceID = try DeviceID(
            namespace: .iOSSimulator,
            nativeIdentifier: "model-device"
        )
        let logs = ToolCapabilityAvailability(
            id: .logs,
            status: .ready,
            operations: [
                makeToolOperation("stream"), makeToolOperation("read"), makeToolOperation("read"), makeToolOperation("clear"),
            ]
        )
        let accessibility = ToolCapabilityAvailability(
            id: .accessibility,
            status: .degraded,
            operations: [makeToolOperation("inspect")],
            diagnostic: SafeDiagnostic(
                code: "limited",
                message: "Only inspection is available."
            )
        )
        let report = ToolCapabilityReport(
            providerID: "ios-tools",
            deviceID: deviceID,
            sessionID: "session-1",
            generation: 1,
            capabilities: [logs, accessibility]
        )

        #expect(logs.operations.map(\.id) == ["clear", "read", "read", "stream"])
        #expect(report.capabilities.map(\.id) == [.accessibility, .logs])

        let decoded = try JSONDecoder().decode(
            ToolCapabilityReport.self,
            from: JSONEncoder().encode(report)
        )
        #expect(decoded == report)
        #expect(decoded.capabilities.map(\.id) == [.accessibility, .logs])
    }

    @Test("Toolbox rejects duplicate namespace providers with a typed error")
    func duplicateProvider() {
        let first = FakeToolProvider(
            providerID: "ios-primary",
            namespace: .iOSSimulator
        ) { _ in [] }
        let duplicate = FakeToolProvider(
            providerID: "ios-duplicate",
            namespace: .iOSSimulator
        ) { _ in [] }

        do {
            _ = try TrailToolbox(providers: [first, duplicate])
            Issue.record("Duplicate namespaces must fail composition")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
            #expect(
                error.details == [
                    .init(key: "namespace", value: DeviceNamespace.iOSSimulator.rawValue),
                    .init(key: "existingProviderId", value: "ios-primary"),
                    .init(key: "duplicateProviderId", value: "ios-duplicate"),
                ]
            )
        } catch {
            Issue.record("Expected TrailError, received \(error)")
        }
    }

    @Test("Toolbox rejects an empty provider ID at composition")
    func emptyProviderID() {
        let provider = FakeToolProvider(
            providerID: " \n",
            namespace: .iOSSimulator
        ) { _ in [] }

        do {
            _ = try TrailToolbox(providers: [provider])
            Issue.record("Empty provider IDs must fail composition")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
            #expect(
                error.details == [
                    .init(key: "field", value: "providerId"),
                    .init(key: "namespace", value: DeviceNamespace.iOSSimulator.rawValue),
                ]
            )
        } catch {
            Issue.record("Expected TrailError, received \(error)")
        }
    }

    @Test("Toolbox rejects provider IDs duplicated across namespaces")
    func duplicateProviderID() {
        let first = FakeToolProvider(
            providerID: "shared",
            namespace: .iOSSimulator
        ) { _ in [] }
        let duplicate = FakeToolProvider(
            providerID: "shared",
            namespace: .androidEmulator
        ) { _ in [] }

        do {
            _ = try TrailToolbox(providers: [first, duplicate])
            Issue.record("Duplicate provider IDs must fail composition")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
            #expect(
                error.details == [
                    .init(key: "providerId", value: "shared"),
                    .init(key: "existingNamespace", value: DeviceNamespace.iOSSimulator.rawValue),
                    .init(key: "duplicateNamespace", value: DeviceNamespace.androidEmulator.rawValue),
                ]
            )
        } catch {
            Issue.record("Expected TrailError, received \(error)")
        }
    }

    @Test("Toolbox reports a missing namespace provider without replacing the Session")
    func missingProvider() async throws {
        let fixture = try Self.makeFixture(nativeID: "missing-provider")
        let toolbox = try TrailToolbox(providers: [])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("missing-provider")
            ) { access in
                try await toolbox.capabilities(using: access)
            }
        }

        #expect(error.code == .capabilityUnavailable)
        #expect(
            error.details == [
                .init(key: "namespace", value: DeviceNamespace.iOSSimulator.rawValue)
            ]
        )
        let snapshot = try #require((await fixture.runtime.sessionSnapshots()).first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.state == .ready)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Provider receives the exact Session context and report remains generation-bound")
    func contextPropagation() async throws {
        let fixture = try Self.makeFixture(nativeID: "context")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { context in
            [
                ToolCapabilityAvailability(
                    id: .logs,
                    status: .ready,
                    operations: [makeToolOperation("stream"), makeToolOperation("read")],
                    diagnostic: SafeDiagnostic(
                        code: context.sessionID,
                        message: context.deviceID.rawValue,
                        fields: [
                            .init(key: "generation", value: String(context.generation))
                        ]
                    )
                ),
                ToolCapabilityAvailability(
                    id: .performance,
                    status: .ready,
                    operations: [makeToolOperation("processes"), makeToolOperation("sample")]
                ),
            ]
        }
        let toolbox = try TrailToolbox(providers: [provider])

        let report = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("context")
        ) { access in
            try await toolbox.capabilities(using: access)
        }

        #expect(report.providerID == provider.providerID)
        #expect(report.deviceID == fixture.device.deviceID)
        #expect(report.generation > 0)
        #expect(report.capabilities.map(\.id) == [.logs, .performance])
        let diagnostic = try #require(report.capabilities.first?.diagnostic)
        #expect(diagnostic.code == report.sessionID)
        #expect(diagnostic.message == report.deviceID.rawValue)
        #expect(
            diagnostic.fields == [
                .init(key: "generation", value: String(report.generation))
            ]
        )
        _ = await fixture.runtime.shutdown()
    }

    @Test("Location set and clear readback preserve Session identity and revision")
    func locationMutationReadbackPreservesSessionIdentity() async throws {
        let fixture = try Self.makeFixture(nativeID: "location-readback")
        let coordinates = try LocationCoordinates(latitude: -23.55052, longitude: -46.633308)
        let provider = FakeLocationToolProvider()
        let toolbox = try TrailToolbox(providers: [provider])

        let results = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("location-readback")
        ) { access in
            _ = try await toolbox.setLocation(coordinates, using: access)
            let afterSet = try await toolbox.currentLocation(using: access)
            _ = try await toolbox.clearLocation(using: access)
            let afterClear = try await toolbox.currentLocation(using: access)
            #expect(afterSet.deviceID == access.deviceID)
            #expect(afterSet.sessionID == access.sessionID)
            #expect(afterSet.generation == access.generation)
            return (afterSet, afterClear)
        }

        #expect(
            results.0.state
                == .set(coordinates: coordinates, provenance: .direct, revision: 1)
        )
        #expect(results.1.state == .cleared(provenance: .direct, revision: 2))
        let snapshot = try #require((await fixture.runtime.sessionSnapshots()).first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Failed native location mutation does not publish an applied state")
    func failedLocationMutationRemainsUnknown() async throws {
        let fixture = try Self.makeFixture(nativeID: "location-failure")
        let providerError = TrailError(
            code: .hostTransportUnavailable,
            message: "Fake location mutation failed."
        )
        let toolbox = try TrailToolbox(
            providers: [FakeLocationToolProvider(setError: providerError)]
        )

        let errors = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("location-failure")
        ) { access in
            let mutationError = await Self.captureTrailError {
                try await toolbox.setLocation(
                    try LocationCoordinates(latitude: 1, longitude: 2),
                    using: access
                )
            }
            let readbackError = await Self.captureTrailError {
                try await toolbox.currentLocation(using: access)
            }
            return (mutationError, readbackError)
        }

        #expect(errors.0.code == .hostTransportUnavailable)
        #expect(errors.1.code == .capabilityUnavailable)
        #expect(errors.1.details.contains(.init(key: "state", value: "unknown")))
        _ = await fixture.runtime.shutdown()
    }

    @Test("A trip records its initial position and every tick")
    func tripUpdatesReadback() async throws {
        let fixture = try Self.makeFixture(nativeID: "location-trip-readback")
        let toolbox = try TrailToolbox(providers: [FakeLocationToolProvider()])
        let start = try LocationCoordinates(latitude: 0, longitude: 0)
        let end = try LocationCoordinates(latitude: 0, longitude: 0.000_001)
        let path = try LocationTripPath(points: [start, end], mode: .walk)

        let readback = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("location-trip-readback")
        ) { access in
            let player = LocationTripPlayer(
                sink: ToolboxLocationTripSink(toolbox: toolbox, access: access),
                clock: ImmediateLocationTripClock()
            )
            try await player.start(path: path, ownerID: "trip-owner")
            try await waitForLocationTripToComplete(player)
            return try await toolbox.currentLocation(using: access)
        }

        #expect(
            readback.state
                == .set(coordinates: end, provenance: .trip, revision: 2)
        )
        _ = await fixture.runtime.shutdown()
    }

    @Test("Location state is discarded at Session teardown and replacement")
    func locationStateFollowsSessionLifecycle() async throws {
        let stateStore = LocationAppliedStateStore()
        let lifecycleSink = LocationStateTrackingLifecycleSink(
            stateStore: stateStore,
            downstream: NoopRuntimeLifecycleEventSink()
        )
        let provider = FakeLocationToolProvider()
        let toolbox = try TrailToolbox(
            providers: [provider],
            locationStateStore: stateStore
        )
        let first = try Self.makeFixture(
            nativeID: "location-lifecycle",
            lifecycleSink: lifecycleSink
        )
        let coordinates = try LocationCoordinates(latitude: 1, longitude: 2)

        try await first.runtime.withSession(
            deviceID: first.device.deviceID,
            owner: try Self.owner("location-lifecycle-first")
        ) { access in
            _ = try await toolbox.setLocation(coordinates, using: access)
        }
        #expect(stateStore.entryCount == 1)
        _ = await first.runtime.shutdown()
        #expect(stateStore.entryCount == 0)

        let replacement = try Self.makeFixture(
            nativeID: "location-lifecycle",
            lifecycleSink: lifecycleSink
        )
        let error = await Self.captureTrailError {
            try await replacement.runtime.withSession(
                deviceID: replacement.device.deviceID,
                owner: try Self.owner("location-lifecycle-replacement")
            ) { access in
                try await toolbox.currentLocation(using: access)
            }
        }
        #expect(error.code == .capabilityUnavailable)
        #expect(error.details.contains(.init(key: "state", value: "unknown")))
        _ = await replacement.runtime.shutdown()
        #expect(stateStore.entryCount == 0)
    }

    @Test("Toolbox rejects duplicate capability IDs from a provider")
    func duplicateCapabilityIDs() async throws {
        let fixture = try Self.makeFixture(nativeID: "duplicate-capabilities")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { _ in
            [
                ToolCapabilityAvailability(
                    id: .logs,
                    status: .ready,
                    operations: [makeToolOperation("read")]
                ),
                ToolCapabilityAvailability(
                    id: .logs,
                    status: .ready,
                    operations: [makeToolOperation("read")]
                ),
            ]
        }
        let toolbox = try TrailToolbox(providers: [provider])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("duplicate-capabilities")
            ) { access in
                try await toolbox.capabilities(using: access)
            }
        }

        #expect(error.code == .invalidArgument)
        #expect(
            error.details == [
                .init(key: "providerId", value: provider.providerID),
                .init(key: "capability", value: ToolCapabilityID.logs.rawValue),
            ]
        )
        _ = await fixture.runtime.shutdown()
    }

    @Test("Toolbox rejects empty operation IDs from a provider")
    func emptyOperationID() async throws {
        let fixture = try Self.makeFixture(nativeID: "empty-operation")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { _ in
            [
                ToolCapabilityAvailability(
                    id: .logs,
                    status: .ready,
                    operations: [makeToolOperation(" ")]
                )
            ]
        }
        let toolbox = try TrailToolbox(providers: [provider])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("empty-operation")
            ) { access in
                try await toolbox.capabilities(using: access)
            }
        }

        #expect(error.code == .invalidArgument)
        #expect(
            error.details == [
                .init(key: "providerId", value: provider.providerID),
                .init(key: "capability", value: ToolCapabilityID.logs.rawValue),
                .init(key: "field", value: "operationId"),
            ]
        )
        _ = await fixture.runtime.shutdown()
    }

    @Test("Toolbox rejects duplicate operation IDs within a capability")
    func duplicateOperationIDs() async throws {
        let fixture = try Self.makeFixture(nativeID: "duplicate-operations")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { _ in
            [
                ToolCapabilityAvailability(
                    id: .logs,
                    status: .ready,
                    operations: [makeToolOperation("read"), makeToolOperation("read")]
                )
            ]
        }
        let toolbox = try TrailToolbox(providers: [provider])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("duplicate-operations")
            ) { access in
                try await toolbox.capabilities(using: access)
            }
        }

        #expect(error.code == .invalidArgument)
        #expect(
            error.details == [
                .init(key: "providerId", value: provider.providerID),
                .init(key: "capability", value: ToolCapabilityID.logs.rawValue),
                .init(key: "operationId", value: "read"),
            ]
        )
        _ = await fixture.runtime.shutdown()
    }

    @Test("Toolbox rejects a capability without operation entries")
    func emptyOperationList() async throws {
        let fixture = try Self.makeFixture(nativeID: "empty-operations")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { _ in
            [ToolCapabilityAvailability(id: .logs, status: .ready)]
        }
        let toolbox = try TrailToolbox(providers: [provider])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("empty-operations")
            ) { access in
                try await toolbox.capabilities(using: access)
            }
        }

        #expect(error.code == .invalidArgument)
        #expect(error.details.contains(.init(key: "field", value: "operations")))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Toolbox rejects a non-ready operation without a diagnostic")
    func nonReadyOperationNeedsDiagnostic() async throws {
        let fixture = try Self.makeFixture(nativeID: "operation-diagnostic")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { _ in
            [
                ToolCapabilityAvailability(
                    id: .logs,
                    status: .unavailable,
                    operations: [makeToolOperation("read", status: .unavailable)],
                    diagnostic: makeDomainDiagnostic()
                )
            ]
        }
        let toolbox = try TrailToolbox(providers: [provider])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("operation-diagnostic")
            ) { access in
                try await toolbox.capabilities(using: access)
            }
        }

        #expect(error.code == .invalidArgument)
        #expect(error.details.contains(.init(key: "operationId", value: "read")))
        #expect(error.details.contains(.init(key: "field", value: "diagnostic")))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Toolbox rejects an aggregate capability status that disagrees with operations")
    func capabilityStatusMustMatchOperations() async throws {
        let fixture = try Self.makeFixture(nativeID: "status-mismatch")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { _ in
            [
                ToolCapabilityAvailability(
                    id: .logs,
                    status: .unavailable,
                    operations: [makeToolOperation("read")],
                    diagnostic: makeDomainDiagnostic()
                )
            ]
        }
        let toolbox = try TrailToolbox(providers: [provider])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("status-mismatch")
            ) { access in
                try await toolbox.capabilities(using: access)
            }
        }

        #expect(error.code == .invalidArgument)
        #expect(error.details.contains(.init(key: "expectedStatus", value: "ready")))
        #expect(error.details.contains(.init(key: "actualStatus", value: "unavailable")))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Toolbox rejects a non-ready capability without a domain diagnostic")
    func nonReadyCapabilityNeedsDiagnostic() async throws {
        let fixture = try Self.makeFixture(nativeID: "capability-diagnostic")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { _ in
            [
                ToolCapabilityAvailability(
                    id: .logs,
                    status: .unavailable,
                    operations: [
                        makeToolOperation(
                            "read",
                            status: .unavailable,
                            diagnostic: makeOperationDiagnostic()
                        )
                    ]
                )
            ]
        }
        let toolbox = try TrailToolbox(providers: [provider])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("capability-diagnostic")
            ) { access in
                try await toolbox.capabilities(using: access)
            }
        }

        #expect(error.code == .invalidArgument)
        #expect(error.details.contains(.init(key: "capability", value: "logs")))
        #expect(error.details.contains(.init(key: "field", value: "diagnostic")))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Cancellation reaches capability discovery")
    func cancellation() async throws {
        let fixture = try Self.makeFixture(nativeID: "cancellation")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { _ in
            try await Task.sleep(for: .seconds(60))
            return []
        }
        let toolbox = try TrailToolbox(providers: [provider])
        try await closingOnExit({ _ = await fixture.runtime.shutdown() }) {
            try await fixture.runtime.withSessionHandle(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("cancellation")
            ) { handle in
                let discovery = Task {
                    try await toolbox.capabilities(using: handle.access)
                }

                await Task.yield()
                discovery.cancel()
                do {
                    _ = try await discovery.value
                    Issue.record("Cancelled capability discovery must not publish a report")
                } catch {
                    #expect(error is CancellationError)
                }
            }
        }
    }

    @Test("A provider timeout remains typed and the finite Session is released")
    func timeoutPropagation() async throws {
        let fixture = try Self.makeFixture(nativeID: "timeout")
        let provider = FakeToolProvider(
            providerID: "ios-tools",
            namespace: .iOSSimulator
        ) { _ in
            throw TrailError(
                code: .timeout,
                message: "Capability discovery exceeded its provider deadline.",
                retryable: true
            )
        }
        let toolbox = try TrailToolbox(providers: [provider])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("timeout")
            ) { access in
                try await toolbox.capabilities(using: access)
            }
        }

        #expect(error.code == .timeout)
        #expect(error.retryable)
        let snapshot = try #require((await fixture.runtime.sessionSnapshots()).first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    private static func makeFixture(
        nativeID: String,
        lifecycleSink: any RuntimeLifecycleEventSink = NoopRuntimeLifecycleEventSink()
    ) throws -> Fixture {
        let deviceID = try DeviceID(
            namespace: .iOSSimulator,
            nativeIdentifier: nativeID
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "iPhone \(nativeID)",
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "boot-\(nativeID)",
            observedMonotonicNanoseconds: 1
        )
        let adapter = FakeSessionAdapter(devices: [device])
        return Fixture(
            device: device,
            runtime: try RuntimeCoordinator(
                daemonBootID: "daemon-\(nativeID)",
                adapters: [adapter],
                clock: FakeRuntimeClock(),
                idGenerator: FakeIDGenerator(),
                lifecycleSink: lifecycleSink
            )
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "tools-tests",
            operation: "tools.capabilities",
            correlationID: suffix
        )
    }

    private static func captureTrailError<Result: Sendable>(
        _ operation: @Sendable () async throws -> Result
    ) async -> TrailError {
        do {
            _ = try await operation()
            return TrailError(code: .internal, message: "Expected the operation to fail.")
        } catch let error as TrailError {
            return error
        } catch {
            return TrailError(
                code: .internal,
                message: "Expected TrailError, received \(error)."
            )
        }
    }

    private struct Fixture {
        let device: DeviceDescriptor
        let runtime: RuntimeCoordinator
    }

}

private func makeToolOperation(
    _ id: String,
    status: ToolCapabilityStatus = .ready,
    diagnostic: SafeDiagnostic? = nil
) -> ToolOperationAvailability {
    ToolOperationAvailability(id: id, status: status, diagnostic: diagnostic)
}

private func makeOperationDiagnostic() -> SafeDiagnostic {
    SafeDiagnostic(code: "operation-unavailable", message: "Operation unavailable.")
}

private func makeDomainDiagnostic() -> SafeDiagnostic {
    SafeDiagnostic(code: "capability-unavailable", message: "Capability unavailable.")
}

private struct FakeToolProvider: ToolProvider {
    let providerID: String
    let namespace: DeviceNamespace
    let operation: @Sendable (ToolSessionContext) async throws -> [ToolCapabilityAvailability]

    init(
        providerID: String,
        namespace: DeviceNamespace,
        operation: @escaping @Sendable (ToolSessionContext) async throws
            -> [ToolCapabilityAvailability]
    ) {
        self.providerID = providerID
        self.namespace = namespace
        self.operation = operation
    }

    func capabilities(
        for context: ToolSessionContext
    ) async throws -> [ToolCapabilityAvailability] {
        try await operation(context)
    }
}

private struct FakeLocationToolProvider: LocationToolProvider {
    let providerID = "ios-location-tools"
    let namespace = DeviceNamespace.iOSSimulator
    let setError: TrailError?

    init(setError: TrailError? = nil) {
        self.setError = setError
    }

    func capabilities(
        for _: ToolSessionContext
    ) async throws -> [ToolCapabilityAvailability] {
        [
            ToolCapabilityAvailability(
                id: .location,
                status: .ready,
                operations: [ToolOperationAvailability(id: "current", status: .ready)]
            )
        ]
    }

    func setLocation(
        _: LocationCoordinates,
        for _: ToolSessionContext
    ) async throws {
        if let setError { throw setError }
    }

    func clearLocation(for _: ToolSessionContext) async throws {}
}

private struct ToolboxLocationTripSink: LocationTripPositionSink {
    let toolbox: TrailToolbox
    let access: DeviceSessionAccess

    func setLocation(_ coordinates: LocationCoordinates, place: LocationPlace?) async throws {
        _ = try await toolbox.setLocation(
            coordinates,
            place: place,
            provenance: .trip,
            using: access
        )
    }
}

private struct ImmediateLocationTripClock: LocationTripClock {
    func sleep(for _: Duration) async throws {
        try Task.checkCancellation()
    }
}

private func waitForLocationTripToComplete(
    _ player: LocationTripPlayer,
    attempts: Int = 1_000
) async throws {
    for _ in 0 ..< attempts {
        if await player.status().phase == .completed { return }
        await Task.yield()
    }
    throw TrailError(code: .timeout, message: "Location trip did not complete in the test.")
}

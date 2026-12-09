import TrailRuntime

public struct LifecycleConformanceResult: Sendable, Hashable {
    public let firstSessionID: String
    public let secondSessionID: String
    public let generation: UInt64
    public let finalSnapshots: [SessionSnapshot]
}

public struct OutputConformanceResult: Sendable, Hashable {
    public let screen: ScreenInfo
    public let screenshot: ScreenCapture
    public let perception: PerceptionSnapshot
    public let finalSnapshots: [SessionSnapshot]
}

public struct InputConformanceResult: Sendable, Hashable {
    public let receipts: [ActionReceipt]
    public let finalSnapshots: [SessionSnapshot]
}

public enum RuntimeConformanceHarness {
    /// Adapter-neutral lifecycle used first by the fake and later by the real iOS adapter.
    public static func exerciseSharedLifecycle(
        runtime: RuntimeCoordinator,
        deviceID: DeviceID
    ) async throws -> LifecycleConformanceResult {
        // Both opens run to completion before either is judged, so a failure in one cannot orphan
        // the handle the other acquired.
        async let first = Self.acquireConformanceSession(runtime, deviceID, "conformance-a")
        async let second = Self.acquireConformanceSession(runtime, deviceID, "conformance-b")
        let results = await [first, second]
        var acquired: [SessionHandle] = []
        for result in results {
            if case .success(let handle) = result { acquired.append(handle) }
        }
        let handles = acquired
        var lifecycle: LifecycleConformanceResult?
        try await closingOnExit({ for handle in handles { await handle.close() } }) {
            let firstHandle = try results[0].get()
            let secondHandle = try results[1].get()
            _ = try await firstHandle.access.ping()
            _ = try await secondHandle.access.ping()
            lifecycle = LifecycleConformanceResult(
                firstSessionID: firstHandle.access.sessionID,
                secondSessionID: secondHandle.access.sessionID,
                generation: firstHandle.access.generation,
                finalSnapshots: []
            )
        }
        guard let result = lifecycle else {
            preconditionFailure("The lifecycle body returned without recording a result or throwing.")
        }
        return LifecycleConformanceResult(
            firstSessionID: result.firstSessionID,
            secondSessionID: result.secondSessionID,
            generation: result.generation,
            finalSnapshots: await runtime.sessionSnapshots()
        )
    }

    private static func acquireConformanceSession(
        _ runtime: RuntimeCoordinator,
        _ deviceID: DeviceID,
        _ name: String
    ) async -> Result<SessionHandle, any Error> {
        do {
            return .success(try await runtime.openSession(
                deviceID: deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: name,
                    operation: "conformance.hold",
                    correlationID: name
                )
            ))
        } catch {
            return .failure(error)
        }
    }

    /// Adapter-neutral Output slice. All three reads must be fenced by one Session lease.
    public static func exerciseOutputSlice(
        runtime: RuntimeCoordinator,
        deviceID: DeviceID,
        applicationID: String
    ) async throws -> OutputConformanceResult {
        let request = try PerceptionRequest(applicationID: applicationID)
        let output = try await runtime.withSession(
            deviceID: deviceID,
            owner: try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "output-conformance",
                operation: "conformance.output",
                correlationID: "output-conformance"
            )
        ) { access in
            let screen = try await access.screenGeometry()
            let screenshot = try await access.captureScreenshot()
            let perception = try await access.capturePerceptionSnapshot(request)
            return OutputConformanceResult(
                screen: screen,
                screenshot: screenshot,
                perception: perception,
                finalSnapshots: []
            )
        }

        return OutputConformanceResult(
            screen: output.screen,
            screenshot: output.screenshot,
            perception: output.perception,
            finalSnapshots: await runtime.sessionSnapshots()
        )
    }

    /// Adapter-neutral Input slice. Requests share one finite Session and preserve their order.
    public static func exerciseInputSlice(
        runtime: RuntimeCoordinator,
        deviceID: DeviceID,
        requests: [InputActionRequest]
    ) async throws -> InputConformanceResult {
        let receipts = try await runtime.withSession(
            deviceID: deviceID,
            owner: try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "input-conformance",
                operation: "conformance.input",
                correlationID: "input-conformance"
            )
        ) { access in
            var receipts: [ActionReceipt] = []
            receipts.reserveCapacity(requests.count)
            for request in requests {
                receipts.append(try await access.performInput(request))
            }
            return receipts
        }
        return InputConformanceResult(
            receipts: receipts,
            finalSnapshots: await runtime.sessionSnapshots()
        )
    }
}

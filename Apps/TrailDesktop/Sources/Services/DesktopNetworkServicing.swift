import Foundation
import OSLog
import TrailClient

protocol DesktopNetworkServicing: Sendable {
    func networkCapability(deviceID: String) async throws -> DesktopNetworkCapability
    func networkTrafficState(deviceID: String) async throws -> DesktopNetworkTrafficState
    func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String?,
        javascriptOnly: Bool
    ) async throws -> DesktopNetworkTrafficState
    func stopNetworkTraffic(deviceID: String) async throws -> DesktopNetworkTrafficState
    /// Relaunches the app so the traffic attaches, returning it once it intercepts: the same
    /// operation as the CLI's `trail network traffic start --relaunch` and the MCP's `relaunch: true`.
    func relaunchAndAttachNetwork(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopNetworkTrafficState
    func openNetworkEvents(
        deviceID: String,
        trafficID: String
    ) async throws -> DesktopNetworkEventSubscription
    func reactNativeStatus(deviceID: String, applicationID: String) async throws -> DesktopReactNativeStatus
    /// The app's React Native status as the daemon follows it (`reactNative` observation topic).
    /// A failed reading is a `.failure` element, not the end.
    func observeReactNativeStatus(
        deviceID: String,
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopReactNativeStatus, any Error>>, any Error>
    /// The device's Network capture state as the daemon follows it (`networkTraffic` observation
    /// topic; the read probes the device's proxy and CA). A failed reading is a `.failure`
    /// element, not the end.
    func observeNetworkTraffic(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopNetworkTrafficState, any Error>>, any Error>
    /// Lets Trail read the app again after another debugger took it.
    func reconnectReactNative(deviceID: String, applicationID: String) async throws -> DesktopReactNativeStatus
    func readNetworkBody(trafficID: String, reference: DesktopNetworkBodyReference) async throws -> Data
    /// The traffic's network condition (shaped in the daemon's proxy; the CLI's
    /// `trail network condition` and the MCP's `trail_network_condition*` run the same operation).
    func networkCondition(trafficID: String) async throws -> NetworkCondition
    func applyNetworkCondition(trafficID: String, condition: NetworkCondition) async throws -> NetworkCondition
    func clearNetworkCondition(trafficID: String) async throws -> NetworkCondition
    /// The condition of the device's current traffic as the daemon follows it (`networkCondition`
    /// observation topic): every change made through Trail, by anyone. `trafficID` is the traffic
    /// the caller shows, for services without the channel. A failed reading is a `.failure`
    /// element, not the end.
    func observeNetworkCondition(
        deviceID: String,
        trafficID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopNetworkConditionReading, any Error>>, any Error>
}

/// One reading of the `networkCondition` topic: the traffic it belongs to and its condition.
struct DesktopNetworkConditionReading: Hashable, Sendable {
    let trafficID: String
    let condition: NetworkCondition
}

extension DesktopNetworkServicing {
    /// Services without React Native support behave like a native app: the proxy applies.
    func reactNativeStatus(deviceID _: String, applicationID _: String) async throws -> DesktopReactNativeStatus {
        DesktopReactNativeStatus(state: .noMetro, metro: nil, reactNativeVersion: nil)
    }

    func reconnectReactNative(deviceID _: String, applicationID _: String) async throws -> DesktopReactNativeStatus {
        DesktopReactNativeStatus(state: .noMetro, metro: nil, reactNativeVersion: nil)
    }

    /// Finite fallback for services without the observation channel: one reading, then the end.
    /// Never add a timer here: the daemon owns the cadence.
    func observeReactNativeStatus(
        deviceID: String,
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopReactNativeStatus, any Error>>, any Error> {
        let service = self
        return Self.finiteNetworkReading(topic: "reactNative") {
            try await service.reactNativeStatus(deviceID: deviceID, applicationID: applicationID)
        }
    }

    /// Finite fallback for services without the observation channel: one reading, then the end.
    /// Never add a timer here: the daemon owns the cadence.
    func observeNetworkTraffic(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopNetworkTrafficState, any Error>>, any Error> {
        let service = self
        return Self.finiteNetworkReading(topic: "networkTraffic") {
            try await service.networkTrafficState(deviceID: deviceID)
        }
    }

    /// Finite fallback for services without the observation channel: one reading, then the end.
    /// Never add a timer here: the daemon owns the cadence.
    func observeNetworkCondition(
        deviceID _: String,
        trafficID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopNetworkConditionReading, any Error>>, any Error> {
        let service = self
        return Self.finiteNetworkReading(topic: "networkCondition") {
            DesktopNetworkConditionReading(
                trafficID: trafficID,
                condition: try await service.networkCondition(trafficID: trafficID)
            )
        }
    }

    private static func finiteNetworkReading<Value: Sendable>(
        topic: String,
        read: @escaping @Sendable () async throws -> Value
    ) -> AsyncThrowingStream<DesktopObserved<Result<Value, any Error>>, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.value(.success(try await read())))
                } catch is CancellationError {
                    DesktopLog.tools.debug("Finite read cancelled topic=\(topic, privacy: .private)")
                } catch {
                    DesktopLog.tools.debug(
                        "Finite read failed topic=\(topic, privacy: .private) code=\(error: error)"
                    )
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func readNetworkBody(trafficID _: String, reference _: DesktopNetworkBodyReference) async throws -> Data {
        throw DesktopNetworkServiceError.bodyUnavailable
    }

    /// Services without the proxy's shaping report the condition as unavailable.
    func networkCondition(trafficID _: String) async throws -> NetworkCondition {
        throw DesktopNetworkServiceError.conditionUnavailable
    }

    func applyNetworkCondition(trafficID _: String, condition _: NetworkCondition) async throws -> NetworkCondition {
        throw DesktopNetworkServiceError.conditionUnavailable
    }

    func clearNetworkCondition(trafficID _: String) async throws -> NetworkCondition {
        throw DesktopNetworkServiceError.conditionUnavailable
    }

}

enum DesktopNetworkServiceError: Error, Hashable, Sendable {
    case responseDeviceMismatch
    case responseApplicationMismatch
    case responseTrafficMismatch
    case malformedEvent(String)
    case streamEndedWithoutTerminalEvent
    case localBufferOverflow
    case unknownContinuationState
    case bodyUnavailable
    case conditionUnavailable

    var technicalCode: String {
        switch self {
        case .responseDeviceMismatch: "network_response_device_mismatch"
        case .responseApplicationMismatch: "network_response_application_mismatch"
        case .responseTrafficMismatch: "network_response_traffic_mismatch"
        case let .malformedEvent(field): "network_event_malformed_\(field)"
        case .streamEndedWithoutTerminalEvent: "network_stream_missing_terminal"
        case .localBufferOverflow: "network_stream_local_buffer_overflow"
        case .unknownContinuationState: "network_stream_unknown_continuation_state"
        case .bodyUnavailable: "network_body_unavailable"
        case .conditionUnavailable: "network_condition_unavailable"
        }
    }
}

extension TrailDesktopService: DesktopNetworkServicing {
    func networkCondition(trafficID: String) async throws -> NetworkCondition {
        try await client.networkConditionState(trafficID: trafficID).condition
    }

    func applyNetworkCondition(trafficID: String, condition: NetworkCondition) async throws -> NetworkCondition {
        try await client.applyNetworkCondition(trafficID: trafficID, condition: condition).condition
    }

    func clearNetworkCondition(trafficID: String) async throws -> NetworkCondition {
        try await client.clearNetworkCondition(trafficID: trafficID).condition
    }

    func observeNetworkCondition(
        deviceID: String,
        trafficID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopNetworkConditionReading, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<NetworkConditionState>>.networkCondition(
                deviceID: deviceID
            )),
            topic: "networkCondition"
        ) { (reading: TrailObservedReading<NetworkConditionState>) -> Result<DesktopNetworkConditionReading, any Error> in
            switch reading {
            case let .available(state):
                .success(DesktopNetworkConditionReading(trafficID: state.trafficID, condition: state.condition))
            case let .unavailable(error): .failure(error)
            }
        }
    }

    func readNetworkBody(trafficID: String, reference: DesktopNetworkBodyReference) async throws -> Data {
        let wire = try NetworkBodyReference(
            sha256: reference.sha256,
            byteCount: reference.byteCount,
            capturedCount: reference.capturedCount,
            mediaType: reference.mediaType,
            charset: reference.charset,
            contentEncoding: reference.contentEncoding,
            filename: reference.filename,
            truncated: reference.truncated
        )
        return try await client.readNetworkBody(trafficID: trafficID, reference: wire).data
    }
    func reactNativeStatus(deviceID: String, applicationID: String) async throws -> DesktopReactNativeStatus {
        Self.desktop(try await client.reactNativeStatus(deviceID: deviceID, applicationID: applicationID))
    }

    func reconnectReactNative(deviceID: String, applicationID: String) async throws -> DesktopReactNativeStatus {
        Self.desktop(try await client.reconnectReactNative(deviceID: deviceID, applicationID: applicationID))
    }

    func observeReactNativeStatus(
        deviceID: String,
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopReactNativeStatus, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<ReactNativeStatus>>.reactNative(
                deviceID: deviceID,
                applicationID: applicationID
            )),
            topic: "reactNative"
        ) { reading in
            reading.desktopToolResult { Self.desktop($0) }
        }
    }

    func observeNetworkTraffic(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopNetworkTrafficState, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<NetworkTrafficState>>.networkTraffic(
                deviceID: deviceID
            )),
            topic: "networkTraffic"
        ) { reading in
            reading.desktopToolResult {
                try Self.mapNetworkTrafficState($0, expectedDeviceID: deviceID)
            }
        }
    }

    private static func desktop(_ status: ReactNativeStatus) -> DesktopReactNativeStatus {
        let state: DesktopReactNativeStatus.State = switch status.state {
        case .connected: .connected
        case .noMetro: .noMetro
        case .targetNotFound: .targetNotFound
        case .ambiguousTarget: .ambiguousTarget
        case .displaced: .displaced
        }
        return DesktopReactNativeStatus(
            state: state,
            metro: status.metro,
            reactNativeVersion: status.target?.reactNativeVersion,
            singleDebugger: status.target.map { !$0.capabilities.supportsMultipleDebuggers } ?? false
        )
    }

    func networkCapability(deviceID: String) async throws -> DesktopNetworkCapability {
        Self.mapNetworkCapability(
            try await client.toolCapabilities(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    func networkTrafficState(deviceID: String) async throws -> DesktopNetworkTrafficState {
        try Self.mapNetworkTrafficState(
            try await client.networkTrafficState(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String?,
        javascriptOnly: Bool
    ) async throws -> DesktopNetworkTrafficState {
        try Self.mapNetworkTrafficState(
            try await client.startNetworkTraffic(
                deviceID: deviceID,
                applicationID: applicationID,
                trafficID: trafficID,
                javascriptOnly: javascriptOnly
            ),
            expectedDeviceID: deviceID,
            expectedApplicationID: applicationID,
            expectedTrafficID: trafficID
        )
    }

    func stopNetworkTraffic(deviceID: String) async throws -> DesktopNetworkTrafficState {
        try Self.mapNetworkTrafficState(
            try await client.stopNetworkTraffic(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    func relaunchAndAttachNetwork(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopNetworkTrafficState {
        try Self.mapNetworkTrafficState(
            try await client.relaunchForNetworkTraffic(deviceID: deviceID, applicationID: applicationID),
            expectedDeviceID: deviceID
        )
    }

    func openNetworkEvents(
        deviceID: String,
        trafficID: String
    ) async throws -> DesktopNetworkEventSubscription {
        let stream = try await client.openNetworkEvents(deviceID: deviceID, trafficID: trafficID)
        guard stream.opened.deviceID == deviceID else {
            do {
                try await stream.close()
            } catch {
                DesktopLog.tools.debug(
                    "Mismatched Network stream close failed stream=\(stream.opened.streamID, privacy: .id) error=\(error: error)"
                )
            }
            throw DesktopNetworkServiceError.responseDeviceMismatch
        }
        guard stream.opened.trafficID == trafficID else {
            do {
                try await stream.close()
            } catch {
                DesktopLog.tools.debug(
                    "Mismatched Network stream close failed stream=\(stream.opened.streamID, privacy: .id) error=\(error: error)"
                )
            }
            throw DesktopNetworkServiceError.responseTrafficMismatch
        }
        return await Self.makeNetworkEventSubscription(
            opened: stream.opened,
            events: stream.events,
            close: { try await stream.close() }
        )
    }

    static func mapNetworkCapability(
        _ report: ToolCapabilityReport,
        expectedDeviceID: String
    ) -> DesktopNetworkCapability {
        guard report.deviceID == expectedDeviceID else {
            return unavailableNetworkCapability(code: "network_capability_target_mismatch")
        }
        guard let capability = report.capabilities.first(where: { $0.capabilityID == .network }) else {
            return unavailableNetworkCapability(code: "network_capability_missing")
        }
        if capability.diagnostic?.code == "ios_http_unavailable" {
            return unavailableNetworkCapability(code: "ios_http_unavailable")
        }
        return DesktopNetworkCapability(
            configure: networkOperation("configure", in: capability),
            probe: networkOperation("probe", in: capability),
            clear: networkOperation("clear", in: capability),
            appTraffic: AppInstance.platform(forDeviceID: expectedDeviceID) != nil
                && ["traffic.start", "traffic.stop", "traffic.events"].allSatisfy {
                    networkOperation($0, in: capability).status != .unavailable
                },
            appConnectivity: AppInstance.platform(forDeviceID: expectedDeviceID) != nil
                && ["condition.status", "condition.offline", "condition.clear"].allSatisfy {
                    networkOperation($0, in: capability).status != .unavailable
                },
            supportsDebugInspection: networkOperation("inspect", in: capability).status == .ready
        )
    }

    static func mapNetworkTrafficState(
        _ state: NetworkTrafficState,
        expectedDeviceID: String,
        expectedApplicationID: String? = nil,
        expectedTrafficID: String? = nil
    ) throws -> DesktopNetworkTrafficState {
        guard state.deviceID == expectedDeviceID else {
            throw DesktopNetworkServiceError.responseDeviceMismatch
        }
        if let expectedApplicationID, state.applicationID != expectedApplicationID {
            throw DesktopNetworkServiceError.responseApplicationMismatch
        }
        if let expectedTrafficID, state.trafficID != expectedTrafficID {
            throw DesktopNetworkServiceError.responseTrafficMismatch
        }
        let lifecycle: DesktopNetworkTrafficLifecycle = switch state.lifecycle {
        case .off: .off
        case .starting: .starting
        case .intercepting: .intercepting
        case .reattachRequired: .reattachRequired
        case .stopping: .stopping
        case .failed: .failed
        }
        let source: DesktopNetworkTrafficSource = switch state.source {
        case .javascript: .javascript
        case .instance: .instance
        case .debug: .debug
        case .proxy, nil: .proxy
        }
        return DesktopNetworkTrafficState(
            deviceID: state.deviceID,
            lifecycle: lifecycle,
            trafficID: state.trafficID,
            applicationID: state.applicationID,
            sessionID: state.sessionID,
            generation: state.generation,
            proxy: state.proxy,
            mechanism: state.mechanism,
            caInstalled: state.caInstalled,
            requiresRelaunch: state.requiresRelaunch,
            verified: state.verified,
            openConnectionCount: state.openConnectionCount,
            reason: state.reason,
            source: source,
            inspectorEndpoint: state.inspector?.endpoint,
            reactNativeVersion: state.inspector?.reactNativeVersion
        )
    }

    static func mapNetworkEvent(_ event: NetworkEvent) throws -> DesktopNetworkEvent {
        switch event.kind {
        case .request:
            guard let method = event.method, let url = event.url, let headers = event.headers else {
                throw DesktopNetworkServiceError.malformedEvent("request")
            }
            return .request(
                flowID: event.flowID,
                observedAt: event.observedAt,
                monotonicNanoseconds: event.monotonicNanoseconds,
                method: method,
                url: url,
                headers: headers,
                body: event.body.map(mapNetworkBody)
            )
        case .response:
            guard let status = event.status, let headers = event.headers else {
                throw DesktopNetworkServiceError.malformedEvent("response")
            }
            return .response(
                flowID: event.flowID,
                observedAt: event.observedAt,
                monotonicNanoseconds: event.monotonicNanoseconds,
                status: status,
                statusText: event.statusText,
                headers: headers,
                body: event.body.map(mapNetworkBody)
            )
        case .timing:
            guard let timing = event.timing else {
                throw DesktopNetworkServiceError.malformedEvent("timing")
            }
            return .timing(
                flowID: event.flowID,
                observedAt: event.observedAt,
                monotonicNanoseconds: event.monotonicNanoseconds,
                timing: mapNetworkTiming(timing)
            )
        case .error:
            guard let stage = event.failureStage, let message = event.errorMessage else {
                throw DesktopNetworkServiceError.malformedEvent("failure")
            }
            return .failure(
                flowID: event.flowID,
                observedAt: event.observedAt,
                monotonicNanoseconds: event.monotonicNanoseconds,
                stage: mapNetworkFailureStage(stage),
                kind: event.failureKind.map(mapNetworkFailureKind),
                code: event.errorCode,
                message: message
            )
        }
    }

    static func makeNetworkEventSubscription(
        opened: NetworkEventStreamOpened,
        events upstreamEvents: AsyncThrowingStream<NetworkEventStreamEvent, any Error>,
        close upstreamClose: @escaping @Sendable () async throws -> Void
    ) async -> DesktopNetworkEventSubscription {
        let pair = AsyncThrowingStream<DesktopNetworkStreamEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(256)
        )
        let lifecycle = DesktopNetworkEventLifecycle(
            streamID: opened.streamID,
            continuation: pair.continuation,
            upstreamClose: upstreamClose
        )
        pair.continuation.onTermination = { @Sendable [weak lifecycle] termination in
            guard let lifecycle else { return }
            Task {
                do {
                    try await lifecycle.close()
                } catch {
                    DesktopLog.tools.debug(
                        "Automatic Network event close failed stream=\(opened.streamID, privacy: .id) termination=\(String(describing: termination), privacy: .private) error=\(error: error)"
                    )
                }
            }
        }
        await lifecycle.start {
            await bridgeNetworkEvents(
                streamID: opened.streamID,
                upstreamEvents: upstreamEvents,
                continuation: pair.continuation
            )
        }
        return DesktopNetworkEventSubscription(
            streamID: opened.streamID,
            deviceID: opened.deviceID,
            sessionID: opened.sessionID,
            generation: opened.generation,
            trafficID: opened.trafficID,
            events: pair.stream,
            close: { try await lifecycle.close() }
        )
    }

    private nonisolated static func bridgeNetworkEvents(
        streamID: String,
        upstreamEvents: AsyncThrowingStream<NetworkEventStreamEvent, any Error>,
        continuation: AsyncThrowingStream<DesktopNetworkStreamEvent, any Error>.Continuation
    ) async {
        var sawTerminal = false
        do {
            for try await upstream in upstreamEvents {
                try Task.checkCancellation()
                let mapped: DesktopNetworkStreamEvent = switch upstream {
                case let .event(sequence, event):
                    .event(sequence: sequence, event: try mapNetworkEvent(event))
                case let .dropped(sequence, count):
                    .dropped(sequence: sequence, count: count)
                case let .closed(sequence, reason):
                    .closed(sequence: sequence, reason: mapNetworkCloseReason(reason))
                }
                switch continuation.yield(mapped) {
                case .enqueued:
                    break
                case .dropped:
                    throw DesktopNetworkServiceError.localBufferOverflow
                case .terminated:
                    throw CancellationError()
                @unknown default:
                    throw DesktopNetworkServiceError.unknownContinuationState
                }
                if case .closed = mapped {
                    sawTerminal = true
                    continuation.finish()
                    return
                }
            }
            guard sawTerminal else {
                throw DesktopNetworkServiceError.streamEndedWithoutTerminalEvent
            }
        } catch is CancellationError {
            DesktopLog.tools.debug("Network event bridge cancelled stream=\(streamID, privacy: .id)")
            continuation.finish()
        } catch {
            DesktopLog.tools.debug(
                "Network event bridge failed stream=\(streamID, privacy: .id) error=\(error: error)"
            )
            continuation.finish(throwing: error)
        }
    }

    private static func unavailableNetworkCapability(code: String) -> DesktopNetworkCapability {
        let unavailable = DesktopToolOperationAvailability(
            status: .unavailable,
            diagnostic: DesktopToolDiagnostic(code: code, message: code)
        )
        return DesktopNetworkCapability(configure: unavailable, probe: unavailable, clear: unavailable)
    }

    private static func networkOperation(
        _ operationID: String,
        in capability: ToolCapabilityAvailability
    ) -> DesktopToolOperationAvailability {
        guard let operation = capability.operations.first(where: { $0.operationID == operationID }) else {
            return DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "network_\(operationID)_missing",
                    message: "The selected provider did not report the required Network operation."
                )
            )
        }
        let status: DesktopToolOperationStatus = switch operation.status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        }
        let diagnostic = operation.diagnostic ?? capability.diagnostic
        return DesktopToolOperationAvailability(
            status: status,
            diagnostic: diagnostic.map {
                DesktopToolDiagnostic(code: $0.code, message: $0.message)
            }
        )
    }

    private static func mapNetworkBody(_ body: NetworkBodySummary) -> DesktopNetworkBodySummary {
        DesktopNetworkBodySummary(
            byteCount: body.byteCount,
            capturedByteCount: body.capturedByteCount,
            truncated: body.truncated,
            contentType: body.contentType,
            reference: body.reference.map {
                DesktopNetworkBodyReference(
                    sha256: $0.sha256,
                    byteCount: $0.byteCount,
                    capturedCount: $0.capturedCount,
                    mediaType: $0.mediaType,
                    charset: $0.charset,
                    contentEncoding: $0.contentEncoding,
                    filename: $0.filename,
                    truncated: $0.truncated
                )
            }
        )
    }

    private static func mapNetworkTiming(_ timing: NetworkTiming) -> DesktopNetworkTiming {
        DesktopNetworkTiming(
            totalMilliseconds: timing.totalMilliseconds,
            phases: timing.phases.map { phase in
                let kind: DesktopNetworkTimingPhaseKind = switch phase.kind {
                case .upload: .upload
                case .wait: .wait
                case .download: .download
                }
                return DesktopNetworkTimingPhase(
                    kind: kind,
                    startMilliseconds: phase.startMilliseconds,
                    durationMilliseconds: phase.durationMilliseconds
                )
            }
        )
    }

    private static func mapNetworkFailureStage(
        _ value: NetworkFailureStage
    ) -> DesktopNetworkFailureStage {
        switch value {
        case .request: .request
        case .response: .response
        case .connect: .connect
        case .tls: .tls
        case .proxy: .proxy
        case .unknown: .unknown
        }
    }

    private static func mapNetworkFailureKind(
        _ value: NetworkFailureKind
    ) -> DesktopNetworkFailureKind {
        switch value {
        case .dns: .dns
        case .connection: .connection
        case .tls: .tls
        case .timeout: .timeout
        case .cancelled: .cancelled
        case .proxy: .proxy
        case .unknown: .unknown
        }
    }

    private static func mapNetworkCloseReason(
        _ value: NetworkEventStreamCloseReason
    ) -> DesktopNetworkStreamCloseReason {
        switch value {
        case .clientRequest: .clientRequest
        case .disconnected: .disconnected
        case .cancelled: .cancelled
        case .trafficStopped: .trafficStopped
        case .daemonShutdown: .daemonShutdown
        case .invalidated: .invalidated
        }
    }
}

private actor DesktopNetworkEventLifecycle {
    private let streamID: String
    private let continuation: AsyncThrowingStream<DesktopNetworkStreamEvent, any Error>.Continuation
    private let upstreamClose: @Sendable () async throws -> Void
    private var bridgeTask: Task<Void, Never>?
    private var closeTask: Task<Void, any Error>?

    init(
        streamID: String,
        continuation: AsyncThrowingStream<DesktopNetworkStreamEvent, any Error>.Continuation,
        upstreamClose: @escaping @Sendable () async throws -> Void
    ) {
        self.streamID = streamID
        self.continuation = continuation
        self.upstreamClose = upstreamClose
    }

    func start(operation: @escaping @Sendable () async -> Void) {
        guard bridgeTask == nil, closeTask == nil else { return }
        bridgeTask = Task(operation: operation)
    }

    func close() async throws {
        if let closeTask {
            try await closeTask.value
            return
        }

        let streamID = self.streamID
        let continuation = self.continuation
        let bridgeTask = self.bridgeTask
        let upstreamClose = self.upstreamClose
        let task = Task<Void, any Error> {
            bridgeTask?.cancel()
            continuation.finish()
            do {
                try await upstreamClose()
            } catch {
                DesktopLog.tools.debug(
                    "Network upstream close failed stream=\(streamID, privacy: .id) error=\(error: error)"
                )
                await bridgeTask?.value
                throw error
            }
            await bridgeTask?.value
        }
        closeTask = task
        try await task.value
    }
}

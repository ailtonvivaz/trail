import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP protocol conformance")
struct TrailMCPProtocolConformanceTests {
    @Test("negotiates the official protocol and lists exactly the current catalog")
    func initializationAndCatalog() async throws {
        let fake = makeConformanceClient()

        try await withConnectedClient(fake: fake) { initialized, client in
            #expect(initialized.protocolVersion == Version.latest)
            #expect(initialized.serverInfo.name == "trail")
            #expect(initialized.capabilities.tools?.listChanged == true)
            #expect(initialized.capabilities.resources == .init(subscribe: false, listChanged: false))
            #expect(initialized.capabilities.prompts == nil)
            #expect(initialized.capabilities.logging == nil)
            #expect(initialized.capabilities.completions == nil)

            // One tools/list: each costs seconds in a debug build. Determinism across calls is
            // proved on the catalog itself (TrailMCPServerTests.listsFinalCatalog).
            let first = try await client.listTools()
            let expected = [
                "list_devices",
                "start_device",
                "stop_device",
                "get_device_model",
                "list_sessions",
                "probe_session",
                "get_screen",
                "take_screenshot",
                "snapshot",
                "tap",
                "double_tap",
                "long_press",
                "swipe",
                "drag",
                "pinch",
                "type_text",
                "fill",
                "clear_text",
                "press_key",
                "press_button",
                "go_home",
                "go_back",
                "open_app_switcher",
                "shake",
                "wait_for_screen_change",
                "wait_for_settled",
                "wait_for_element",
                "run_batch",
                "get_batch",
                "assert_element",
                "probe_stream",
                "get_fold",
                "set_fold",
                "rotate_device",
                "get_rotation_lock",
                "set_rotation_lock",
                "scroll",
                "get_command_link",
                "set_command_link",
                "show_device",
                "get_device_frame",
                "repair_device_frame",
                "connect_device",
                "disconnect_device",
                "restart_adb_server",
                "forget_device",
                "delete_device",
                "use_device",
                "release_device",
                "take_over_device",
                "get_device_control",
                "release_device_control",
                "get_device_preferences",
                "set_device_preferences",
                "list_captures",
                "get_capture",
                "capture_screen",
                "transfer_capture",
                "delete_capture",
                "list_crashes",
                "get_crash",
                "list_apps",
                "get_app",
                "launch_app",
                "terminate_app",
                "install_app",
                "open_url",
                "select_app",
                "erase_app",
                "export_app",
                "get_daemon_status",
                "get_remote_access",
                "enable_remote_access",
                "pair_remote_client",
                "disable_remote_access",
                "remove_remote_client",
                "get_network_sharing",
                "set_network_sharing",
                "invite_network_sharing_device",
                "disable_network_sharing",
                "run_doctor",
                "export_diagnostics",
                "get_quit_settings",
                "set_quit_settings",
                "get_capture_settings",
                "set_capture_settings",
                "get_platform_setup",
                "start_platform_setup",
                "cancel_platform_setup",
                "list_capabilities",
                "list_toolsets",
                "set_toolsets",
                "get_logs",
                "export_logs",
                "sample_performance",
                "get_app_data",
                "list_deep_links",
                "save_deep_link",
                "delete_deep_link",
                "get_accessibility_tree",
                "get_accessibility_settings",
                "set_accessibility_settings",
                "restart_accessibility_service",
                "get_location",
                "set_location",
                "save_location_place",
                "delete_location_place",
                "control_location_trip",
                "list_permissions",
                "set_permission",
                "reset_permissions",
                "get_simulator_services",
                "set_simulator_services",
                "restore_simulator_services",
                "get_biometrics",
                "set_biometric_enrollment",
                "respond_biometric_prompt",
                "get_screen_reader",
                "set_screen_reader",
                "perform_screen_reader_action",
                "get_clipboard",
                "set_clipboard",
                "get_scenario",
                "run_scenario",
                "cancel_scenario",
                "get_regional_settings",
                "set_regional_settings",
                "get_network_proxy",
                "set_network_proxy",
                "get_network_traffic",
                "set_network_traffic",
                "list_network_flows",
                "get_network_condition",
                "set_network_condition",
                "export_network_flows",
                "get_react_native",
                "connect_react_native",
                "get_camera",
                "set_camera_source",
                "reset_camera_runtime",
                "confirm_camera_active",
                "get_microphone",
                "set_microphone",
                "get_sound_output",
                "set_sound_output",
                "list_microphone_presets",
                "save_microphone_preset",
                "delete_microphone_preset",
                "wait_for_state_change",
            ]

            #expect(first.tools.map(\.name) == expected)
            #expect(first.nextCursor == nil)
            #expect(Set(first.tools.map(\.name)).count == expected.count)
            #expect(await fake.invocations.isEmpty)
        }
    }

    @Test("calls a TrailTools read and mutation through official MCP request framing")
    func callsTrailToolsReadAndMutation() async throws {
        let fake = makeConformanceClient()
        let latitude = -23.55052
        let longitude = -46.633308

        try await withConnectedClient(fake: fake) { _, client in
            let capabilities = try await call(
                client,
                name: "list_capabilities",
                arguments: [:]
            )
            let location = try await call(
                client,
                name: "set_location",
                arguments: [
                    "operation": "set",
                    "latitude": .double(latitude),
                    "longitude": .double(longitude),
                ]
            )

            #expect(capabilities.isError == false)
            #expect(
                capabilities.structuredContent?.objectValue?["providerId"] == "provider-conformance"
            )
            #expect(location.isError == false)
            #expect(location.structuredContent?.objectValue?["mutation"] == "set")
            #expect(
                location.structuredContent?.objectValue?["coordinates"]?
                    .objectValue?["latitude"] == .double(latitude)
            )
            #expect(
                await fake.invocations == [
                    .toolCapabilities(deviceID: "@started"),
                    .setLocation(
                        deviceID: "@started",
                        latitude: latitude,
                        longitude: longitude,
                        place: nil
                    ),
                ])
        }
    }

    @Test("maps capability unavailable safely without fallback or a second invocation")
    func capabilityUnavailableDoesNotFallback() async throws {
        let secret = "synthetic-secret-endpoint"
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.toolCapabilities = { _ in
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "Provider at /private/\(secret) is unavailable.",
                retryable: false,
                correlationID: "correlation-unavailable",
                details: [.init(key: "endpoint", value: secret)]
            )
        }
        let fake = FakeTrailMCPClient(handlers: handlers)

        try await withConnectedClient(fake: fake) { _, client in
            let result = try await call(
                client,
                name: "list_capabilities",
                arguments: [:]
            )

            #expect(result.isError == true)
            #expect(result.structuredContent == nil)
            #expect(result.textContent.contains(#""code":"capability_unavailable""#))
            #expect(!result.textContent.contains("correlation-unavailable"))
            #expect(!result.textContent.contains(secret))
            #expect(
                await fake.invocations == [
                    .toolCapabilities(deviceID: "@started")
                ])
        }
    }

    @Test("calls every Runtime group through official MCP request framing")
    func callsEveryRuntimeGroup() async throws {
        let fake = makeConformanceClient()

        try await withConnectedClient(fake: fake) { _, client in
            let session = try await call(
                client,
                name: "probe_session",
                arguments: [:]
            )
            let screenshot = try await call(
                client,
                name: "take_screenshot",
                arguments: ["resolution": "native"]
            )
            let input = try await call(
                client,
                name: "go_home",
                arguments: ["actionId": .string(conformanceActionID)]
            )
            let synchronization = try await call(
                client,
                name: "wait_for_settled",
                arguments: conformanceWaitArguments
            )
            let stream = try await call(
                client,
                name: "probe_stream",
                arguments: [:]
            )

            #expect(session.isError == false)
            #expect(session.structuredContent?.objectValue?["released"] == true)
            #expect(screenshot.isError == false)
            #expect(
                screenshot.content.contains { content in
                    if case .image(_, "image/png", _, _) = content { return true }
                    return false
                })
            #expect(input.structuredContent?.objectValue?["outcome"] == "performed")
            #expect(synchronization.structuredContent?.objectValue?["terminal"] == "settled")
            #expect(stream.structuredContent?.objectValue?["streamId"] == "stream-conformance")
        }
    }

    @Test("transports ElementQuery and ApplicationTarget without local discovery")
    func transportsSemanticInputIntent() async throws {
        let fake = makeConformanceClient()
        let selector = "deadbeef"
        let query = try ElementQuery(value: "Continue")
        let application = try ApplicationTarget(identifier: conformanceApplicationID)

        try await withConnectedClient(fake: fake) { _, client in
            let result = try await call(
                client,
                name: "tap",
                arguments: [
                    "deviceId": .string(selector),
                    "application": .object([
                        "kind": "identifier",
                        "identifier": .string(conformanceApplicationID),
                    ]),
                    "query": .object(["value": "Continue"]),
                ]
            )

            #expect(result.isError == false)
            #expect(
                await fake.invocations == [
                    .performInput(
                        deviceID: selector,
                        action: .element(.tap(application: application, query: query)),
                        actionID: nil,
                        completion: .dispatch
                    )
                ])
        }
    }

    @Test("maps unknown tools to protocol errors and invalid arguments to tool errors")
    func invalidCalls() async throws {
        let fake = makeConformanceClient()

        try await withConnectedClient(fake: fake) { _, client in
            do {
                _ = try await call(client, name: "trail_private_tool", arguments: [:])
                Issue.record("Unknown tool unexpectedly returned a CallTool result.")
            } catch let error as MCPError {
                #expect(error.code == -32_602)
                #expect(error.localizedDescription.contains("Unknown tool"))
            }
            let invalid = try await call(
                client,
                name: "list_devices",
                arguments: ["token": "must-not-pass"]
            )

            #expect(invalid.isError == true)
            #expect(invalid.structuredContent == nil)
            #expect(invalid.textContent.contains(#""code":"invalid_argument""#))
            #expect(await fake.invocations.isEmpty)
        }
    }

    @Test("rejects calls above the configured concurrency limit", .timeLimit(.minutes(1)))
    func concurrencyLimit() async throws {
        let gate = CancellationProbe()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.devices = {
            _ = try await gate.suspendUntilCancelled()
            return conformanceDeviceList()
        }
        let fake = FakeTrailMCPClient(handlers: handlers)

        try await withConnectedClient(fake: fake, maximumConcurrentToolCalls: 1) { _, client in
            let first: RequestContext<CallTool.Result> = try await client.send(
                CallTool.request(.init(name: "list_devices", arguments: [:]))
            )
            await gate.waitUntilStarted()

            let second: RequestContext<CallTool.Result> = try await client.send(
                CallTool.request(.init(name: "list_devices", arguments: [:]))
            )
            do {
                _ = try await second.value
                Issue.record("A call above the concurrency limit unexpectedly executed.")
            } catch let error as MCPError {
                #expect(error.code == TrailMCPServer.concurrencyLimitErrorCode)
            }

            try await client.cancelRequest(first.requestID, reason: "concurrency-limit-test")
            await #expect(throws: CancellationError.self) {
                _ = try await first.value
            }
        }
    }

    @Test("dispatches independent calls concurrently", .timeLimit(.minutes(1)))
    func concurrentCalls() async throws {
        let gate = TwoCallGate()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.devices = {
            await gate.enterAndWait()
            return conformanceDeviceList()
        }
        let fake = FakeTrailMCPClient(handlers: handlers)

        try await withConnectedClient(fake: fake) { _, client in
            let first: RequestContext<CallTool.Result> = try await client.send(
                CallTool.request(.init(name: "list_devices", arguments: [:]))
            )
            let second: RequestContext<CallTool.Result> = try await client.send(
                CallTool.request(.init(name: "list_devices", arguments: [:]))
            )

            await gate.waitUntilBothEntered()
            await gate.release()

            async let firstResult = first.value
            async let secondResult = second.value
            let results = try await [firstResult, secondResult]

            #expect(results.allSatisfy { $0.isError == false })
            #expect(await gate.maximumConcurrentCalls == 2)
        }
    }

    @Test("a call with a progress token gets progress until it answers", .timeLimit(.minutes(1)))
    func progress() async throws {
        let received = ProgressRecorder()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.devices = { conformanceDeviceList() }
        handlers.waitForSynchronization = { _, _, _, _, _ in
            await received.waitForCount(3)
            throw TrailClientError(code: .timeout, message: "The screen did not settle.")
        }
        let fake = FakeTrailMCPClient(handlers: handlers)

        try await withConnectedClient(fake: fake, progressHeartbeat: .milliseconds(20)) { _, client in
            await client.onNotification(ProgressNotification.self) { message in
                await received.append(message.params)
            }
            let context: RequestContext<CallTool.Result> = try await client.send(
                CallTool.request(.init(
                    name: "wait_for_settled",
                    arguments: conformanceWaitArguments,
                    meta: Metadata(progressToken: .string("wait-1"))
                ))
            )
            _ = try await context.value

            let updates = await received.updates
            #expect(updates.count >= 3)
            #expect(updates.allSatisfy { $0.progressToken == .string("wait-1") })
            #expect(updates.allSatisfy { $0.message?.isEmpty == false })
            let progress = updates.map(\.progress)
            #expect(zip(progress, progress.dropFirst()).allSatisfy { $0 < $1 })
        }
    }

    @Test("a call without a progress token gets no progress", .timeLimit(.minutes(1)))
    func noProgressWithoutToken() async throws {
        // Negative proof by marker: a second call WITH a token runs beside the tokenless one. Once the
        // marker has had its heartbeats the server has demonstrably been emitting progress while the
        // tokenless call was pending, so any update for the tokenless call would already be here.
        let received = ProgressRecorder()
        let gate = OneShotGate()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.devices = { conformanceDeviceList() }
        handlers.waitForSynchronization = { _, _, _, _, _ in
            await gate.wait()
            throw TrailClientError(code: .timeout, message: "The screen did not settle.")
        }
        let fake = FakeTrailMCPClient(handlers: handlers)

        try await withConnectedClient(fake: fake, progressHeartbeat: .milliseconds(20)) { _, client in
            await client.onNotification(ProgressNotification.self) { message in
                await received.append(message.params)
            }
            func request(token: ProgressToken?) -> CallTool.Parameters {
                .init(
                    name: "wait_for_settled",
                    arguments: conformanceWaitArguments,
                    meta: Metadata(progressToken: token)
                )
            }
            let tokenless: RequestContext<CallTool.Result> = try await client.send(
                CallTool.request(request(token: nil))
            )
            let marker: RequestContext<CallTool.Result> = try await client.send(
                CallTool.request(request(token: .string("marker")))
            )

            await received.waitForCount(3)
            await gate.open()
            _ = try await tokenless.value
            _ = try await marker.value

            let updates = await received.updates
            #expect(updates.allSatisfy { $0.progressToken == .string("marker") })
        }
    }

    @Test("propagates MCP cancellation to the pending Trail operation", .timeLimit(.minutes(1)))
    func cancellation() async throws {
        let probe = CancellationProbe()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.devices = { conformanceDeviceList() }
        handlers.waitForSynchronization = { _, _, _, _, _ in
            try await probe.suspendUntilCancelled()
        }
        let fake = FakeTrailMCPClient(handlers: handlers)

        try await withConnectedClient(fake: fake) { _, client in
            let request = CallTool.request(
                .init(
                    name: "wait_for_settled",
                    arguments: conformanceWaitArguments
                )
            )
            let context: RequestContext<CallTool.Result> = try await client.send(request)

            await probe.waitUntilStarted()
            try await client.cancelRequest(context.requestID, reason: "TrailMCP conformance")

            await #expect(throws: CancellationError.self) {
                _ = try await context.value
            }
            await probe.waitUntilCancellationObserved()
            #expect(await probe.didObserveCancellation)
        }
    }

    @Test(
        "suppresses a late response when TrailClient normalizes cancellation",
        .timeLimit(.minutes(1))
    )
    func normalizedClientCancellation() async throws {
        let probe = CancellationProbe()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.devices = { conformanceDeviceList() }
        handlers.waitForSynchronization = { _, _, _, _, _ in
            do {
                return try await probe.suspendUntilCancelled()
            } catch is CancellationError {
                throw TrailClientError(
                    code: .cancelled,
                    message: "The client operation was cancelled."
                )
            }
        }
        let fake = FakeTrailMCPClient(handlers: handlers)

        try await withConnectedClient(fake: fake) { _, client in
            let request = CallTool.request(
                .init(
                    name: "wait_for_settled",
                    arguments: conformanceWaitArguments
                )
            )
            let context: RequestContext<CallTool.Result> = try await client.send(request)

            await probe.waitUntilStarted()
            try await client.cancelRequest(context.requestID, reason: "TrailMCP conformance")

            await #expect(throws: CancellationError.self) {
                _ = try await context.value
            }
            await probe.waitUntilCancellationObserved()
            #expect(await probe.didObserveCancellation)
        }
    }

    @Test(
        "server shutdown cancels and drains an active tool handler",
        .timeLimit(.minutes(1))
    )
    func shutdownCancelsAndDrainsActiveHandler() async throws {
        let probe = ShutdownHandlerProbe()
        let definition = TrailMCPToolDefinition(
            tool: Tool(
                name: "trail_blocking_test",
                description: "Blocks until the test server shuts down.",
                inputSchema: TrailMCPSchema.rootObject()
            ),
            handler: { _ in
                try await probe.runUntilCancelled()
                return CallTool.Result()
            }
        )
        let transports = await InMemoryTransport.createConnectedPair()
        let server = TrailMCPServer(definitions: [definition], version: "conformance")
        let client = Client(name: "trail-mcp-conformance", version: "test", configuration: .strict)

        try await server.start(transport: transports.server)
        _ = try await client.connect(transport: transports.client)
        let _: RequestContext<CallTool.Result> = try await client.send(
            CallTool.request(.init(name: definition.tool.name, arguments: [:]))
        )
        await probe.waitUntilStarted()

        let stopTask = Task {
            await server.stop()
            await probe.recordStopReturned()
        }

        await probe.waitUntilCancellationObserved()
        await Task.yield()
        #expect(await probe.didStopReturn == false)

        await probe.releaseCancellationCleanup()
        await stopTask.value
        #expect(await probe.didFinishCancellationCleanup)
        #expect(await probe.didStopReturn)

        await server.stop()
        await client.disconnect()
    }

    @Test("disconnects cleanly after completed requests")
    func disconnect() async throws {
        let fake = makeConformanceClient()
        let transports = await InMemoryTransport.createConnectedPair()
        let server = TrailMCPServer(
            client: fake,
            environmentDeviceID: nil,
            version: "conformance"
        )
        let client = Client(name: "trail-mcp-conformance", version: "test", configuration: .strict)

        try await server.start(transport: transports.server)
        _ = try await client.connect(transport: transports.client)
        // A cheap completed request. The catalog is already checked in initializationAndCatalog.
        let listedResources = try await client.listResources()
        #expect(!listedResources.resources.isEmpty)
        await client.disconnect()
        await client.disconnect()
        await server.waitUntilCompleted()
        await server.stop()
    }

    private func withConnectedClient<Result: Sendable>(
        fake: FakeTrailMCPClient,
        maximumConcurrentToolCalls: Int = TrailMCPServer.defaultMaximumConcurrentToolCalls,
        progressHeartbeat: Duration = TrailMCPServer.defaultProgressHeartbeat,
        operation: (Initialize.Result, Client) async throws -> Result
    ) async throws -> Result {
        let transports = await InMemoryTransport.createConnectedPair()
        let server = TrailMCPServer(
            client: fake,
            environmentDeviceID: nil,
            version: "conformance",
            maximumConcurrentToolCalls: maximumConcurrentToolCalls,
            progressHeartbeat: progressHeartbeat
        )
        let client = Client(name: "trail-mcp-conformance", version: "test", configuration: .strict)

        try await server.start(transport: transports.server)
        do {
            let initialized = try await client.connect(transport: transports.client)
            let result = try await operation(initialized, client)
            await client.disconnect()
            await server.waitUntilCompleted()
            await server.stop()
            return result
        } catch {
            await client.disconnect()
            await server.waitUntilCompleted()
            await server.stop()
            throw error
        }
    }

    private func call(
        _ client: Client,
        name: String,
        arguments: [String: Value]
    ) async throws -> CallTool.Result {
        let context: RequestContext<CallTool.Result> = try await client.send(
            CallTool.request(.init(name: name, arguments: arguments))
        )
        return try await context.value
    }
}

private actor ShutdownHandlerProbe {
    private var started = false
    private var cancellationRequested = false
    private var cancellationObserved = false
    private var cancellationCleanupReleased = false
    private(set) var didFinishCancellationCleanup = false
    private(set) var didStopReturn = false
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var cancellationContinuation: CheckedContinuation<Void, Error>?
    private var cancellationObservedContinuation: CheckedContinuation<Void, Never>?
    private var cancellationCleanupContinuation: CheckedContinuation<Void, Never>?

    func runUntilCancelled() async throws {
        started = true
        startedContinuation?.resume()
        startedContinuation = nil

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, Error>) in
                    if cancellationRequested {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        cancellationContinuation = continuation
                    }
                }
            } onCancel: {
                Task {
                    await self.requestCancellation()
                }
            }
        } catch is CancellationError {
            cancellationObserved = true
            cancellationObservedContinuation?.resume()
            cancellationObservedContinuation = nil

            if !cancellationCleanupReleased {
                await withCheckedContinuation { continuation in
                    cancellationCleanupContinuation = continuation
                }
            }
            didFinishCancellationCleanup = true
            throw CancellationError()
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startedContinuation = continuation
        }
    }

    func waitUntilCancellationObserved() async {
        guard !cancellationObserved else { return }
        await withCheckedContinuation { continuation in
            cancellationObservedContinuation = continuation
        }
    }

    func releaseCancellationCleanup() {
        cancellationCleanupReleased = true
        cancellationCleanupContinuation?.resume()
        cancellationCleanupContinuation = nil
    }

    func recordStopReturned() {
        didStopReturn = true
    }

    private func requestCancellation() {
        cancellationRequested = true
        cancellationContinuation?.resume(throwing: CancellationError())
        cancellationContinuation = nil
    }
}

extension CallTool.Result {
    fileprivate var textContent: String {
        content.compactMap { content in
            if case .text(let text, _, _) = content { return text }
            return nil
        }.joined(separator: "\n")
    }
}

private actor TwoCallGate {
    private var currentCalls = 0
    private(set) var maximumConcurrentCalls = 0
    private var bothEnteredContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    func enterAndWait() async {
        currentCalls += 1
        maximumConcurrentCalls = max(maximumConcurrentCalls, currentCalls)
        if currentCalls == 2 {
            bothEnteredContinuation?.resume()
            bothEnteredContinuation = nil
        }
        if !isReleased {
            await withCheckedContinuation { continuation in
                releaseContinuations.append(continuation)
            }
        }
        currentCalls -= 1
    }

    func waitUntilBothEntered() async {
        guard currentCalls < 2 else { return }
        await withCheckedContinuation { continuation in
            bothEnteredContinuation = continuation
        }
    }

    func release() {
        isReleased = true
        let continuations = releaseContinuations
        releaseContinuations.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }
}

private actor CancellationProbe {
    private var started = false
    private var cancellationObserved = false
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var cancelledContinuation: CheckedContinuation<Void, Never>?

    var didObserveCancellation: Bool { cancellationObserved }

    func suspendUntilCancelled() async throws -> SynchronizationWaitResult {
        started = true
        startedContinuation?.resume()
        startedContinuation = nil
        do {
            try await Task.sleep(for: .seconds(5))
            throw FakeTrailMCPClientError.unimplemented
        } catch is CancellationError {
            cancellationObserved = true
            cancelledContinuation?.resume()
            cancelledContinuation = nil
            throw CancellationError()
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startedContinuation = continuation
        }
    }

    func waitUntilCancellationObserved() async {
        guard !cancellationObserved else { return }
        await withCheckedContinuation { continuation in
            cancelledContinuation = continuation
        }
    }
}

private actor ConformanceScreenStreamHandle: TrailMCPScreenStreamHandle {
    nonisolated let opened = ScreenStreamOpened(
        streamID: "stream-conformance",
        deviceID: conformanceDeviceID,
        sessionID: "session-conformance",
        generation: 1,
        reconnected: false
    )
    private(set) var closeCount = 0

    func close() async throws {
        closeCount += 1
    }
}

private let conformanceDeviceID = "ios:conformance"
private let conformanceApplicationID = "dev.trail.Conformance"
private let conformanceActionID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
private let conformanceMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "correlation-conformance"
)
private let conformanceGeometry = ScreenGeometry(
    viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
    pixelSize: .init(width: 1170, height: 2532),
    scale: 3,
    orientation: .portrait,
    devicePhysicalOrientation: .portrait
)
private let conformanceWaitArguments: [String: Value] = [
    "applicationId": .string(conformanceApplicationID),
    "signal": "semantic",
    "timeoutMilliseconds": 2_000,
    "pollIntervalMilliseconds": 50,
    "quietWindowMilliseconds": 200,
]

private func makeConformanceClient() -> FakeTrailMCPClient {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.devices = { conformanceDeviceList() }
    handlers.sessions = {
        SessionList(sessions: [conformanceSession()], metadata: conformanceMetadata)
    }
    handlers.probeSession = { _ in
        SessionProbeResult(
            session: conformanceSession(),
            released: true,
            roundTripMilliseconds: 1,
            metadata: conformanceMetadata
        )
    }
    handlers.screenInfo = { _ in conformanceScreenInfo() }
    handlers.captureScreenImage = { _ in conformanceScreenCapture() }
    handlers.capturePerceptionSnapshot = { _, _ in conformancePerceptionSnapshot() }
    handlers.performInput = { _, _, _, _ in conformanceActionReceipt() }
    handlers.waitForSynchronization = { _, _, policy, baseline, visualBaseline in
        conformanceWaitResult(
            policy: policy,
            baseline: baseline,
            visualBaseline: visualBaseline
        )
    }
    handlers.openScreenStreamProbe = { _ in ConformanceScreenStreamHandle() }
    handlers.toolCapabilities = { _ in conformanceToolCapabilityReport() }
    handlers.setLocation = { _, latitude, longitude, _ in
        try conformanceLocationResult(latitude: latitude, longitude: longitude)
    }
    return FakeTrailMCPClient(handlers: handlers)
}

private func conformanceToolCapabilityReport() -> ToolCapabilityReport {
    ToolCapabilityReport(
        providerID: "provider-conformance",
        deviceID: conformanceDeviceID,
        sessionID: "session-conformance",
        generation: 1,
        capabilities: [
            ToolCapabilityAvailability(
                capabilityID: .location,
                status: .ready,
                operations: [
                    ToolOperationAvailability(operationID: "clear", status: .ready),
                    ToolOperationAvailability(operationID: "set", status: .ready),
                ]
            )
        ],
        metadata: conformanceMetadata
    )
}

private func conformanceLocationResult(
    latitude: Double,
    longitude: Double
) throws -> LocationMutationResult {
    LocationMutationResult(
        deviceID: conformanceDeviceID,
        sessionID: "session-conformance",
        generation: 1,
        mutation: .set,
        coordinates: try LocationCoordinates(latitude: latitude, longitude: longitude),
        metadata: conformanceMetadata
    )
}

private func conformanceDeviceList() -> DeviceList {
    DeviceList(
        devices: [
            DeviceDescriptor(
                deviceID: conformanceDeviceID,
                reference: "11111111",
                platform: .ios,
                environment: .simulator,
                name: "Conformance iPhone",
                runtime: "iOS Test",
                observedState: .started,
                bootIdentity: "boot-conformance",
                sessionReadiness: .ready,
                diagnostic: nil,
                observedMonotonicNanoseconds: 1
            )
        ],
        diagnostics: [],
        metadata: conformanceMetadata
    )
}

private func conformanceSession() -> SessionSnapshot {
    SessionSnapshot(
        deviceID: conformanceDeviceID,
        sessionID: "session-conformance",
        daemonBootID: "daemon-conformance",
        generation: 1,
        bootIdentity: "boot-conformance",
        state: .ready,
        readiness: .ready,
        owners: [],
        claims: [],
        refcount: 0,
        health: .healthy,
        createdMonotonicNanoseconds: 1,
        idleSinceMonotonicNanoseconds: 2,
        lastFailure: nil,
        staleReleaseCount: 0
    )
}

private func conformanceScreenInfo() -> ScreenInfo {
    ScreenInfo(
        deviceID: conformanceDeviceID,
        geometry: conformanceGeometry,
        sessionID: "session-conformance",
        generation: 1,
        capturedAtMonotonicNanoseconds: 3,
        metadata: conformanceMetadata
    )
}

private func conformanceScreenCapture() -> ScreenCapture {
    ScreenCapture(
        deviceID: conformanceDeviceID,
        png: Data([0x89, 0x50, 0x4E, 0x47]),
        geometry: conformanceGeometry,
        sha256: String(repeating: "a", count: 64),
        sessionID: "session-conformance",
        generation: 1,
        capturedAtMonotonicNanoseconds: 3,
        metadata: conformanceMetadata
    )
}

private func conformancePerceptionSnapshot() -> PerceptionSnapshot {
    PerceptionSnapshot(
        snapshotID: "snapshot-conformance",
        projection: .agent,
        deviceID: conformanceDeviceID,
        applicationID: conformanceApplicationID,
        geometry: conformanceGeometry,
        quality: .complete,
        truncated: false,
        elements: [],
        sessionID: "session-conformance",
        generation: 1,
        mutationSequence: 1,
        capturedAtMonotonicNanoseconds: 3,
        semanticFingerprint: String(repeating: "b", count: 64),
        metadata: conformanceMetadata
    )
}

private func conformanceActionReceipt() -> ActionReceipt {
    ActionReceipt(
        actionID: conformanceActionID,
        deviceID: conformanceDeviceID,
        sessionID: "session-conformance",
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
            totalNanoseconds: 2
        ),
        metadata: conformanceMetadata
    )
}

private func conformanceWaitResult(
    policy: InputCompletionPolicy,
    baseline: ObservationReference?,
    visualBaseline: VisualObservationReference?
) -> SynchronizationWaitResult {
    SynchronizationWaitResult(
        synchronization: .init(
            mode: policy.mode,
            signal: policy.signal,
            terminal: .settled,
            changed: true,
            observationCount: 2,
            baseline: baseline,
            terminalSnapshot: nil,
            visualBaseline: visualBaseline,
            terminalVisualObservation: visualBaseline,
            timing: .init(
                firstChangeNanoseconds: 1,
                settleNanoseconds: 2,
                totalNanoseconds: 3
            ),
            failureCode: nil
        ),
        metadata: conformanceMetadata
    )
}

private actor OneShotGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor ProgressRecorder {
    private(set) var updates: [ProgressNotification.Parameters] = []
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func append(_ update: ProgressNotification.Parameters) {
        updates.append(update)
        let ready = waiters.filter { updates.count >= $0.0 }
        waiters.removeAll { updates.count >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
    }

    func waitForCount(_ count: Int) async {
        guard updates.count < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
}

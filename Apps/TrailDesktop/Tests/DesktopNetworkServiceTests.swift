import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Network service boundary")
struct DesktopNetworkServiceTests {
    @Test("Capability mapping preserves degraded configuration and independent operations")
    func mapsCapability() {
        let report = ToolCapabilityReport(
            providerID: "android-emulator-tools",
            deviceID: "android:pixel",
            sessionID: "session",
            generation: 2,
            capabilities: [
                ToolCapabilityAvailability(
                    capabilityID: .network,
                    status: .degraded,
                    operations: [
                        ToolOperationAvailability(
                            operationID: "configure",
                            status: .degraded,
                            diagnostic: SafeDiagnostic(
                                code: "android_network_ca_boot_scoped",
                                message: "The CA is boot scoped."
                            )
                        ),
                        ToolOperationAvailability(operationID: "probe", status: .ready),
                        ToolOperationAvailability(operationID: "clear", status: .ready),
                    ]
                ),
            ],
            metadata: metadata
        )

        let mapped = TrailDesktopService.mapNetworkCapability(
            report,
            expectedDeviceID: "android:pixel"
        )
        #expect(mapped.canStart)
        #expect(mapped.canStop)
        #expect(mapped.isDegraded)
        #expect(mapped.configure.diagnostic?.code == "android_network_ca_boot_scoped")
    }

    @Test("Debug inspection can start and stop without proxy operations")
    func debugInspection() {
        let report = ToolCapabilityReport(
            providerID: "android-device-tools",
            deviceID: "android-device:pixel",
            sessionID: "session",
            generation: 1,
            capabilities: [
                ToolCapabilityAvailability(
                    capabilityID: .network,
                    status: .ready,
                    operations: [ToolOperationAvailability(operationID: "inspect", status: .ready)]
                ),
            ],
            metadata: metadata
        )
        let capability = TrailDesktopService.mapNetworkCapability(report, expectedDeviceID: report.deviceID)
        #expect(capability.canStart && capability.canStop && capability.supportsDebugInspection)
        #expect(capability.configure.status == .unavailable)
    }

    @Test("Physical Android network capability carries its own explanation")
    func physicalUnsupportedCapabilityCannotStart() {
        let deviceID = "android-device:pixel"
        let diagnostic = SafeDiagnostic(code: "physical_unsupported", message: "Unavailable on physical Android.")
        let report = ToolCapabilityReport(
            providerID: "android-device-tools",
            deviceID: deviceID,
            sessionID: "session",
            generation: 1,
            capabilities: [
                ToolCapabilityAvailability(
                    capabilityID: .network,
                    status: .unavailable,
                    operations: ["configure", "probe", "clear"].map {
                        ToolOperationAvailability(operationID: $0, status: .unavailable, diagnostic: diagnostic)
                    }
                ),
            ],
            metadata: metadata
        )

        let mapped = TrailDesktopService.mapNetworkCapability(report, expectedDeviceID: deviceID)
        #expect(!mapped.canStart)
        #expect(mapped.configure.diagnostic?.code == "physical_unsupported")

        let error = NetworkController.capabilityUnavailableError(mapped, platform: .android)
        #expect(error.localizationKey == LocalizedStringResource("network.physical_unsupported.android"))
        #expect(error.technicalCode == "physical_unsupported")
        #expect(!error.retryable)

        let other = NetworkController.capabilityUnavailableError(mapped, platform: .iOS)
        #expect(other.localizationKey == LocalizedStringResource("error.capability_unavailable"))
    }

    @Test("Capability target mismatch fails closed")
    func capabilityTargetMismatch() {
        let mapped = TrailDesktopService.mapNetworkCapability(
            ToolCapabilityReport(
                providerID: "provider",
                deviceID: "other",
                sessionID: "session",
                generation: 1,
                capabilities: [],
                metadata: metadata
            ),
            expectedDeviceID: "ios:one"
        )

        #expect(!mapped.canStart)
        #expect(!mapped.canStop)
        #expect(mapped.configure.diagnostic?.code == "network_capability_target_mismatch")
    }

    @Test("Traffic state mapping validates device, application, and traffic identity")
    func validatesTrafficIdentity() throws {
        let source = NetworkTrafficState(
            deviceID: "ios:one",
            lifecycle: .intercepting,
            trafficID: "traffic-1",
            applicationID: "app.one",
            sessionID: "session",
            generation: 3,
            proxy: "127.0.0.1:1234",
            mechanism: "hooks",
            caInstalled: true,
            requiresRelaunch: true,
            verified: true,
            openConnectionCount: 2,
            reason: nil,
            metadata: metadata
        )

        let mapped = try TrailDesktopService.mapNetworkTrafficState(
            source,
            expectedDeviceID: "ios:one",
            expectedApplicationID: "app.one",
            expectedTrafficID: "traffic-1"
        )
        #expect(mapped.lifecycle == .intercepting)
        #expect(mapped.verified == true)
        #expect(mapped.openConnectionCount == 2)

        #expect(throws: DesktopNetworkServiceError.responseApplicationMismatch) {
            try TrailDesktopService.mapNetworkTrafficState(
                source,
                expectedDeviceID: "ios:one",
                expectedApplicationID: "app.two"
            )
        }
    }

    @Test("Event mapping retains bounded body and timing metadata")
    func mapsEvents() throws {
        let body = try NetworkBodySummary(
            byteCount: 512,
            capturedByteCount: 128,
            truncated: true,
            contentType: "application/json"
        )
        let request = try NetworkEvent.request(
            flowID: "flow",
            observedAt: "2026-08-04T10:00:00Z",
            method: "POST",
            url: "https://example.com/items",
            headers: ["Content-Type": ["application/json"]],
            body: body
        )
        let timing = try NetworkEvent.timing(
            flowID: "flow",
            observedAt: "2026-08-04T10:00:01Z",
            timing: NetworkTiming(
                totalMilliseconds: 21,
                phases: [try NetworkTimingPhase(
                    kind: .wait,
                    startMilliseconds: 1,
                    durationMilliseconds: 20
                )]
            )
        )

        guard case let .request(_, _, _, method, url, headers, mappedBody) =
            try TrailDesktopService.mapNetworkEvent(request)
        else {
            Issue.record("Expected a mapped request")
            return
        }
        #expect(method == "POST")
        #expect(url == "https://example.com/items")
        #expect(headers["content-type"] == ["application/json"])
        #expect(mappedBody?.capturedByteCount == 128)

        guard case let .timing(_, _, _, mappedTiming) =
            try TrailDesktopService.mapNetworkEvent(timing)
        else {
            Issue.record("Expected a mapped timing event")
            return
        }
        #expect(mappedTiming.totalMilliseconds == 21)
        #expect(mappedTiming.phases.first?.kind == .wait)
        #expect(mappedTiming.phases.first?.startMilliseconds == 1)
        #expect(mappedTiming.phases.first?.durationMilliseconds == 20)
    }

    @Test("Bridge maps terminal events and explicit close is idempotent")
    func bridgesAndClosesExactlyOnce() async throws {
        let upstream = AsyncThrowingStream<NetworkEventStreamEvent, any Error>.makeStream()
        let closeRecorder = NetworkCloseRecorder()
        let subscription = await TrailDesktopService.makeNetworkEventSubscription(
            opened: opened,
            events: upstream.stream,
            close: {
                upstream.continuation.finish()
                await closeRecorder.record()
            }
        )
        upstream.continuation.yield(.event(
            sequence: 2,
            networkEvent: try NetworkEvent.response(
                flowID: "flow",
                observedAt: "now",
                status: 204,
                headers: [:]
            )
        ))
        upstream.continuation.yield(.dropped(sequence: 3, count: 4))
        upstream.continuation.yield(.closed(sequence: 4, reason: .trafficStopped))
        upstream.continuation.finish()

        var events: [DesktopNetworkStreamEvent] = []
        for try await event in subscription.events { events.append(event) }
        #expect(events.count == 3)
        #expect(events[1] == .dropped(sequence: 3, count: 4))
        #expect(events[2] == .closed(sequence: 4, reason: .trafficStopped))

        async let first: Void = subscription.close()
        async let second: Void = subscription.close()
        try await first
        try await second
        #expect(await closeRecorder.count() == 1)
    }

    @Test("Upstream end without a closed event remains a typed failure")
    func missingTerminalFails() async throws {
        let upstream = AsyncThrowingStream<NetworkEventStreamEvent, any Error>.makeStream()
        let subscription = await TrailDesktopService.makeNetworkEventSubscription(
            opened: opened,
            events: upstream.stream,
            close: {}
        )
        upstream.continuation.finish()

        var failure: DesktopNetworkServiceError?
        do {
            for try await _ in subscription.events {}
        } catch let error as DesktopNetworkServiceError {
            failure = error
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(failure == .streamEndedWithoutTerminalEvent)
        try await subscription.close()
    }

    private var metadata: ResponseMetadata {
        ResponseMetadata(protocolVersion: .current, correlationID: "correlation")
    }

    private var opened: NetworkEventStreamOpened {
        NetworkEventStreamOpened(
            streamID: "network-stream",
            deviceID: "ios:one",
            sessionID: "session",
            generation: 4,
            trafficID: "traffic-1"
        )
    }
}

private actor NetworkCloseRecorder {
    private var value = 0

    func record() { value += 1 }
    func count() -> Int { value }
}

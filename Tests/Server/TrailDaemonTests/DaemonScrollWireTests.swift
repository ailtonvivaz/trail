import Foundation
import Testing
import TrailRuntime
import TrailAPITypes
@testable import TrailDaemon

@Suite("Daemon scroll wire (J3, protocol 1.61)")
struct DaemonScrollWireTests {
    @Test("a request with only the client identity takes the runtime defaults")
    func requestDefaults() throws {
        let request = try DaemonWireMapper.scrollRequest(wireRequest())

        #expect(request.applicationID == nil)
        #expect(request.until == nil)
        #expect(request.direction == .auto)
        #expect(request.within == nil)
        #expect(request.maxSwipes == TrailRuntime.ScrollRequest.defaultMaxSwipes)
        #expect(request.timeoutMilliseconds == TrailRuntime.ScrollRequest.defaultTimeoutMilliseconds)
    }

    @Test("until, within, direction and the limits reach the runtime request")
    func requestMapping() throws {
        let request = try DaemonWireMapper.scrollRequest(wireRequest(
            applicationID: "app.example",
            until: .init(query: .init(value: "Pagar", role: .button), until: .hasText, text: "Pagar R$ 10"),
            direction: .up,
            within: .init(accessibilityIdentifier: "list"),
            maxSwipes: 4,
            timeoutMs: 2_500
        ))

        #expect(request.applicationID == "app.example")
        #expect(request.until?.until == .hasText)
        #expect(request.until?.text == "Pagar R$ 10")
        #expect(request.until?.query.value == "Pagar")
        #expect(request.until?.query.role == .button)
        #expect(request.direction == .up)
        #expect(request.within?.accessibilityIdentifier == "list")
        #expect(request.maxSwipes == 4)
        #expect(request.timeoutMilliseconds == 2_500)
    }

    @Test("a scroll never waits for an element to disappear")
    func refusesDisappears() {
        #expect(throws: TrailError.self) {
            _ = try DaemonWireMapper.scrollRequest(wireRequest(
                until: .init(query: .init(value: "Loading"), until: .disappears)
            ))
        }
    }

    @Test("the response carries the outcome and the target as last seen")
    func responseMapping() throws {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "scroll-wire")
        let result = TrailRuntime.ScrollResult(
            applicationID: "app.example",
            outcome: TrailRuntime.ScrollOutcome(
                swipes: 3,
                direction: .down,
                containerID: "node-7",
                reachedEnd: true
            ),
            element: TrailRuntime.ElementWaitOutcome(
                until: .actionable,
                satisfied: false,
                state: .offscreen,
                matchedBy: .exact,
                candidateCount: 1,
                element: nil
            ),
            terminalSnapshot: nil
        )

        let response = try DaemonWireMapper.scrollResponse(
            result,
            deviceID: deviceID,
            correlationID: "corr-scroll",
            protocolVersion: .current
        )

        #expect(response.deviceId == deviceID.rawValue)
        #expect(response.applicationId == "app.example")
        #expect(response.scroll.swipes == 3)
        #expect(response.scroll.direction == .down)
        #expect(response.scroll.containerId == "node-7")
        #expect(response.scroll.reachedEnd)
        #expect(response.element?.state == .offscreen)
        #expect(response.element?.satisfied == false)
        #expect(response.terminalSnapshot == nil)
        #expect(response.metadata.correlationId == "corr-scroll")
    }

    @Test("scroll failures keep swipes, direction and the container; unknown keys stay home")
    func errorDetailsAllowlist() {
        let details = DaemonWireMapper.safeErrorDetails(TrailError(
            code: .targetNotFound,
            message: "The list ended.",
            details: [
                .init(key: "swipes", value: "6"),
                .init(key: "direction", value: "down"),
                .init(key: "containerId", value: "node-9"),
                .init(key: "reason", value: "end_of_list"),
                .init(key: "internalPath", value: "/Users/someone/secret"),
            ]
        ))

        #expect(details.map(\.key) == ["swipes", "direction", "containerId", "reason"])
    }

    @Test("the scroll error code crosses the wire")
    func errorCode() {
        #expect(DaemonWireMapper.errorCode(.scrollContainerNotFound).rawValue == "scroll_container_not_found")
    }
}

private func wireRequest(
    deviceID: String = "ios-simulator:scroll-wire",
    applicationID: String? = nil,
    until: Components.Schemas.ElementWaitCondition? = nil,
    direction: Components.Schemas.ScrollDirection? = nil,
    within: Components.Schemas.ElementQuery? = nil,
    maxSwipes: Int? = nil,
    timeoutMs: Int? = nil
) -> Components.Schemas.ScrollRequest {
    .init(
        deviceId: deviceID,
        clientKind: .test,
        clientInstanceId: "daemon-scroll-tests",
        applicationId: applicationID,
        until: until,
        direction: direction,
        within: within,
        maxSwipes: maxSwipes,
        timeoutMs: timeoutMs
    )
}

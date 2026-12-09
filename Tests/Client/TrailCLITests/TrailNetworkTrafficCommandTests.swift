import Foundation
import Synchronization
import Testing
@testable import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI Network traffic")
struct TrailNetworkTrafficCommandTests {
    @Test("start gives --device precedence and forwards app and traffic")
    func startExplicitDevice() async throws {
        let backend = NetworkTrafficCommandBackend(devices: trafficDevices(
            "ios:explicit",
            "ios:environment"
        ))

        try await TrailCommand.execute(
            arguments: [
                "network", "traffic", "start",
                "--device", "ios:explicit",
                "--app", "com.example.Sample",
                "--traffic", "traffic-explicit",
            ],
            environment: backend.environment(variables: ["TRAIL_DEVICE": "ios:environment"])
        )

        #expect(backend.calls == [
            "start:ios:explicit:com.example.Sample:traffic-explicit",
        ])
        #expect(backend.standardOutput.contains("traffic-explicit is intercepting"))
    }

    @Test("start --relaunch asks for the relaunch with the start")
    func startRelaunch() async throws {
        let backend = NetworkTrafficCommandBackend(devices: trafficDevices("ios:explicit"))

        try await TrailCommand.execute(
            arguments: [
                "network", "traffic", "start",
                "--device", "ios:explicit",
                "--app", "com.example.Sample",
                "--relaunch",
            ],
            environment: backend.environment(variables: [:])
        )

        #expect(backend.calls == ["start:ios:explicit:com.example.Sample:generated:relaunch"])
    }

    @Test("status uses TRAIL_DEVICE and emits a camelCase JSON state")
    func statusEnvironmentDeviceJSON() async throws {
        let backend = NetworkTrafficCommandBackend(devices: trafficDevices(
            "ios:environment",
            "ios:other"
        ))

        try await TrailCommand.execute(
            arguments: ["network", "traffic", "status", "--json"],
            environment: backend.environment(variables: ["TRAIL_DEVICE": "ios:environment"])
        )

        #expect(backend.calls == ["status:ios:environment"])
        let envelope = try trafficJSONObject(backend.standardOutput)
        #expect(envelope["command"] as? String == "network.traffic.status")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["deviceId"] as? String == "ios:environment")
        #expect(data["trafficId"] as? String == "traffic-cli")
        #expect(data["applicationId"] as? String == "com.example.Sample")
        #expect(data["openConnectionCount"] as? Int == 2)
    }

    @Test("stop forwards the daemon-resolved started selector")
    func stopSoleDevice() async throws {
        let backend = NetworkTrafficCommandBackend(devices: trafficDevices("ios:sole"))

        try await TrailCommand.execute(
            arguments: ["network", "traffic", "stop"],
            environment: backend.environment()
        )

        #expect(backend.calls == ["stop:@started"])
        #expect(backend.standardOutput == "Network traffic is off for @started.\n")
        #expect(backend.standardError.isEmpty)
    }
}

private final class NetworkTrafficCommandBackend: Sendable {
    private struct State: Sendable {
        var calls: [String] = []
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())
    private let devicesValue: DeviceList

    init(devices: DeviceList) {
        devicesValue = devices
    }

    var calls: [String] { state.withLock { $0.calls } }
    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func environment(variables: [String: String] = [:]) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: variables,
            daemonStatus: { .stopped },
            ensureDaemon: { throw trafficUnexpectedOperation() },
            shutdownDaemon: { throw trafficUnexpectedOperation() },
            devices: {
                self.state.withLock { $0.calls.append("devices") }
                return self.devicesValue
            },
            sessions: { throw trafficUnexpectedOperation() },
            probeSession: { _ in throw trafficUnexpectedOperation() },
            startNetworkTraffic: { deviceID, applicationID, trafficID, relaunch in
                self.state.withLock {
                    $0.calls.append(
                        "start:\(deviceID):\(applicationID):\(trafficID ?? "generated")"
                            + (relaunch ? ":relaunch" : "")
                    )
                }
                return trafficState(
                    deviceID: deviceID,
                    lifecycle: .intercepting,
                    trafficID: trafficID ?? "generated-traffic"
                )
            },
            networkTrafficState: { deviceID in
                self.state.withLock { $0.calls.append("status:\(deviceID)") }
                return trafficState(deviceID: deviceID, lifecycle: .intercepting)
            },
            stopNetworkTraffic: { deviceID in
                self.state.withLock { $0.calls.append("stop:\(deviceID)") }
                return trafficState(deviceID: deviceID, lifecycle: .off)
            },
            openSessionHold: { _ in throw trafficUnexpectedOperation() },
            waitForInterrupt: {},
            writeStandardOutput: { value in
                self.state.withLock { $0.standardOutput += value }
            },
            writeStandardError: { value in
                self.state.withLock { $0.standardError += value }
            }
        )
    }
}

private func trafficState(
    deviceID: String,
    lifecycle: NetworkTrafficLifecycle,
    trafficID: String = "traffic-cli"
) -> NetworkTrafficState {
    NetworkTrafficState(
        deviceID: deviceID,
        lifecycle: lifecycle,
        trafficID: lifecycle == .off ? nil : trafficID,
        applicationID: lifecycle == .off ? nil : "com.example.Sample",
        sessionID: lifecycle == .off ? nil : "session-cli",
        generation: lifecycle == .off ? nil : 2,
        proxy: lifecycle == .off ? nil : "127.0.0.1:19421",
        mechanism: lifecycle == .off ? nil : "trail-hooks",
        caInstalled: lifecycle == .off ? nil : true,
        requiresRelaunch: lifecycle == .off ? nil : false,
        verified: lifecycle == .off ? nil : true,
        openConnectionCount: lifecycle == .off ? 0 : 2,
        metadata: .init(
            protocolVersion: .current,
            correlationID: "corr-traffic-cli"
        )
    )
}

private func trafficDevices(_ identifiers: String...) -> DeviceList {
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
        metadata: .init(protocolVersion: .current, correlationID: "corr-devices")
    )
}

private func trafficJSONObject(_ value: String) throws -> [String: Any] {
    let data = try #require(value.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func trafficUnexpectedOperation() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected Network traffic CLI operation.")
}

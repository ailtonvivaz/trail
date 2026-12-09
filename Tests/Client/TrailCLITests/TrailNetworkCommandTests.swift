import Foundation
import Synchronization
import Testing
@testable import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI Network")
struct TrailNetworkCommandTests {
    @Test("configure gives --device precedence and emits the human result")
    func configureExplicitDeviceAndHumanOutput() async throws {
        let traffic = NetworkCommandTraffic()
        let backend = NetworkCommandBackend(devices: networkDevices(
            ("ios:explicit", .started),
            ("ios:environment", .started)
        ))

        try await TrailCommand.execute(
            arguments: [
                "network", "configure",
                "--device", "ios:explicit",
                "--host", "10.0.2.2",
                "--port", "8888",
                "--ca-cert", "/tmp/trail-ca.pem",
                "--traffic", "traffic-01",
                "--app", "com.example.Sample",
            ],
            environment: backend.environment(
                variables: ["TRAIL_DEVICE": "ios:environment"],
                traffic: traffic
            )
        )

        #expect(backend.calls == ["configure:ios:explicit"])
        let request = try #require(backend.configureRequest)
        #expect(request.deviceID == "ios:explicit")
        #expect(request.configuration.host == "10.0.2.2")
        #expect(request.configuration.port == 8_888)
        #expect(request.configuration.caCertificatePath == "/tmp/trail-ca.pem")
        #expect(request.configuration.trafficID == "traffic-01")
        #expect(request.configuration.applicationID == "com.example.Sample")
        #expect(traffic.standardOutput == "Network proxy 10.0.2.2:8888 configured via trail-hooks. "
            + "Relaunch the application to activate it.\n")
        #expect(traffic.standardError.isEmpty)
    }

    @Test("clear uses TRAIL_DEVICE and emits the stable JSON envelope")
    func clearEnvironmentDeviceAndJSONOutput() async throws {
        let traffic = NetworkCommandTraffic()
        let backend = NetworkCommandBackend(devices: networkDevices(
            ("ios:environment", .started),
            ("ios:other", .started)
        ))

        try await TrailCommand.execute(
            arguments: ["network", "clear", "--json"],
            environment: backend.environment(
                variables: ["TRAIL_DEVICE": "ios:environment"],
                traffic: traffic
            )
        )

        #expect(backend.calls == ["clear:ios:environment"])
        let envelope = try decodeNetworkObject(traffic.standardOutput)
        #expect(envelope["schemaVersion"] as? Int == 1)
        #expect(envelope["command"] as? String == "network.clear")
        #expect(envelope["status"] as? String == "success")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["deviceId"] as? String == "ios:environment")
        #expect(data["sessionId"] as? String == "session-network")
        #expect(data["generation"] as? Int == 2)
        #expect(data["cleared"] as? Bool == true)
        #expect(traffic.standardError.isEmpty)
    }

    @Test("probe forwards the daemon-resolved started selector and explains an inactive hook")
    func probeSoleStartedDeviceAndHumanOutput() async throws {
        let traffic = NetworkCommandTraffic()
        let backend = NetworkCommandBackend(
            devices: networkDevices(
                ("ios:stopped", .stopped),
                ("ios:sole", .started)
            ),
            probeVerified: false,
            probeReason: "hook handshake missing"
        )

        try await TrailCommand.execute(
            arguments: [
                "network", "probe",
                "--traffic", "traffic-01",
                "--app", "com.example.Sample",
            ],
            environment: backend.environment(traffic: traffic)
        )

        #expect(backend.calls == ["probe:@started"])
        let request = try #require(backend.probeRequest)
        #expect(request.deviceID == "@started")
        #expect(request.trafficID == "traffic-01")
        #expect(request.applicationID == "com.example.Sample")
        #expect(traffic.standardOutput == "Network hooks are inactive for @started "
            + "(hook handshake missing).\n")
        #expect(traffic.standardError.isEmpty)
    }
}

private struct NetworkConfigureRequest: Sendable {
    let deviceID: String
    let configuration: NetworkProxyConfiguration
}

private struct NetworkProbeRequest: Sendable {
    let deviceID: String
    let trafficID: String
    let applicationID: String
}

private final class NetworkCommandBackend: Sendable {
    private struct State: Sendable {
        var calls: [String] = []
        var configureRequest: NetworkConfigureRequest?
        var probeRequest: NetworkProbeRequest?
    }

    private let state = Mutex(State())
    private let devicesValue: DeviceList
    private let probeVerified: Bool
    private let probeReason: String?

    init(
        devices: DeviceList,
        probeVerified: Bool = true,
        probeReason: String? = nil
    ) {
        devicesValue = devices
        self.probeVerified = probeVerified
        self.probeReason = probeReason
    }

    var calls: [String] { state.withLock { $0.calls } }
    var configureRequest: NetworkConfigureRequest? { state.withLock { $0.configureRequest } }
    var probeRequest: NetworkProbeRequest? { state.withLock { $0.probeRequest } }

    func environment(
        variables: [String: String] = [:],
        traffic: NetworkCommandTraffic
    ) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: variables,
            daemonStatus: { .stopped },
            ensureDaemon: { throw networkUnexpectedOperation() },
            shutdownDaemon: { throw networkUnexpectedOperation() },
            devices: {
                self.state.withLock { $0.calls.append("devices") }
                return self.devicesValue
            },
            sessions: { throw networkUnexpectedOperation() },
            probeSession: { _ in throw networkUnexpectedOperation() },
            configureNetworkProxy: { deviceID, configuration in
                self.state.withLock { state in
                    state.calls.append("configure:\(deviceID)")
                    state.configureRequest = .init(
                        deviceID: deviceID,
                        configuration: configuration
                    )
                }
                return NetworkProxyConfigurationResult(
                    deviceID: deviceID,
                    sessionID: "session-network",
                    generation: 1,
                    proxy: "\(configuration.host):\(configuration.port)",
                    mechanism: "trail-hooks",
                    caInstalled: configuration.caCertificatePath != nil,
                    requiresRelaunch: true,
                    metadata: networkMetadata
                )
            },
            clearNetworkProxy: { deviceID in
                self.state.withLock { $0.calls.append("clear:\(deviceID)") }
                return NetworkProxyClearResult(
                    deviceID: deviceID,
                    sessionID: "session-network",
                    generation: 2,
                    cleared: true,
                    metadata: networkMetadata
                )
            },
            probeNetworkProxy: { deviceID, trafficID, applicationID in
                self.state.withLock { state in
                    state.calls.append("probe:\(deviceID)")
                    state.probeRequest = .init(
                        deviceID: deviceID,
                        trafficID: trafficID,
                        applicationID: applicationID
                    )
                }
                return NetworkProxyProbeResult(
                    deviceID: deviceID,
                    sessionID: "session-network",
                    generation: 3,
                    verified: self.probeVerified,
                    trafficID: self.probeVerified ? trafficID : nil,
                    processID: self.probeVerified ? 4_242 : nil,
                    reason: self.probeReason,
                    metadata: networkMetadata
                )
            },
            openSessionHold: { _ in throw networkUnexpectedOperation() },
            waitForInterrupt: {},
            writeStandardOutput: { traffic.appendStandardOutput($0) },
            writeStandardError: { traffic.appendStandardError($0) }
        )
    }
}

private final class NetworkCommandTraffic: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())

    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func appendStandardOutput(_ value: String) {
        state.withLock { $0.standardOutput += value }
    }

    func appendStandardError(_ value: String) {
        state.withLock { $0.standardError += value }
    }
}

private let networkMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "corr-network"
)

private func networkDevices(
    _ values: (String, DeviceObservedState)...
) -> DeviceList {
    DeviceList(
        devices: values.map { identifier, state in
            DeviceDescriptor(
                deviceID: identifier,
                reference: identifier,
                platform: .ios,
                environment: .simulator,
                name: identifier,
                runtime: "iOS 27.2",
                observedState: state,
                bootIdentity: state == .started ? "boot-\(identifier)" : nil,
                sessionReadiness: state == .started ? .ready : .notProbed,
                diagnostic: nil,
                observedMonotonicNanoseconds: 1
            )
        },
        diagnostics: [],
        metadata: networkMetadata
    )
}

private func decodeNetworkObject(_ value: String) throws -> [String: Any] {
    let data = try #require(value.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func networkUnexpectedOperation() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected Network CLI test operation.")
}

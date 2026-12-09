import Foundation
import Synchronization
import Testing
@testable import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI React Native")
struct TrailReactNativeCommandTests {
    @Test("rn status forwards device and app and states the Metro it reads from")
    func statusConnected() async throws {
        let backend = ReactNativeCommandBackend(status: .connected)
        try await TrailCommand.execute(
            arguments: ["rn", "status", "--device", "ios:sample", "--app", "com.trail.sample"],
            environment: backend.environment()
        )
        #expect(backend.calls == ["rn:ios:sample:com.trail.sample"])
        #expect(backend.standardOutput.contains("React Native 0.86.0, JavaScript readable through Metro at 127.0.0.1:8081"))
        #expect(backend.standardOutput.contains("Target: 4a97-1 (iPhone 17 Pro)"))
    }

    @Test("rn status --json emits the state for agents")
    func statusJSON() async throws {
        let backend = ReactNativeCommandBackend(status: .noMetro)
        try await TrailCommand.execute(
            arguments: ["rn", "status", "--device", "ios:sample", "--app", "com.trail.sample", "--json"],
            environment: backend.environment()
        )
        let data = try #require(backend.standardOutput.data(using: .utf8))
        let envelope = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(envelope["command"] as? String == "rn.status")
        let payload = try #require(envelope["data"] as? [String: Any])
        #expect(payload["state"] as? String == "noMetro")
        #expect(payload["applicationId"] as? String == "com.trail.sample")
    }

    @Test("rn status says another debugger took the app and how to read it again")
    func statusDisplaced() async throws {
        let backend = ReactNativeCommandBackend(status: .displaced)
        try await TrailCommand.execute(
            arguments: ["rn", "status", "--device", "ios:sample", "--app", "com.trail.sample"],
            environment: backend.environment()
        )
        #expect(backend.standardOutput.contains("another debugger (React Native DevTools) took the app"))
        #expect(backend.standardOutput.contains("trail rn connect --app com.trail.sample"))
    }

    @Test("rn connect forwards device and app and reports the state after")
    func connect() async throws {
        let backend = ReactNativeCommandBackend(status: .displaced)
        try await TrailCommand.execute(
            arguments: ["rn", "connect", "--device", "ios:sample", "--app", "com.trail.sample"],
            environment: backend.environment()
        )
        #expect(backend.calls == ["connect:ios:sample:com.trail.sample"])
        #expect(backend.standardOutput.contains("JavaScript readable through Metro at 127.0.0.1:8082"))
    }

    @Test("A JavaScript traffic always says it comes from Metro, not the proxy")
    func trafficSourceLine() {
        let javascript = NetworkTrafficState(
            deviceID: "ios:sample", lifecycle: .intercepting, trafficID: "t", applicationID: "com.trail.sample",
            mechanism: "react-native-inspector", source: .javascript,
            inspector: NetworkTrafficInspector(endpoint: "127.0.0.1:8081", targetID: "4a97-1", reactNativeVersion: "0.86.0"),
            metadata: .init(protocolVersion: .current, correlationID: "c")
        )
        #expect(networkTrafficSourceDescription(javascript) == "JavaScript via Metro (127.0.0.1:8081, React Native 0.86.0); no proxy.")
        let proxy = NetworkTrafficState(
            deviceID: "ios:sample", lifecycle: .intercepting, proxy: "127.0.0.1:19421", source: .proxy,
            metadata: .init(protocolVersion: .current, correlationID: "c")
        )
        #expect(networkTrafficSourceDescription(proxy) == "proxy (127.0.0.1:19421).")
    }
}

private final class ReactNativeCommandBackend: Sendable {
    private struct State: Sendable {
        var calls: [String] = []
        var standardOutput = ""
    }

    private let state = Mutex(State())
    private let inspection: ReactNativeInspectionState

    init(status: ReactNativeInspectionState) {
        inspection = status
    }

    var calls: [String] { state.withLock { $0.calls } }
    var standardOutput: String { state.withLock { $0.standardOutput } }

    func environment() -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: [:],
            daemonStatus: { .stopped },
            ensureDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            shutdownDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            devices: {
                DeviceList(
                    devices: [DeviceDescriptor(
                        deviceID: "ios:sample", reference: "ios:sample", platform: .ios, environment: .simulator,
                        name: "iPhone 17 Pro", runtime: "iOS 27.2", observedState: .started, bootIdentity: "boot",
                        sessionReadiness: .ready, diagnostic: nil, observedMonotonicNanoseconds: 1
                    )],
                    diagnostics: [],
                    metadata: .init(protocolVersion: .current, correlationID: "corr-devices")
                )
            },
            sessions: { throw TrailClientError(code: .internal, message: "unexpected") },
            probeSession: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            reactNativeStatus: { deviceID, applicationID in
                self.state.withLock { $0.calls.append("rn:\(deviceID):\(applicationID)") }
                let connected = self.inspection == .connected
                return ReactNativeStatus(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    state: self.inspection,
                    metro: connected ? "127.0.0.1:8081" : nil,
                    target: connected ? ReactNativeStatusTarget(
                        id: "4a97-1", deviceName: "iPhone 17 Pro",
                        capabilities: .init(supportsMultipleDebuggers: true, nativePageReloads: true),
                        reactNativeVersion: "0.86.0"
                    ) : nil,
                    metadata: .init(protocolVersion: .current, correlationID: "corr-rn")
                )
            },
            reconnectReactNative: { deviceID, applicationID in
                self.state.withLock { $0.calls.append("connect:\(deviceID):\(applicationID)") }
                return ReactNativeStatus(
                    deviceID: deviceID, applicationID: applicationID, state: .connected, metro: "127.0.0.1:8082",
                    target: nil, metadata: .init(protocolVersion: .current, correlationID: "corr-rn-connect")
                )
            },
            openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            waitForInterrupt: {},
            writeStandardOutput: { value in self.state.withLock { $0.standardOutput += value } },
            writeStandardError: { _ in }
        )
    }
}

import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailTools

@Suite("Trail Tools Network")
struct NetworkToolTests {
    @Test("Network configuration preserves bounded values and canonical coding keys")
    func configurationRoundTrip() throws {
        let configuration = try NetworkProxyConfiguration(
            port: 65535,
            caCertificatePath: String(repeating: "p", count: NetworkToolLimits.maximumPathBytes),
            trafficID: String(repeating: "c", count: NetworkToolLimits.maximumIdentifierBytes),
            applicationID: "com.example.Network-App",
        )

        #expect(configuration.host == "127.0.0.1")
        #expect(configuration.port == 65535)

        let encoded = try JSONEncoder().encode(configuration)
        let object = try #require(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any],
        )
        #expect(object["trafficId"] as? String == configuration.trafficID)
        #expect(object["applicationId"] as? String == configuration.applicationID)
        #expect(object["trafficID"] == nil)
        #expect(object["applicationID"] == nil)

        let decoded = try JSONDecoder().decode(NetworkProxyConfiguration.self, from: encoded)
        #expect(decoded == configuration)
    }

    @Test("A missing encoded host receives the loopback default")
    func decodedHostDefault() throws {
        let data = try #require(
            """
            {"port":8080,"trafficId":"traffic-1","applicationId":"com.example.App"}
            """.data(using: .utf8),
        )

        let decoded = try JSONDecoder().decode(NetworkProxyConfiguration.self, from: data)

        #expect(decoded.host == "127.0.0.1")
        #expect(decoded.port == 8080)
    }

    @Test(
        "Proxy hosts accept canonical DNS, IPv4, and bracketed IPv6 forms",
        arguments: ["localhost", "proxy.test", "10.0.2.2", "[2001:db8::1]"],
    )
    func acceptsCanonicalProxyHosts(_ host: String) throws {
        let configuration = try NetworkProxyConfiguration(
            host: host,
            port: 8080,
            trafficID: "traffic-host",
            applicationID: "com.example.App",
        )

        #expect(configuration.host == host)
    }

    @Test(
        "Network configuration rejects invalid bounded input",
        arguments: InvalidNetworkConfiguration.allCases,
    )
    private func rejectsInvalidConfiguration(_ invalid: InvalidNetworkConfiguration) {
        do {
            _ = try invalid.makeConfiguration()
            Issue.record("Expected \(invalid) to fail validation")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
            #expect(error.message == "Network proxy configuration is invalid.")
            #expect(error.details == [.init(key: "field", value: invalid.field)])
        } catch {
            Issue.record("Expected TrailError, received \(error)")
        }
    }

    @Test("Probe requests share configuration validation and canonical coding")
    func probeRequestValidationAndCoding() throws {
        let request = try NetworkProxyProbeRequest(
            trafficID: "traffic-probe",
            applicationID: "com.example.Probe",
        )
        let encoded = try JSONEncoder().encode(request)
        let object = try #require(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any],
        )

        #expect(object["trafficId"] as? String == "traffic-probe")
        #expect(object["applicationId"] as? String == "com.example.Probe")
        #expect(
            try JSONDecoder().decode(NetworkProxyProbeRequest.self, from: encoded) == request,
        )

        do {
            _ = try NetworkProxyProbeRequest(trafficID: " traffic", applicationID: "com.example")
            Issue.record("Expected invalid traffic ID")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
            #expect(error.details == [.init(key: "field", value: "trafficId")])
        }
    }

    @Test("Toolbox dispatches Network through the exact Session identity")
    func toolboxPreservesSessionIdentity() async throws {
        let fixture = try NetworkToolRuntimeFixture(nativeIdentifier: "NETWORK-DISPATCH")
        let provider = RecordingNetworkToolProvider()
        let toolbox = try TrailToolbox(providers: [provider])
        let configuration = try NetworkProxyConfiguration(
            host: "proxy.test",
            port: 9090,
            caCertificatePath: "/tmp/test-ca.pem",
            trafficID: "traffic-dispatch",
            applicationID: "com.example.Dispatch",
        )
        let probe = try NetworkProxyProbeRequest(
            trafficID: "traffic-dispatch",
            applicationID: "com.example.Dispatch",
        )

        let results = try await fixture.runtime.withSession(
            deviceID: fixture.deviceID,
            owner: fixture.owner,
        ) { access in
            let configured = try await toolbox.configureNetworkProxy(configuration, using: access)
            let probed = try await toolbox.probeNetworkProxy(probe, using: access)
            let cleared = try await toolbox.clearNetworkProxy(using: access)
            return (access, configured, probed, cleared)
        }

        #expect(results.1.deviceID == results.0.deviceID)
        #expect(results.1.sessionID == results.0.sessionID)
        #expect(results.1.generation == results.0.generation)
        #expect(results.1.proxy == "proxy.test:9090")
        #expect(results.1.mechanism == "test-hooks")
        #expect(results.1.caInstalled)
        #expect(results.1.requiresRelaunch)
        #expect(results.2.deviceID == results.0.deviceID)
        #expect(results.2.sessionID == results.0.sessionID)
        #expect(results.2.generation == results.0.generation)
        #expect(results.2.verified)
        #expect(results.2.trafficID == "traffic-dispatch")
        #expect(results.2.processID == 4242)
        #expect(results.2.reason == nil)
        #expect(results.3.deviceID == results.0.deviceID)
        #expect(results.3.sessionID == results.0.sessionID)
        #expect(results.3.generation == results.0.generation)
        #expect(results.3.cleared)

        let recorded = provider.recorded
        #expect(recorded.operations == ["configure", "probe", "clear"])
        #expect(recorded.configuration == configuration)
        #expect(recorded.probe == probe)
        #expect(recorded.contexts.count == 3)
        #expect(recorded.contexts.allSatisfy { $0.deviceID == results.0.deviceID })
        #expect(recorded.contexts.allSatisfy { $0.sessionID == results.0.sessionID })
        #expect(recorded.contexts.allSatisfy { $0.generation == results.0.generation })

        let snapshot = try #require(await (fixture.runtime.sessionSnapshots()).first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Toolbox rejects a provider without Network conformance")
    func toolboxRejectsProviderWithoutNetwork() async throws {
        let fixture = try NetworkToolRuntimeFixture(nativeIdentifier: "NETWORK-UNAVAILABLE")
        let provider = CapabilityOnlyToolProvider()
        let toolbox = try TrailToolbox(providers: [provider])

        do {
            try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner,
            ) { access in
                _ = try await toolbox.clearNetworkProxy(using: access)
            }
            Issue.record("Expected Network to be unavailable")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains(.init(key: "providerId", value: provider.providerID)))
            #expect(
                error.details.contains(
                    .init(key: "capability", value: ToolCapabilityID.network.rawValue),
                ),
            )
        }

        let snapshot = try #require(await (fixture.runtime.sessionSnapshots()).first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Cancellation prevents a Network result from escaping the Toolbox")
    func toolboxPropagatesCancellation() async throws {
        let fixture = try NetworkToolRuntimeFixture(nativeIdentifier: "NETWORK-CANCEL")
        let entered = AsyncTestLatch()
        let provider = SuspendingNetworkToolProvider(entered: entered)
        let toolbox = try TrailToolbox(providers: [provider])
        try await closingOnExit({ _ = await fixture.runtime.shutdown() }) {
            try await fixture.runtime.withSessionHandle(
                deviceID: fixture.deviceID,
                owner: fixture.owner,
            ) { handle in
                let request = try NetworkProxyConfiguration(
                    port: 8080,
                    trafficID: "traffic-cancel",
                    applicationID: "com.example.Cancel",
                )
                let task = Task {
                    try await toolbox.configureNetworkProxy(request, using: handle.access)
                }

                await entered.wait()
                task.cancel()
                do {
                    _ = try await task.value
                    Issue.record("Expected cancellation")
                } catch is CancellationError {
                    // Cancellation remains cancellation rather than a typed provider failure.
                } catch {
                    Issue.record("Expected CancellationError, received \(error)")
                }
            }
        }
    }
}

private enum InvalidNetworkConfiguration: String, CaseIterable, Sendable,
    CustomTestStringConvertible
{
    case emptyHost
    case paddedHost
    case oversizedHost
    case whitespaceInjectionHost
    case semicolonInjectionHost
    case commandSubstitutionInjectionHost
    case quoteInjectionHost
    case invalidIPv4Host
    case unbracketedIPv6Host
    case zeroPort
    case oversizedPort
    case emptyTrafficID
    case controlTrafficID
    case invalidApplicationID
    case emptyCAPath
    case oversizedCAPath

    var testDescription: String { rawValue }

    var field: String {
        switch self {
        case .emptyHost, .paddedHost, .oversizedHost, .whitespaceInjectionHost,
             .semicolonInjectionHost, .commandSubstitutionInjectionHost, .quoteInjectionHost,
             .invalidIPv4Host, .unbracketedIPv6Host:
            "host"
        case .zeroPort, .oversizedPort: "port"
        case .emptyTrafficID, .controlTrafficID: "trafficId"
        case .invalidApplicationID: "applicationId"
        case .emptyCAPath, .oversizedCAPath: "caCertificatePath"
        }
    }

    func makeConfiguration() throws -> NetworkProxyConfiguration {
        switch self {
        case .emptyHost:
            try NetworkProxyConfiguration(
                host: "", port: 8080, trafficID: "traffic", applicationID: "com.example.App",
            )
        case .paddedHost:
            try NetworkProxyConfiguration(
                host: " proxy", port: 8080, trafficID: "traffic", applicationID: "com.example.App",
            )
        case .oversizedHost:
            try NetworkProxyConfiguration(
                host: String(repeating: "h", count: NetworkToolLimits.maximumHostBytes + 1),
                port: 8080,
                trafficID: "traffic",
                applicationID: "com.example.App",
            )
        case .whitespaceInjectionHost:
            try NetworkProxyConfiguration(
                host: "proxy.test settings put global http_proxy attacker:1",
                port: 8080,
                trafficID: "traffic",
                applicationID: "com.example.App",
            )
        case .semicolonInjectionHost:
            try NetworkProxyConfiguration(
                host: "proxy.test;settings put global http_proxy attacker:1",
                port: 8080,
                trafficID: "traffic",
                applicationID: "com.example.App",
            )
        case .commandSubstitutionInjectionHost:
            try NetworkProxyConfiguration(
                host: "$(settings get secure android_id)",
                port: 8080,
                trafficID: "traffic",
                applicationID: "com.example.App",
            )
        case .quoteInjectionHost:
            try NetworkProxyConfiguration(
                host: "proxy.test' || id || '",
                port: 8080,
                trafficID: "traffic",
                applicationID: "com.example.App",
            )
        case .invalidIPv4Host:
            try NetworkProxyConfiguration(
                host: "256.0.0.1",
                port: 8080,
                trafficID: "traffic",
                applicationID: "com.example.App",
            )
        case .unbracketedIPv6Host:
            try NetworkProxyConfiguration(
                host: "2001:db8::1",
                port: 8080,
                trafficID: "traffic",
                applicationID: "com.example.App",
            )
        case .zeroPort:
            try NetworkProxyConfiguration(
                port: 0, trafficID: "traffic", applicationID: "com.example.App",
            )
        case .oversizedPort:
            try NetworkProxyConfiguration(
                port: 65536, trafficID: "traffic", applicationID: "com.example.App",
            )
        case .emptyTrafficID:
            try NetworkProxyConfiguration(
                port: 8080, trafficID: "", applicationID: "com.example.App",
            )
        case .controlTrafficID:
            try NetworkProxyConfiguration(
                port: 8080, trafficID: "traffic\n", applicationID: "com.example.App",
            )
        case .invalidApplicationID:
            try NetworkProxyConfiguration(
                port: 8080, trafficID: "traffic", applicationID: "com.example._App",
            )
        case .emptyCAPath:
            try NetworkProxyConfiguration(
                port: 8080,
                caCertificatePath: "",
                trafficID: "traffic",
                applicationID: "com.example.App",
            )
        case .oversizedCAPath:
            try NetworkProxyConfiguration(
                port: 8080,
                caCertificatePath: String(
                    repeating: "p",
                    count: NetworkToolLimits.maximumPathBytes + 1,
                ),
                trafficID: "traffic",
                applicationID: "com.example.App",
            )
        }
    }
}

private struct NetworkToolRuntimeFixture: Sendable {
    let deviceID: DeviceID
    let runtime: RuntimeCoordinator
    let owner: SessionOwnerRequest

    init(nativeIdentifier: String) throws {
        deviceID = try DeviceID(
            namespace: .iOSSimulator,
            nativeIdentifier: nativeIdentifier,
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Network Tool Test Device",
            runtime: "test-runtime",
            observedState: .started,
            bootIdentity: "boot-\(nativeIdentifier)",
            observedMonotonicNanoseconds: 1,
        )
        runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-\(nativeIdentifier)",
            adapters: [FakeSessionAdapter(namespace: .iOSSimulator, devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
        )
        owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "network-tool-tests",
            operation: "tools.network",
            correlationID: nativeIdentifier,
        )
    }
}

private final class RecordingNetworkToolProvider: NetworkToolProvider, Sendable {
    struct Recorded: Sendable {
        var operations: [String] = []
        var contexts: [ToolSessionContext] = []
        var configuration: NetworkProxyConfiguration?
        var probe: NetworkProxyProbeRequest?
    }

    let providerID = "recording-network-tools"
    let namespace = DeviceNamespace.iOSSimulator
    private let state = Mutex(Recorded())

    var recorded: Recorded {
        state.withLock { $0 }
    }

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] {
        [
            ToolCapabilityAvailability(
                id: .network,
                status: .ready,
                operations: [
                    ToolOperationAvailability(id: "clear", status: .ready),
                    ToolOperationAvailability(id: "configure", status: .ready),
                    ToolOperationAvailability(id: "probe", status: .ready),
                ],
            ),
        ]
    }

    func configureNetworkProxy(
        _ request: NetworkProxyConfiguration,
        for context: ToolSessionContext,
    ) async throws -> NetworkProxyConfigurationPayload {
        state.withLock {
            $0.operations.append("configure")
            $0.contexts.append(context)
            $0.configuration = request
        }
        return NetworkProxyConfigurationPayload(
            proxy: "\(request.host):\(request.port)",
            mechanism: "test-hooks",
            caInstalled: request.caCertificatePath != nil,
            requiresRelaunch: true,
        )
    }

    func clearNetworkProxy(for context: ToolSessionContext) async throws {
        state.withLock {
            $0.operations.append("clear")
            $0.contexts.append(context)
        }
    }

    func probeNetworkProxy(
        _ request: NetworkProxyProbeRequest,
        for context: ToolSessionContext,
    ) async throws -> NetworkProxyProbePayload {
        state.withLock {
            $0.operations.append("probe")
            $0.contexts.append(context)
            $0.probe = request
        }
        return NetworkProxyProbePayload(
            verified: true,
            trafficID: request.trafficID,
            processID: 4242,
        )
    }
}

private struct CapabilityOnlyToolProvider: ToolProvider {
    let providerID = "capability-only-tools"
    let namespace = DeviceNamespace.iOSSimulator

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] {
        []
    }
}

private struct SuspendingNetworkToolProvider: NetworkToolProvider {
    let providerID = "suspending-network-tools"
    let namespace = DeviceNamespace.iOSSimulator
    let entered: AsyncTestLatch

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] {
        []
    }

    func configureNetworkProxy(
        _: NetworkProxyConfiguration,
        for _: ToolSessionContext,
    ) async throws -> NetworkProxyConfigurationPayload {
        await entered.signal()
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return NetworkProxyConfigurationPayload(
            proxy: "unreachable",
            mechanism: "unreachable",
            caInstalled: false,
            requiresRelaunch: false,
        )
    }

    func clearNetworkProxy(for _: ToolSessionContext) async throws {}

    func probeNetworkProxy(
        _: NetworkProxyProbeRequest,
        for _: ToolSessionContext,
    ) async throws -> NetworkProxyProbePayload {
        NetworkProxyProbePayload(verified: false)
    }
}

private actor AsyncTestLatch {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        guard !signaled else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Daemon host readiness")
struct DaemonHostReadinessTests {
    @Test("Aggregates provider probes deterministically without creating Session activity")
    func aggregatesWithoutSessions() async throws {
        let iOS = FakeSessionAdapter(
            adapterID: "ios-simulator",
            namespace: .iOSSimulator,
            devices: [try Self.device(namespace: .iOSSimulator)]
        )
        let android = FakeSessionAdapter(
            adapterID: "android-emulator",
            namespace: .androidEmulator,
            devices: []
        )
        let application = try Self.application(adapters: [android, iOS])

        let report = try await application.hostReadiness()

        #expect(report.canUseTrail)
        #expect(report.probes.map(\.adapterID) == ["ios-simulator", "android-emulator"])
        #expect(report.probes.map(\.status) == [.ready, .blocked])
        #expect(report.probes[1].diagnostic?.code == "host_platform_has_no_devices")
        #expect(try await application.sessionSnapshots().isEmpty)
        #expect(report.pollExceptions.map(\.code) == ["metro_start", "mac_camera_grant", "android_locked_runner", "android_mmkv_mmap", "ios_device_orientation", "ios_device_settings", "ios_device_screen_tree", "ios_simulator_sound_level"])
        _ = await (await application.beginShutdown()).value
    }

    @Test("The Doctor names the last-resort polls")
    func pollExceptionsOnTheWire() throws {
        let report = HostReadinessReport(
            probes: [],
            pollExceptions: ObservationPollExceptions.all.map(\.report)
        )
        let current = DaemonWireMapper.hostReadiness(
            report,
            correlationID: "test",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        let metro = try #require(current.pollExceptions?.first)
        #expect(metro.code == "metro_start")
        #expect(metro.topics == ["reactNative"])
        #expect(metro.platforms == [.ios, .android])
        #expect(metro.intervalMilliseconds == 5_000)
        let locked = try #require(current.pollExceptions?.first { $0.code == "android_locked_runner" })
        #expect(locked.intervalMilliseconds == 1_000)
        #expect(locked.platforms == [.android])
    }

    @Test("One failed provider becomes an unavailable typed probe")
    func providerFailureIsDiagnosed() async throws {
        let adapter = FakeSessionAdapter(
            adapterID: "android-emulator",
            namespace: .androidEmulator
        )
        await adapter.setFault(
            FakeStageFault(error: TrailError(
                code: .hostTransportUnavailable,
                message: "ADB is unavailable."
            )),
            at: .discovery
        )
        let application = try Self.application(adapters: [adapter])

        let report = try await application.hostReadiness()
        let probe = try #require(report.probes.first)

        #expect(!report.canUseTrail)
        #expect(probe.status == .unavailable)
        #expect(probe.diagnostic?.code == "host_readiness_probe_failed")
        #expect(probe.diagnostic?.fields.contains {
            $0.key == "cause" && $0.value == "host_transport_unavailable"
        } == true)
        #expect(try await application.sessionSnapshots().isEmpty)
        _ = await (await application.beginShutdown()).value
    }

    private static func application(
        adapters: [any SessionAdapter]
    ) throws -> DaemonApplication {
        DaemonApplication(runtimeService: try DaemonRuntimeService(
            daemonBootID: "host-readiness-tests",
            adapters: adapters,
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        ))
    }

    private static func device(namespace: DeviceNamespace) throws -> DeviceDescriptor {
        let platform: DevicePlatform = namespace == .iOSSimulator ? .iOS : .android
        let environment: DeviceEnvironment = namespace == .iOSSimulator ? .simulator : .emulator
        return try DeviceDescriptor(
            deviceID: DeviceID(namespace: namespace, nativeIdentifier: "readiness-device"),
            platform: platform,
            environment: environment,
            name: "Readiness Device",
            runtime: "Test Runtime",
            observedState: .stopped,
            observedMonotonicNanoseconds: 1
        )
    }
}

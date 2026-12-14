import Synchronization
import Testing
import TrailRuntime
import TrailTools

@Suite("Microphone providers by device namespace")
struct MicrophoneProvidersTests {
    @Test("Each namespace answers from its own provider; the host provider answers the Mac's authorization")
    func routing() async throws {
        let ios = RecordingProvider(name: "ios", permission: "managedBySimulator", sources: ["host"])
        let android = RecordingProvider(name: "android", permission: "managedByDevice", sources: ["file"])
        let providers = MicrophoneProviders([.iOSSimulator: ios, .androidEmulator: android], host: ios)
        let simulator = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIMULATOR")
        let emulator = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "emulator-5554")
        let phone = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")

        #expect(providers.permission == "managedBySimulator")
        #expect(providers.permission(for: simulator) == "managedBySimulator")
        #expect(providers.permission(for: emulator) == "managedByDevice")
        #expect(providers.permission(for: phone) == "unavailable")
        #expect(providers.supportedSources(for: simulator) == ["host"])
        #expect(providers.supportedSources(for: emulator) == ["file"])
        #expect(providers.supportedSources(for: phone).isEmpty)

        try await providers.stop(deviceID: emulator)
        await providers.discard(deviceID: simulator)
        try await providers.stop(deviceID: phone)
        #expect(ios.calls == ["discard SIMULATOR"])
        #expect(android.calls == ["stop emulator-5554"])
    }

    @Test("Without a host provider the Mac's authorization reads unavailable")
    func noHost() {
        #expect(MicrophoneProviders([:]).permission == "unavailable")
    }
}

private final class RecordingProvider: MicrophoneProvider {
    let name: String
    let permission: String
    let sources: [String]
    private let log = Mutex<[String]>([])

    init(name: String, permission: String, sources: [String]) {
        self.name = name
        self.permission = permission
        self.sources = sources
    }

    var calls: [String] { log.withLock { $0 } }

    func supportedSources(for deviceID: DeviceID) -> [String] { sources }

    func set(
        _ selection: MicrophoneSelection,
        using access: DeviceSessionAccess,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        log.withLock { $0.append("set \(access.deviceID.nativeIdentifier)") }
    }

    func stop(deviceID: DeviceID) async throws {
        log.withLock { $0.append("stop \(deviceID.nativeIdentifier)") }
    }

    func discard(deviceID: DeviceID) async {
        log.withLock { $0.append("discard \(deviceID.nativeIdentifier)") }
    }
}

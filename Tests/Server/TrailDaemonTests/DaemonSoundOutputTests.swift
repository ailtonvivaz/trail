import Foundation
import Synchronization
import Testing
import TrailAPITypes
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailDaemon

@Suite("Daemon sound output", .timeLimit(.minutes(1)))
struct DaemonSoundOutputTests {
    private struct Provider: SoundOutputProvider {
        func support(for deviceID: DeviceID) async -> SoundOutputSupport { SoundOutputSupport() }
        func apply(
            _ destination: SoundOutputDestination, route: SoundOutputRoute?, deviceID: DeviceID
        ) async throws -> SoundOutputRoute? { nil }
        func activity(deviceID: DeviceID) -> AsyncStream<SoundOutputActivity> {
            AsyncStream { $0.yield(SoundOutputActivity(level: 0.5, heardAgo: 0)) }
        }
        func stopped(deviceID: DeviceID) async {}
    }

    @Test("Only the person chooses an output, and a change is one thing at a time")
    func changes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let device = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIMULATOR")
        let runtime = try DaemonRuntimeService(daemonBootID: "boot", adapters: [FakeSessionAdapter()])
        let app = DaemonApplication(
            runtimeService: runtime, productDataDirectory: folder,
            soundOutputs: DaemonSoundOutputs(provider: SoundOutputProviders(providers: [.iOSSimulator: Provider()]))
        )
        let agent = await #expect(throws: TrailError.self) {
            try await app.changeSoundOutput(deviceID: device, output: "system", muted: nil, requester: .agent)
        }
        #expect(agent?.code == .forbidden)
        let agents = await #expect(throws: TrailError.self) {
            try await app.changeSoundOutput(deviceID: device, output: nil, muted: nil, muteForAgents: false, requester: .agent)
        }
        #expect(agents?.code == .forbidden)
        let both = await #expect(throws: TrailError.self) {
            try await app.changeSoundOutput(deviceID: device, output: "system", muted: true, requester: .person)
        }
        #expect(both?.code == .invalidArgument)

        let state = try await app.changeSoundOutput(deviceID: device, output: "system", muted: nil, requester: .person)
        #expect(state.preference == SoundOutputPreference(output: "system"))
        #expect(try DaemonSoundOutputStore(dataDirectory: folder).load() == [
            device.rawValue: SavedSoundOutput(preference: .init(output: "system")),
        ])
        #expect(DaemonWireMapper.soundOutput(state) == Components.Schemas.SoundOutputState(
            deviceId: device.rawValue, needsDriver: false, output: "system", outputAvailable: true, muted: false, muteForAgents: true, agentUsing: false,
            played: false, showsControl: false, outputs: []
        ))
        _ = await app.beginShutdown().value
    }

    @Test("A command typed in a terminal is a person's, whatever the terminal is called", arguments: [
        (SessionClientKind.cli, "cli-term-pid-7", false), (.cli, "cli-claude-1", true), (.cli, "cli-task-1", true),
        (.mcp, "one", true), (.desktop, "one", false), (.remote, "one", false),
    ])
    func whoIsAnAgent(kind: SessionClientKind, instance: String, isAgent: Bool) {
        let holder = DeviceControlHolder(
            clientKind: kind, clientInstanceID: instance, clientName: "Ghostty", active: true, sinceMonotonicNanoseconds: 1
        )
        #expect(holder.soundAgent == (isAgent ? instance : nil))
    }
}

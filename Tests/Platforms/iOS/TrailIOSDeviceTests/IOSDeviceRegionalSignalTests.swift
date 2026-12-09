import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSDevice

extension FakeIOSDeviceServices {
    /// The regional watch is an ordinary fake channel: `push` reaches its handler, `close` is counted.
    func openRegionalWatch(
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await openChannel(service: "regionalWatch", feature: "", input: Data(), events: events)
    }
}

@Suite("Physical device regional change signal")
struct IOSDeviceRegionalSignalTests {
    private func stream(_ fake: FakeIOSDeviceServices) async throws -> AsyncStream<Void> {
        try await IOSDeviceChannelSignal.stream(
            label: "regional",
            udid: "udid",
            unavailableReason: "regional_changes_unavailable",
            unavailableMessage: "no"
        ) { events in
            try await fake.openRegionalWatch(events: events)
        }
    }

    @Test("Every change the library reports is one signal, whichever setting it names; the stream ends with the channel")
    func signals() async throws {
        let fake = FakeIOSDeviceServices()
        let signals = try await stream(fake)
        #expect(fake.calls == [.openChannel(service: "regionalWatch", feature: "")])
        for name in ["language", "region", "timeZone"] {
            fake.push(.element(Data(#"{"name":"\#(name)"}"#.utf8)))
        }
        fake.push(.ended(nil))
        var seen = 0
        for await _ in signals { seen += 1 }
        // The stream keeps only the newest pending signal, so a burst reads once: at least one, at most three.
        #expect((1...3).contains(seen))
    }

    @Test("A device that cannot open the channel gives capabilityUnavailable with the regional reason")
    func openFails() async throws {
        let fake = FakeIOSDeviceServices()
        fake.update { $0.failure = .unsupported("no") }
        let error = await #expect(throws: TrailError.self) { _ = try await stream(fake) }
        #expect(error?.details.contains { $0.key == "reason" && $0.value == "regional_changes_unavailable" } == true)
    }
}

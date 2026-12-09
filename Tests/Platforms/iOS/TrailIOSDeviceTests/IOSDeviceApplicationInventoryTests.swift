import Foundation
import Testing
@testable import TrailIOSDevice

extension FakeIOSDeviceServices {
    /// A notification channel is an ordinary fake channel: `push` reaches its handler, `close` is counted.
    func openNotifications(
        _ names: [String],
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await openChannel(service: "notifications", feature: names.joined(separator: ","), input: Data(), events: events)
    }
}

@Suite("The physical device's application inventory push (INV-1)")
struct IOSDeviceApplicationInventoryTests {
    private func notification(_ name: String) -> IOSDeviceChannelEvent {
        .element(Data(#"{"name":"\#(name)"}"#.utf8))
    }

    /// Reads up to `count` signals, or fewer when the stream ends first.
    private func collect(_ stream: AsyncStream<Void>, count: Int) async -> Int {
        var seen = 0
        for await _ in stream {
            seen += 1
            if seen == count { break }
        }
        return seen
    }

    @Test("An install notification is one signal, an unrelated one none")
    func notificationIsOneSignal() async throws {
        let fake = FakeIOSDeviceServices()
        let stream = try await IOSDeviceApplicationInventorySignals.changes(services: fake, udid: "udid")
        #expect(fake.calls == [.openChannel(
            service: "notifications",
            feature: IOSDeviceApplicationInventorySignals.notificationNames.joined(separator: ",")
        )])

        fake.push(notification("com.apple.some.other"))
        fake.push(notification("com.apple.mobile.application_installed"))
        fake.push(.ended(nil))
        #expect(await collect(stream, count: 2) == 1)
    }

    @Test("An uninstall notification signals too")
    func uninstallSignals() async throws {
        let fake = FakeIOSDeviceServices()
        let stream = try await IOSDeviceApplicationInventorySignals.changes(services: fake, udid: "udid")
        fake.push(notification("com.apple.mobile.application_uninstalled"))
        fake.push(.ended(nil))
        #expect(await collect(stream, count: 2) == 1)
    }

    @Test("The channel ending, cleanly or with a failure, finishes the stream without throwing")
    func channelDropEndsStream() async throws {
        for ending in [IOSDeviceChannelEvent.ended(nil), .ended(.other("tunnel lost"))] {
            let fake = FakeIOSDeviceServices()
            let stream = try await IOSDeviceApplicationInventorySignals.changes(services: fake, udid: "udid")
            fake.push(ending)
            #expect(await collect(stream, count: 1) == 0)
        }
    }

    @Test("A device without the channel fails the subscribe as capability_unavailable")
    func unsupportedFailsSubscribe() async {
        let fake = FakeIOSDeviceServices(.init(failure: .unsupported("no")))
        await #expect(throws: (any Error).self) {
            _ = try await IOSDeviceApplicationInventorySignals.changes(services: fake, udid: "udid")
        }
    }
}

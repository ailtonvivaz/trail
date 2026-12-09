import Foundation
import Testing

@testable import TrailDaemon

@Suite("devicectl device source", .timeLimit(.minutes(1)))
struct IOSDevicectlDeviceSourceTests {
    /// The shape of `xcrun devicectl list devices --json-output` (jsonVersion 5, Xcode 27.2), trimmed to the
    /// fields in use; UDIDs and names are fake. The first three carry both `properties` and the deprecated
    /// keys, as the real output does; the last one only the deprecated keys (what an older Xcode prints).
    static let fixture = """
    {
      "info": { "commandType": "devicectl.list.devices", "jsonVersion": 5, "outcome": "success" },
      "result": {
        "devices": [
          {
            "identifier": "11111111-1111-1111-1111-111111111111",
            "connectionProperties": { "pairingState": "paired", "transportType": "localNetwork" },
            "deviceProperties": { "name": "Test Phone" },
            "hardwareProperties": { "deviceType": "iPhone", "platform": "iOS", "reality": "physical", "udid": "00008110-000000000000001E" },
            "properties": {
              "connection": { "pairingState": "paired", "transportType": "localNetwork" },
              "hardware": { "deviceType": "iPhone", "platform": "iOS", "udid": "00008110-000000000000001E" }
            }
          },
          {
            "identifier": "22222222-2222-2222-2222-222222222222",
            "connectionProperties": { "pairingState": "paired" },
            "hardwareProperties": { "deviceType": "iPad", "platform": "iOS", "udid": "00008027-000000000000002E" },
            "properties": {
              "connection": { "pairingState": "paired" },
              "hardware": { "deviceType": "iPad", "platform": "iOS", "udid": "00008027-000000000000002E" }
            }
          },
          {
            "identifier": "33333333-3333-3333-3333-333333333333",
            "connectionProperties": { "pairingState": "paired" },
            "hardwareProperties": { "deviceType": "appleWatch", "platform": "watchOS", "udid": "00008320-000000000000003A" },
            "properties": {
              "connection": { "pairingState": "paired" },
              "hardware": { "deviceType": "appleWatch", "platform": "watchOS", "udid": "00008320-000000000000003A" }
            }
          },
          {
            "identifier": "44444444-4444-4444-4444-444444444444",
            "connectionProperties": { "pairingState": "unpaired" },
            "hardwareProperties": { "deviceType": "iPhone", "platform": "iOS", "udid": "00008110-000000000000004E" }
          },
          {
            "identifier": "55555555-5555-5555-5555-555555555555",
            "connectionProperties": { "pairingState": "paired" },
            "hardwareProperties": { "deviceType": "iPhone", "platform": "iOS", "udid": "00008110-000000000000005E" }
          },
          {
            "identifier": "66666666-6666-6666-6666-666666666666",
            "connectionProperties": { "pairingState": "paired" },
            "hardwareProperties": { "deviceType": "iPhone", "platform": "iOS" }
          }
        ]
      }
    }
    """

    @Test("Paired iOS and iPadOS devices are listed by UDID; watches, unpaired and UDID-less entries are not")
    func parser() throws {
        let udids = try IOSDevicectlDeviceSource.pairedIOSUDIDs(in: Data(Self.fixture.utf8))
        #expect(udids == [
            "00008110-000000000000001E",
            "00008027-000000000000002E",
            "00008110-000000000000005E",
        ])
    }

    @Test("Output that is not the devicectl document throws")
    func parserRejectsGarbage() {
        #expect(throws: (any Error).self) {
            try IOSDevicectlDeviceSource.pairedIOSUDIDs(in: Data("{}".utf8))
        }
    }

    private actor FakeLister: DevicectlDeviceListing {
        enum Outcome { case json(String), unavailable, failure }
        var outcome: Outcome
        private(set) var calls = 0
        init(_ outcome: Outcome) { self.outcome = outcome }
        func set(_ outcome: Outcome) { self.outcome = outcome }
        func listDevicesJSON() async throws -> Data? {
            calls += 1
            switch outcome {
            case let .json(text): return Data(text.utf8)
            case .unavailable: return nil
            case .failure: throw CocoaError(.fileReadUnknown)
            }
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_000)
        var now: Date { lock.withLock { current } }
        func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

    @Test("At most one devicectl run per minute; the cache answers in between")
    func throttle() async {
        let lister = FakeLister(.json(Self.fixture))
        let clock = Clock()
        let source = IOSDevicectlDeviceSource(lister: lister, minimumInterval: 60, now: { clock.now })

        let first = await source.pairedUDIDs()
        #expect(first.count == 3)
        clock.advance(59)
        #expect(await source.pairedUDIDs() == first)
        #expect(await lister.calls == 1)

        clock.advance(2)
        #expect(await source.pairedUDIDs() == first)
        #expect(await lister.calls == 2)
    }

    @Test("A missing devicectl or a failure gives no candidates, is throttled too, and never throws")
    func unavailableAndFailure() async {
        let lister = FakeLister(.unavailable)
        let clock = Clock()
        let source = IOSDevicectlDeviceSource(lister: lister, minimumInterval: 60, now: { clock.now })
        #expect(await source.pairedUDIDs().isEmpty)
        #expect(await source.pairedUDIDs().isEmpty)
        #expect(await lister.calls == 1)

        await lister.set(.failure)
        clock.advance(61)
        #expect(await source.pairedUDIDs().isEmpty)
        #expect(await lister.calls == 2)

        await lister.set(.json(Self.fixture))
        clock.advance(61)
        #expect(await source.pairedUDIDs().count == 3)
    }
}

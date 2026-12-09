import Foundation
import Synchronization
import Testing
import TrailAndroidShared
import TrailRuntime

@testable import TrailAndroidDevice

/// The reader's shortcuts on a physical device go through a UHID keyboard: injected keys never
/// reach TalkBack (moto g54, TalkBack 17.1).
@Suite("Android scrcpy UHID keyboard")
struct AndroidScrcpyUHIDKeyboardTests {
    @Test("UHID_CREATE, UHID_INPUT and UHID_DESTROY use scrcpy 5.0.1's layouts")
    func layouts() throws {
        let create = try AndroidScrcpyControlMessage.uhidCreate(
            id: 1, vendorID: 0x1234, productID: 0x5678, name: "K", reportDescriptor: Data([0xAA, 0xBB])
        ).encoded()
        #expect(create == Data([12, 0, 1, 0x12, 0x34, 0x56, 0x78, 1, 0x4B, 0, 2, 0xAA, 0xBB]))
        let input = try AndroidScrcpyControlMessage.uhidInput(id: 1, report: Data([4, 0, 0x4F])).encoded()
        #expect(input == Data([13, 0, 1, 0, 3, 4, 0, 0x4F]))
        #expect(try AndroidScrcpyControlMessage.uhidDestroy(id: 1).encoded() == Data([14, 0, 1]))
        #expect(throws: TrailError.self) {
            _ = try AndroidScrcpyControlMessage.uhidInput(id: 1, report: Data()).encoded()
        }
    }

    @Test("A chord is modifiers down, the key with them, the key up, then everything up")
    func chordReports() throws {
        let reports = try AndroidScrcpyUHIDKeyboard.reports(for: .enhancedNext)
        #expect(reports == [
            Data([0x08, 0, 0, 0, 0, 0, 0, 0]),
            Data([0x08, 0, 0x4F, 0, 0, 0, 0, 0]),
            Data([0x08, 0, 0, 0, 0, 0, 0, 0]),
            Data([0, 0, 0, 0, 0, 0, 0, 0]),
        ])
        let first = try AndroidScrcpyUHIDKeyboard.reports(for: .first)
        #expect(first[1] == Data([0x05, 0, 0x50, 0, 0, 0, 0, 0]))
        #expect(throws: TrailError.self) { _ = try AndroidScrcpyUHIDKeyboard.modifierBit("Hyper") }
        #expect(throws: TrailError.self) { _ = try AndroidScrcpyUHIDKeyboard.usage("F13") }
    }

    @Test("The keyboard is plugged once per control connection, before the first chord")
    func keyboardOncePerChannel() async throws {
        let hub = ChannelHub()
        let driver = AndroidScrcpyInputDriver(
            streamHub: hub,
            geometry: { throw TrailError(code: .internal, message: "No geometry is read for keys.") },
            clock: ImmediateClock()
        )
        let keyboards = AndroidScrcpyUHIDKeyboardChannels()
        try await driver.sendTalkBackShortcut(.next, keyboards: keyboards)
        try await driver.sendTalkBackShortcut(.previous, keyboards: keyboards)
        hub.channel.withLock { $0 = 2 }
        try await driver.sendTalkBackShortcut(.next, keyboards: keyboards)

        let types = hub.messages.map { $0.first }
        #expect(types == [12, 13, 13, 13, 13, 13, 13, 13, 13, 12, 13, 13, 13, 13])
    }
}

private final class ChannelHub: AndroidScreenStreamHubbing {
    private final class Log: Sendable {
        let sent = Mutex<[Data]>([])
    }

    let channel = Mutex<UInt64>(1)
    private let log = Log()
    var messages: [Data] { log.sent.withLock { $0 } }

    func openScreenStream(geometry _: ScreenGeometry) throws -> any PlatformScreenStreamSubscription {
        throw TrailError(code: .capabilityUnavailable, message: "No stream in this test.")
    }

    func openVisualObservation(geometry _: ScreenGeometry) throws -> any PlatformVisualObservationSubscription {
        throw TrailError(code: .capabilityUnavailable, message: "No visual observation in this test.")
    }

    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
    func recoverAbsence(guestSerial _: String?) async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }

    func controlTarget(
        declaredGeometry _: @Sendable () async throws -> ScreenGeometry
    ) async throws -> AndroidStreamControlTarget {
        AndroidStreamControlTarget(
            videoPixelSize: try ScreenPixelSize(width: 720, height: 1_600),
            channel: channel.withLock { $0 },
            send: { [log] messages in log.sent.withLock { $0.append(contentsOf: messages) } }
        )
    }
}

private struct ImmediateClock: RuntimeClock {
    func now() -> UInt64 { 0 }
    func sleep(untilMonotonicNanoseconds _: UInt64) async throws {}
}

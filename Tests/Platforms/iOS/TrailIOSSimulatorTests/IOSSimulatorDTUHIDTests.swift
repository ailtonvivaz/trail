import CoreGraphics
import Synchronization
import Testing
import TrailRuntime
import XPC
@testable import TrailIOSSimulator

@Suite("iOS Simulator dtuhidd transport")
struct IOSSimulatorDTUHIDTests {
    @Test("A touch carries the digitizer envelope with uint64 phase and double coordinates")
    func touchWireShape() throws {
        let message = IOSSimulatorDTUHIDWire.touch(x: 0.25, y: 0.75, phase: .position)

        #expect(string(message, "messageType") == "IndigoDigitizerEvent")
        #expect(string(message, "featureIdentifier") == IOSSimulatorDTUHIDWire.digitizerService)
        #expect(xpc_dictionary_get_bool(message, "isBarrier") == false)
        let payload = try #require(xpc_dictionary_get_value(message, "payload"))
        #expect(xpc_dictionary_get_uint64(payload, "eventType") == 1)
        #expect(xpc_dictionary_get_uint64(payload, "target") == 0)
        let point = try #require(xpc_dictionary_get_value(payload, "pointOne"))
        #expect(xpc_get_type(try #require(xpc_dictionary_get_value(point, "x"))) == XPC_TYPE_DOUBLE)
        #expect(xpc_dictionary_get_double(point, "x") == 0.25)
        #expect(xpc_dictionary_get_double(point, "y") == 0.75)
        #expect(xpc_dictionary_get_value(payload, "pointTwo") == nil)
    }

    @Test("Home is the Consumer Menu usage with a one-based button state")
    func homeWireShape() throws {
        let message = IOSSimulatorDTUHIDWire.button(.home, state: .down)

        #expect(string(message, "messageType") == "IndigoButtonEvent")
        let payload = try #require(xpc_dictionary_get_value(message, "payload"))
        #expect(xpc_dictionary_get_uint64(payload, "usagePage") == 0x0C)
        #expect(xpc_dictionary_get_uint64(payload, "usageCode") == 0x40)
        #expect(xpc_dictionary_get_uint64(payload, "state") == 1)
        #expect(IOSSimulatorDTUHIDWire.ButtonState.up.rawValue == 2)
    }

    @Test("The liveness probe is a barrier key event the guest never sees")
    func livenessProbeShape() throws {
        let message = IOSSimulatorDTUHIDWire.livenessProbe()

        #expect(string(message, "messageType") == "IndigoKeyboardButtonEvent")
        #expect(xpc_dictionary_get_bool(message, "isBarrier"))
        let payload = try #require(xpc_dictionary_get_value(message, "payload"))
        #expect(xpc_dictionary_get_uint64(payload, "usageCode") == 0)
    }

    @Test("Activation proves liveness once and is free while the peer stays")
    func activatesOnce() async throws {
        let channel = FakeDTUHIDChannel(failures: 0)
        let connection = IOSSimulatorDTUHIDConnection(channel: channel, timing: .fast)

        try await connection.activateIfNeeded()
        try await connection.activateIfNeeded()

        #expect(channel.requests == 1)
    }

    @Test("each released chord needs a fresh reply from the active guest")
    func keyReleaseBarrier() async throws {
        let channel = FakeDTUHIDChannel(failures: 0)
        let connection = IOSSimulatorDTUHIDConnection(channel: channel, timing: .fast)
        try await connection.activateIfNeeded()
        try await connection.confirmKeyRelease()
        try await connection.confirmKeyRelease()
        #expect(channel.requests == 3)
        channel.interrupt()
        let error = await #expect(throws: TrailError.self) {
            try await connection.confirmKeyRelease()
        }
        #expect(error?.code == .actionOutcomeUnknown)
        #expect(channel.requests == 3)
    }

    @Test("a missing reply after key-up is uncertain without another probe or key")
    func lostKeyReleaseReply() async {
        let channel = FakeDTUHIDChannel(failures: 1)
        channel.markActivated()
        let connection = IOSSimulatorDTUHIDConnection(channel: channel, timing: .fast)
        let error = await #expect(throws: TrailError.self) {
            try await connection.confirmKeyRelease()
        }
        #expect(error?.code == .actionOutcomeUnknown)
        #expect(channel.requests == 1)
    }

    @Test("A peer that went away is re-proven before the next event")
    func reactivatesAfterInterruption() async throws {
        let channel = FakeDTUHIDChannel(failures: 0)
        let connection = IOSSimulatorDTUHIDConnection(channel: channel, timing: .fast)

        try await connection.activateIfNeeded()
        channel.interrupt()
        try await connection.activateIfNeeded()

        #expect(channel.requests == 2)
    }

    @Test("An unanswered probe is retried, then reported as not ready")
    func retriesThenFails() async throws {
        let recovering = FakeDTUHIDChannel(failures: 2)
        try await IOSSimulatorDTUHIDConnection(channel: recovering, timing: .fast).activateIfNeeded()
        #expect(recovering.requests == 3)

        let dead = FakeDTUHIDChannel(failures: .max)
        await #expect {
            try await IOSSimulatorDTUHIDConnection(channel: dead, timing: .fast).activateIfNeeded()
        } throws: { error in
            (error as? TrailError)?.code == .deviceNotReady
                && (error as? TrailError)?.details.contains(where: { $0.value == "dtuhidd_unresponsive" }) == true
        }
        #expect(dead.requests == 3)
    }

    @Test("A touch names its touchscreen target")
    func touchCarriesTarget() throws {
        let message = IOSSimulatorDTUHIDWire.touch(x: 0.5, y: 0.5, phase: .start, target: 3)
        let payload = try #require(xpc_dictionary_get_value(message, "payload"))
        #expect(xpc_dictionary_get_uint64(payload, "target") == 3)
        #expect(xpc_dictionary_get_uint64(payload, "eventType") == 0)
    }

    @Test("A contact starting on a screen edge carries its edge bits, others none")
    func touchCarriesEdge() throws {
        typealias Edge = IOSSimulatorDTUHIDWire.Edge
        // Measured on the iPhone Duo (iOS 27.2): an unmarked bottom swipe stays in the app,
        // a bottom-marked one goes Home.
        #expect(Edge(startingAt: CGPoint(x: 0.5, y: 0.995)) == .bottom)
        #expect(Edge(startingAt: CGPoint(x: 0.5, y: 0.005)) == .top)
        #expect(Edge(startingAt: CGPoint(x: 0.005, y: 0.5)) == .left)
        #expect(Edge(startingAt: CGPoint(x: 0.995, y: 0.995)) == [.right, .bottom])
        #expect(Edge(startingAt: CGPoint(x: 0.5, y: 0.95)) == [])
        let message = IOSSimulatorDTUHIDWire.touch(x: 0.5, y: 0.995, phase: .start, edge: .bottom)
        let payload = try #require(xpc_dictionary_get_value(message, "payload"))
        #expect(xpc_dictionary_get_uint64(payload, "edge") == 0x01)
    }

    @Test("The touchscreen listing asks for connected services")
    func connectedServicesRequestShape() throws {
        let message = IOSSimulatorTouchscreenWire.connectedServicesRequest()
        #expect(xpc_dictionary_get_bool(message, "isBarrier") == false)
        let payload = try #require(xpc_dictionary_get_value(message, "payload"))
        let request = try #require(xpc_dictionary_get_value(payload, "connectedServices"))
        #expect(xpc_get_type(request) == XPC_TYPE_DICTIONARY)
    }

    @Test("Touchscreen targets are the listed digitizer services' screen IDs")
    func parsesDuoTouchscreens() throws {
        let targets = try IOSSimulatorTouchscreenWire.targets(from: Self.duoListing())
        #expect(targets == [1, 3, 5])
    }

    @Test("A touchscreen outside the explicit namespace or listed twice is malformed")
    func rejectsMalformedListings() throws {
        for reply in [
            Self.listing([Self.touchscreen(serviceID: 0x100)]),
            Self.listing([Self.touchscreen(serviceID: 0x203)]),
            Self.listing([Self.touchscreen(serviceID: 0x103), Self.touchscreen(serviceID: 0x103)]),
            xpc_dictionary_create(nil, nil, 0),
        ] {
            #expect(throws: TrailError.self) {
                _ = try IOSSimulatorTouchscreenWire.targets(from: reply)
            }
        }
        #expect(IOSSimulatorTouchscreenWire.target(screenID: 0) == nil)
        #expect(IOSSimulatorTouchscreenWire.target(screenID: 0x100) == nil)
        #expect(IOSSimulatorTouchscreenWire.target(screenID: 3) == 3)
    }

    @Test("A listed panel resolves from the cached listing")
    func resolvesFromCache() async throws {
        let channel = FakeDTUHIDChannel(failures: 0, replies: [Self.duoListing()])
        let directory = IOSSimulatorTouchscreenDirectory(channel: channel, timeoutNanoseconds: 1_000_000)

        try await directory.prepare()
        #expect(try await directory.target(screenID: 3) == 3)
        #expect(try await directory.target(screenID: 1) == 1)

        #expect(channel.requests == 1)
    }

    @Test("A panel missing from the listing re-lists once, then fails typed")
    func relistsMissingPanel() async throws {
        let late = FakeDTUHIDChannel(failures: 0, replies: [
            Self.listing([Self.touchscreen(serviceID: 0x101)]),
            Self.duoListing(),
        ])
        let directory = IOSSimulatorTouchscreenDirectory(channel: late, timeoutNanoseconds: 1_000_000)
        try await directory.prepare()
        #expect(try await directory.target(screenID: 3) == 3)
        #expect(late.requests == 2)

        let absent = FakeDTUHIDChannel(failures: 0, replies: [
            Self.listing([Self.touchscreen(serviceID: 0x101)]),
        ])
        let missing = IOSSimulatorTouchscreenDirectory(channel: absent, timeoutNanoseconds: 1_000_000)
        await #expect {
            _ = try await missing.target(screenID: 3)
        } throws: { error in
            (error as? TrailError)?.code == .deviceNotReady
                && (error as? TrailError)?.details.contains(where: { $0.value == "touchscreen_unlisted" }) == true
        }
        #expect(absent.requests == 1)
    }

    private static func duoListing() -> xpc_object_t {
        let keyboard = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(keyboard, "PrimaryUsagePage", 0x01)
        xpc_dictionary_set_uint64(keyboard, "PrimaryUsage", 0x06)
        xpc_dictionary_set_uint64(keyboard, "_ServiceID", 0x200)
        return listing([
            keyboard,
            touchscreen(serviceID: 0x101),
            touchscreen(serviceID: 0x103),
            touchscreen(serviceID: 0x105),
        ])
    }

    private static func touchscreen(serviceID: UInt64) -> xpc_object_t {
        let service = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(service, "PrimaryUsagePage", 0x0D)
        xpc_dictionary_set_uint64(service, "PrimaryUsage", 0x04)
        xpc_dictionary_set_uint64(service, "_ServiceID", serviceID)
        xpc_dictionary_set_string(service, "displayUUID", "display-\(serviceID)")
        return service
    }

    private static func listing(_ services: [xpc_object_t]) -> xpc_object_t {
        let array = xpc_array_create(nil, 0)
        for service in services { xpc_array_append_value(array, service) }
        let reply = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_value(reply, "connectedServices", array)
        return reply
    }

    private func string(_ message: xpc_object_t, _ key: String) -> String? {
        xpc_dictionary_get_string(message, key).map { String(cString: $0) }
    }
}

private extension IOSSimulatorDTUHIDConnection.Timing {
    static let fast = IOSSimulatorDTUHIDConnection.Timing(
        livenessTimeoutNanoseconds: 1_000_000,
        activationTailNanoseconds: 0,
        retryBackoffNanoseconds: 0,
        attempts: 3
    )
}

private final class FakeDTUHIDChannel: IOSSimulatorDTUHIDChannel, @unchecked Sendable {
    private struct State {
        var failuresLeft: Int
        var requests = 0
        var activated = false
    }

    private let state: Mutex<State>
    // SAFETY: written once at init; the XPC fixtures are only read afterwards.
    private let replies: [xpc_object_t]

    init(failures: Int, replies: [xpc_object_t] = []) {
        state = Mutex(State(failuresLeft: failures))
        self.replies = replies
    }

    var requests: Int { state.withLock { $0.requests } }

    func interrupt() {
        state.withLock { $0.activated = false }
    }

    func send(_ message: xpc_object_t) throws {}

    func sendBarrier() async {}

    func request<Reply: Sendable>(
        _ message: xpc_object_t,
        timeoutNanoseconds: UInt64,
        decode: @escaping @Sendable (xpc_object_t) throws -> Reply
    ) async throws -> Reply {
        let (fails, index) = state.withLock { state -> (Bool, Int) in
            state.requests += 1
            guard state.failuresLeft > 0 else { return (false, state.requests - 1) }
            state.failuresLeft -= 1
            return (true, state.requests - 1)
        }
        if fails {
            throw TrailError(code: .timeout, message: "No reply.", retryable: true)
        }
        return try decode(replies.isEmpty ? xpc_dictionary_create(nil, nil, 0) : replies[min(index, replies.count - 1)])
    }

    var needsReactivation: Bool { state.withLock { !$0.activated } }

    func markActivated() {
        state.withLock { $0.activated = true }
    }

    func cancel() {}
}

import Darwin
import Dispatch
import Foundation
import ObjectiveC
import Synchronization
import TrailRuntime
import XPC

/// Wire vocabulary of the guest `dtuhidd` digitizer service (Xcode 27 / CoreSimulator ≥ 1155.4).
///
/// From that CoreSimulator the guest drops legacy Indigo button and keyboard messages on every
/// boot, and legacy touch is unreliable, so `dtuhidd` — the CoreDevice HID path Device Hub itself
/// uses — is the input transport. Each event is a plain XPC dictionary: a `messageType`
/// discriminator, the `featureIdentifier` (the service name), an `isBarrier` flag and a typed
/// `payload`. Enumerations ride as `uint64`, coordinates as `double`, normalized top-left `0...1`.
/// Shapes derived from idb's `FBSimulatorControl/HID/DTUHIDModels.swift` (MIT, Meta).
enum IOSSimulatorDTUHIDWire {
    static let digitizerService = "com.apple.coredevice.feature.remote.hid.digitizer"

    enum ContactPhase: UInt64, Sendable {
        case start = 0
        case position = 1
        case end = 2
    }

    /// `HIDButtonState` is 1-based: `0` is rejected at decode.
    enum ButtonState: UInt64, Sendable {
        case down = 1
        case up = 2
    }

    /// HID Consumer-page (0x0C) usage of a hardware button.
    struct ConsumerButton: Sendable, Equatable {
        let page: UInt64
        let code: UInt64

        /// Consumer "Menu": SpringBoard's Home on every iPhone, Face ID models included.
        static let home = ConsumerButton(page: 0x0C, code: 0x40)
    }

    /// Screen edges a contact begins on, in the DTU wire's bit layout. Which edges a contact starts on is
    /// the shared `ScreenEdges` rule (the physical iPhone uses the same one).
    struct Edge: OptionSet, Sendable, Equatable {
        let rawValue: UInt64

        static let bottom = Edge(rawValue: 0x01)
        static let left = Edge(rawValue: 0x02)
        static let right = Edge(rawValue: 0x04)
        static let top = Edge(rawValue: 0x08)

        init(rawValue: UInt64) { self.rawValue = rawValue }

        /// `point` is normalized in the digitizer's native space.
        init(startingAt point: CGPoint) {
            let edges = ScreenEdges(startingAtX: Double(point.x), y: Double(point.y))
            var edge: Edge = []
            if edges.contains(.bottom) { edge.insert(.bottom) }
            if edges.contains(.top) { edge.insert(.top) }
            if edges.contains(.left) { edge.insert(.left) }
            if edges.contains(.right) { edge.insert(.right) }
            self = edge
        }
    }

    static func touch(
        x: Double,
        y: Double,
        phase: ContactPhase,
        edge: Edge = [],
        target: UInt64 = 0
    ) -> xpc_object_t {
        let point = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_double(point, "x", x)
        xpc_dictionary_set_double(point, "y", y)
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_value(payload, "pointOne", point)
        xpc_dictionary_set_uint64(payload, "eventType", phase.rawValue)
        xpc_dictionary_set_uint64(payload, "edge", edge.rawValue)
        xpc_dictionary_set_uint64(payload, "target", target)
        return envelope("IndigoDigitizerEvent", payload: payload)
    }

    static func button(_ button: ConsumerButton, state: ButtonState) -> xpc_object_t {
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(payload, "usagePage", button.page)
        xpc_dictionary_set_uint64(payload, "usageCode", button.code)
        xpc_dictionary_set_uint64(payload, "state", state.rawValue)
        return envelope("IndigoButtonEvent", payload: payload)
    }

    static func key(usage: UInt64, state: ButtonState, isBarrier: Bool = false) -> xpc_object_t {
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(payload, "usageCode", usage)
        xpc_dictionary_set_uint64(payload, "state", state.rawValue)
        return envelope("IndigoKeyboardButtonEvent", payload: payload, isBarrier: isBarrier)
    }

    /// Usage `0` ("no event indicated") as a barrier: the daemon answers and the guest sees nothing.
    static func livenessProbe() -> xpc_object_t {
        key(usage: 0, state: .up, isBarrier: true)
    }

    private static func envelope(
        _ messageType: String,
        payload: xpc_object_t,
        isBarrier: Bool = false
    ) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, "messageType", messageType)
        xpc_dictionary_set_bool(message, "isBarrier", isBarrier)
        xpc_dictionary_set_string(message, "featureIdentifier", digitizerService)
        xpc_dictionary_set_value(message, "payload", payload)
        return message
    }
}

/// One XPC connection into a simulator, as the DTUHID transport uses it. Injectable so the
/// liveness, reactivation and touchscreen-listing policies are testable without a guest.
protocol IOSSimulatorDTUHIDChannel: Sendable {
    func send(_ message: xpc_object_t) throws
    /// Resolves once XPC has handed every earlier message to the peer's port.
    func sendBarrier() async
    /// Sends `message` and decodes the peer's reply on the connection queue.
    func request<Reply: Sendable>(
        _ message: xpc_object_t,
        timeoutNanoseconds: UInt64,
        decode: @escaping @Sendable (xpc_object_t) throws -> Reply
    ) async throws -> Reply
    /// True once the peer went away since the last successful liveness reply.
    var needsReactivation: Bool { get }
    func markActivated()
    func cancel()
}

extension IOSSimulatorDTUHIDChannel {
    /// A request whose reply only proves the peer answered.
    func request(_ message: xpc_object_t, timeoutNanoseconds: UInt64) async throws {
        try await request(message, timeoutNanoseconds: timeoutNanoseconds) { _ in () }
    }
}

/// Host connection to the guest `dtuhidd` digitizer service, held for the life of a Session.
///
/// `dtuhidd` creates its virtual HID services per peer (~0.4 s) and resets them the instant the
/// host peer disconnects, so a short-lived client loses its events (sim-use
/// `001-dtuhidd-short-lived-clients`). A persistent connection pays that once, in `prepare`, and
/// sends later events one way, with a guest barrier between key chords. The reply is the only
/// proof a daemon is behind the port: launchd vends a port for a demand-launched job that cannot
/// run, and sends to it report no error.
final class IOSSimulatorDTUHIDConnection: Sendable {
    struct Timing: Sendable {
        /// Covers the demand launch of `dtuhidd` on the first send.
        var livenessTimeoutNanoseconds: UInt64 = 4_000_000_000
        /// Device-open after the peer activated; paid once so later events are never dropped.
        var activationTailNanoseconds: UInt64 = 200_000_000
        /// `dtuhidd` declares a 10 s minimum runtime: launchd throttles an early-aborted respawn.
        var retryBackoffNanoseconds: UInt64 = 4_000_000_000
        var attempts = 5
    }

    private let channel: any IOSSimulatorDTUHIDChannel
    private let timing: Timing

    init(channel: any IOSSimulatorDTUHIDChannel, timing: Timing = .init()) {
        self.channel = channel
        self.timing = timing
    }

    /// Proves a live, activated `dtuhidd` before the first event, and again after the peer went
    /// away (its services were reset). Retried because `dtuhidd` aborts when it starts before the
    /// guest has a display, leaving a throttled job whose port swallows every send.
    func activateIfNeeded() async throws {
        guard channel.needsReactivation else { return }
        var lastError: (any Error)?
        for attempt in 1 ... max(1, timing.attempts) {
            do {
                try await channel.request(
                    IOSSimulatorDTUHIDWire.livenessProbe(),
                    timeoutNanoseconds: timing.livenessTimeoutNanoseconds
                )
                try await Task.sleep(nanoseconds: timing.activationTailNanoseconds)
                channel.markActivated()
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                IOSSimulatorLog.runtime.debug(
                    "dtuhidd liveness attempt \(attempt, privacy: .public) failed; cause=\(error: error)"
                )
                guard attempt < timing.attempts else { break }
                try await Task.sleep(nanoseconds: timing.retryBackoffNanoseconds)
            }
        }
        throw TrailError(
            code: .deviceNotReady,
            message: "The iOS Simulator HID service did not answer.",
            retryable: true,
            details: [
                .init(key: "cause", value: "dtuhidd_unresponsive"),
                .init(key: "underlying", value: lastError.map { String(describing: type(of: $0)) } ?? "none"),
            ]
        )
    }

    func send(_ message: xpc_object_t) throws {
        try channel.send(message)
    }

    func sendBarrier() async {
        await channel.sendBarrier()
    }

    /// The host's send barrier can complete while the guest is still draining earlier key
    /// events. Start the inter-key delay only after the same guest has answered. The key is
    /// already up, so a slow reply cannot extend the press or trigger auto-repeat.
    func confirmKeyRelease() async throws {
        do {
            guard !channel.needsReactivation else { throw Self.interruptedPeer }
            try await channel.request(
                IOSSimulatorDTUHIDWire.livenessProbe(),
                timeoutNanoseconds: timing.livenessTimeoutNanoseconds
            )
            guard !channel.needsReactivation else { throw Self.interruptedPeer }
        } catch {
            // The chord has already gone out. Do not retry on a new peer.
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
    }

    private static var interruptedPeer: TrailError {
        TrailError(code: .deviceNotReady, message: "The iOS Simulator HID connection was interrupted.")
    }

    func close() {
        channel.cancel()
    }
}

/// Live channel: the guest service's Mach port from `-[SimDevice lookup:error:]`, wrapped by the
/// private `xpc_endpoint_create_mach_port_4sim` and marked simulator-to-host with
/// `xpc_connection_enable_sim2host_4sim` (without which the service sees the peer but never a
/// payload). Recipe from idb `FBSimulatorControl/XPC/SimulatorXPCConnection.swift` (MIT, Meta).
final class IOSSimulatorXPCChannel: IOSSimulatorDTUHIDChannel, @unchecked Sendable {
    private typealias EndpointFromPort = @convention(c) (mach_port_t, UInt64, UInt64) -> Unmanaged<AnyObject>?
    private typealias ConnectionFromEndpoint = @convention(c) (xpc_object_t) -> Unmanaged<AnyObject>?
    private typealias EnableSim2Host = @convention(c) (xpc_connection_t) -> Void

    private struct State {
        var activated = false
        var invalidated = false
    }

    /// Shared with the connection's event handler, which outlives no one but must not retain self.
    private final class LockedState: Sendable {
        let mutex = Mutex(State())

        func withLock<T>(_ body: (inout State) -> T) -> T {
            mutex.withLock { body(&$0) }
        }
    }

    // SAFETY: XPC connections support concurrent sends and cancellation; `state` is locked.
    private let connection: xpc_connection_t
    private let queue: DispatchQueue
    private let state = LockedState()

    static func connect(device: NSObject, service: String, label: String) throws -> IOSSimulatorXPCChannel {
        guard let endpointSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_endpoint_create_mach_port_4sim"),
              let connectionSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_connection_create_from_endpoint"),
              let sim2HostSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_connection_enable_sim2host_4sim")
        else {
            throw TrailError(
                code: .inputUnsupported,
                message: "This macOS does not expose the simulator XPC endpoint symbols."
            )
        }
        let port = try lookup(service, on: device)
        let endpointFromPort = unsafeBitCast(endpointSymbol, to: EndpointFromPort.self)
        let connectionFromEndpoint = unsafeBitCast(connectionSymbol, to: ConnectionFromEndpoint.self)
        let enableSim2Host = unsafeBitCast(sim2HostSymbol, to: EnableSim2Host.self)
        // Both create functions return +1; the endpoint consumes the lookup's send right.
        guard let endpoint = endpointFromPort(port, 0, 0)?.takeRetainedValue() as? xpc_object_t,
              let connection = connectionFromEndpoint(endpoint)?.takeRetainedValue() as? xpc_connection_t
        else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator HID connection could not be created.",
                retryable: true
            )
        }
        enableSim2Host(connection)
        return IOSSimulatorXPCChannel(connection: connection, label: label)
    }

    private init(connection: xpc_connection_t, label: String) {
        self.connection = connection
        queue = DispatchQueue(label: label)
        xpc_connection_set_target_queue(connection, queue)
        xpc_connection_set_event_handler(connection) { [state] event in
            guard xpc_get_type(event) == XPC_TYPE_ERROR else { return }
            state.withLock { current in
                // XPC reconnects on the next send, but the daemon's services for this peer are gone.
                current.activated = false
                if event === XPC_ERROR_CONNECTION_INVALID { current.invalidated = true }
            }
            IOSSimulatorLog.runtime.debug(
                "dtuhidd connection event invalid=\(event === XPC_ERROR_CONNECTION_INVALID, privacy: .public)"
            )
        }
        xpc_connection_resume(connection)
    }

    var needsReactivation: Bool { state.withLock { !$0.activated } }

    func markActivated() {
        state.withLock { $0.activated = true }
    }

    func send(_ message: xpc_object_t) throws {
        guard !state.withLock({ $0.invalidated }) else { throw Self.invalidated() }
        xpc_connection_send_message(connection, message)
    }

    func sendBarrier() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            xpc_connection_send_barrier(connection) { continuation.resume() }
        }
    }

    func request<Reply: Sendable>(
        _ message: xpc_object_t,
        timeoutNanoseconds: UInt64,
        decode: @escaping @Sendable (xpc_object_t) throws -> Reply
    ) async throws -> Reply {
        guard !state.withLock({ $0.invalidated }) else { throw Self.invalidated() }
        let answer = OneShot<Reply>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Reply, any Error>) in
                answer.install(continuation)
                xpc_connection_send_message_with_reply(connection, message, queue) { reply in
                    if xpc_get_type(reply) == XPC_TYPE_ERROR {
                        answer.resolve(.failure(TrailError(
                            code: .deviceNotReady,
                            message: "The iOS Simulator HID service is unavailable.",
                            retryable: true
                        )))
                    } else {
                        answer.resolve(Result { try decode(reply) })
                    }
                }
                queue.asyncAfter(deadline: .now() + .nanoseconds(Int(min(timeoutNanoseconds, UInt64(Int.max))))) {
                    answer.resolve(.failure(TrailError(
                        code: .timeout,
                        message: "The iOS Simulator HID service did not reply in time.",
                        retryable: true
                    )))
                }
            }
        } onCancel: {
            answer.resolve(.failure(CancellationError()))
        }
    }

    func cancel() {
        state.withLock { $0.invalidated = true }
        xpc_connection_cancel(connection)
    }

    private static func invalidated() -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The iOS Simulator HID connection was invalidated.",
            retryable: true
        )
    }

    private static func lookup(_ service: String, on device: NSObject) throws -> mach_port_t {
        let selector = NSSelectorFromString("lookup:error:")
        guard device.responds(to: selector),
              let implementation = class_getMethodImplementation(Swift.type(of: device), selector)
        else {
            throw TrailError(
                code: .inputUnsupported,
                message: "CoreSimulator does not expose guest service lookup."
            )
        }
        typealias LookupFn = @convention(c) (
            AnyObject,
            Selector,
            NSString,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> mach_port_t
        var error: NSError?
        let port = unsafeBitCast(implementation, to: LookupFn.self)(
            device,
            selector,
            service as NSString,
            &error
        )
        guard port != mach_port_t(MACH_PORT_NULL) else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator HID service is not published yet.",
                retryable: true,
                details: [.init(key: "cause", value: error.map { "\($0.domain):\($0.code)" } ?? "unknown")]
            )
        }
        return port
    }

    /// First of reply, deadline or cancellation resumes the continuation; the rest are dropped.
    private final class OneShot<Value: Sendable>: Sendable {
        private let slot = Mutex<(continuation: CheckedContinuation<Value, any Error>?, result: Result<Value, any Error>?)>((nil, nil))

        func install(_ continuation: CheckedContinuation<Value, any Error>) {
            let early = slot.withLock { slot -> Result<Value, any Error>? in
                if let result = slot.result { return result }
                slot.continuation = continuation
                return nil
            }
            if let early { continuation.resume(with: early) }
        }

        func resolve(_ result: Result<Value, any Error>) {
            let continuation = slot.withLock { slot -> CheckedContinuation<Value, any Error>? in
                guard slot.result == nil else { return nil }
                slot.result = result
                defer { slot.continuation = nil }
                return slot.continuation
            }
            continuation?.resume(with: result)
        }
    }
}

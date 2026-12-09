import Darwin
import Dispatch
import Foundation
import ObjectiveC
import Synchronization
import TrailRuntime
import XPC

/// One host XPC connection to one guest CoreDevice feature service. Injectable so the client,
/// the stream bookkeeping and the writers are testable against an in-process peer.
protocol IOSCoreDeviceChannel: Sendable {
    /// Sends `message` and resolves with its reply, or throws on an XPC error, the deadline or
    /// task cancellation, whichever comes first.
    func request(_ message: xpc_object_t, timeoutNanoseconds: UInt64) async throws -> xpc_object_t
    /// Sends a message that expects no reply.
    func send(_ message: xpc_object_t) throws
    /// Sends `message` and hands every message the peer pushes back, then the final reply, to
    /// `events`. Used once per channel: a subscription owns its connection.
    func stream(_ message: xpc_object_t, events: @escaping @Sendable (IOSCoreDeviceStreamEvent) -> Void)
    /// Answers a pushed message, filled in by `fill`. Nothing happens for one that expects no reply.
    func reply(to message: xpc_object_t, _ fill: (xpc_object_t) -> Void)
    var isInvalidated: Bool { get }
    func cancel()
}

/// What a streaming request receives, in order: pushed messages, then exactly one terminal.
enum IOSCoreDeviceStreamEvent: @unchecked Sendable {
    // SAFETY: carried XPC objects are received messages, never mutated after delivery.
    case pushed(xpc_object_t)
    case finalReply(xpc_object_t)
    /// The connection failed or was interrupted: the provider's stream for this peer is gone.
    case connectionLost(interrupted: Bool)
}

/// Live channel into a simulator guest service, over the same host-to-simulator recipe the
/// `dtuhidd` transport uses: the service's Mach port from `-[SimDevice lookup:error:]`, wrapped by
/// `xpc_endpoint_create_mach_port_4sim` and marked with `xpc_connection_enable_sim2host_4sim`.
/// Recipe from idb `FBSimulatorControl/XPC/SimulatorXPCConnection.swift` (MIT, Meta).
///
/// Unlike the digitizer channel this one also routes peer-pushed messages, which the CoreDevice
/// stream actions (`displayinfoupdates`, `streamhingeangle`) deliver on the request's connection.
final class IOSCoreDeviceXPCConnection: IOSCoreDeviceChannel, @unchecked Sendable {
    private typealias EndpointFromPort = @convention(c) (mach_port_t, UInt64, UInt64) -> Unmanaged<AnyObject>?
    private typealias ConnectionFromEndpoint = @convention(c) (xpc_object_t) -> Unmanaged<AnyObject>?
    private typealias EnableSim2Host = @convention(c) (xpc_connection_t) -> Void

    private struct State {
        var invalidated = false
        var streamHandler: (@Sendable (IOSCoreDeviceStreamEvent) -> Void)?
    }

    /// Shared with the connection's handlers, which must not retain the connection object.
    private final class LockedState: Sendable {
        let mutex = Mutex(State())

        func withLock<T>(_ body: (inout State) -> T) -> T {
            mutex.withLock { body(&$0) }
        }
    }

    // SAFETY: XPC connections support concurrent sends and cancellation; `state` is locked.
    private let connection: xpc_connection_t
    private let queue: DispatchQueue
    private let service: String
    private let state = LockedState()

    /// Connects to `service` in the booted simulator `device` (a CoreSimulator `SimDevice`).
    static func connect(device: NSObject, service: String) throws -> IOSCoreDeviceXPCConnection {
        guard let endpointSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_endpoint_create_mach_port_4sim"),
              let connectionSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_connection_create_from_endpoint"),
              let sim2HostSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_connection_enable_sim2host_4sim")
        else {
            throw TrailError(
                code: .capabilityUnavailable,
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
                message: "The iOS Simulator CoreDevice connection could not be created.",
                retryable: true,
                details: [.init(key: "service", value: service)]
            )
        }
        enableSim2Host(connection)
        return IOSCoreDeviceXPCConnection(connection: connection, service: service)
    }

    /// Takes an unresumed connection; tests pass one to an in-process anonymous listener.
    init(connection: xpc_connection_t, service: String) {
        self.connection = connection
        self.service = service
        queue = DispatchQueue(label: "app.vivaz.trail.coredevice.\(service)")
        xpc_connection_set_target_queue(connection, queue)
        xpc_connection_set_event_handler(connection) { [state, service] event in
            if xpc_get_type(event) == XPC_TYPE_ERROR {
                let invalid = event === XPC_ERROR_CONNECTION_INVALID
                let handler = state.withLock { current in
                    if invalid { current.invalidated = true }
                    defer { current.streamHandler = nil }
                    return current.streamHandler
                }
                IOSSimulatorLog.runtime.debug(
                    "CoreDevice connection event service=\(service, privacy: .private) invalid=\(invalid, privacy: .public)"
                )
                handler?(.connectionLost(interrupted: !invalid))
                return
            }
            guard let handler = state.withLock({ $0.streamHandler }) else {
                IOSSimulatorLog.runtime.debug(
                    "CoreDevice pushed a message outside a stream; service=\(service, privacy: .private)"
                )
                return
            }
            handler(.pushed(event))
        }
        xpc_connection_resume(connection)
    }

    var isInvalidated: Bool { state.withLock { $0.invalidated } }

    func send(_ message: xpc_object_t) throws {
        guard !isInvalidated else { throw invalidated() }
        xpc_connection_send_message(connection, message)
    }

    func request(_ message: xpc_object_t, timeoutNanoseconds: UInt64) async throws -> xpc_object_t {
        guard !isInvalidated else { throw invalidated() }
        let answer = IOSCoreDeviceOneShot<IOSXPCReply>()
        let service = service
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                answer.install(continuation)
                xpc_connection_send_message_with_reply(connection, message, queue) { [state] reply in
                    guard xpc_get_type(reply) == XPC_TYPE_ERROR else {
                        answer.resolve(.success(IOSXPCReply(object: reply)))
                        return
                    }
                    if reply === XPC_ERROR_CONNECTION_INVALID {
                        state.withLock { $0.invalidated = true }
                    }
                    answer.resolve(.failure(TrailError(
                        code: .deviceNotReady,
                        message: "The iOS Simulator CoreDevice service is unavailable.",
                        retryable: true,
                        details: [.init(key: "service", value: service)]
                    )))
                }
                queue.asyncAfter(deadline: .now() + .nanoseconds(Int(min(timeoutNanoseconds, UInt64(Int.max))))) {
                    answer.resolve(.failure(TrailError(
                        code: .timeout,
                        message: "The iOS Simulator CoreDevice service did not reply in time.",
                        retryable: true,
                        details: [.init(key: "service", value: service)]
                    )))
                }
            }
        } onCancel: {
            answer.resolve(.failure(CancellationError()))
        }.object
    }

    func stream(_ message: xpc_object_t, events: @escaping @Sendable (IOSCoreDeviceStreamEvent) -> Void) {
        let accepted = state.withLock { current -> Bool in
            guard !current.invalidated, current.streamHandler == nil else { return false }
            current.streamHandler = events
            return true
        }
        guard accepted else {
            events(.connectionLost(interrupted: false))
            return
        }
        xpc_connection_send_message_with_reply(connection, message, queue) { [state] reply in
            let handler = state.withLock { current in
                defer { current.streamHandler = nil }
                return current.streamHandler
            }
            if xpc_get_type(reply) == XPC_TYPE_ERROR {
                handler?(.connectionLost(interrupted: reply === XPC_ERROR_CONNECTION_INTERRUPTED))
            } else {
                handler?(.finalReply(reply))
            }
        }
    }

    func reply(to message: xpc_object_t, _ fill: (xpc_object_t) -> Void) {
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY, let reply = xpc_dictionary_create_reply(message) else {
            return
        }
        fill(reply)
        xpc_connection_send_message(connection, reply)
    }

    func cancel() {
        state.withLock { current in
            current.invalidated = true
            current.streamHandler = nil
        }
        xpc_connection_cancel(connection)
    }

    private func invalidated() -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The iOS Simulator CoreDevice connection was invalidated.",
            retryable: true,
            details: [.init(key: "service", value: service)]
        )
    }

    private static func lookup(_ service: String, on device: NSObject) throws -> mach_port_t {
        let selector = NSSelectorFromString("lookup:error:")
        guard device.responds(to: selector),
              let implementation = class_getMethodImplementation(Swift.type(of: device), selector)
        else {
            throw TrailError(
                code: .capabilityUnavailable,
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
            // A runtime that never vends the feature and a guest still booting look alike here.
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator does not publish this CoreDevice service.",
                retryable: true,
                details: [
                    .init(key: "service", value: service),
                    .init(key: "cause", value: error.map { "\($0.domain):\($0.code)" } ?? "unknown"),
                ]
            )
        }
        return port
    }
}

/// An XPC message crossing a task boundary: a received reply, or a built message about to be sent.
struct IOSXPCReply: @unchecked Sendable {
    // SAFETY: never mutated once wrapped.
    let object: xpc_object_t
}

/// First of reply, deadline or cancellation resumes the continuation; the rest are dropped.
final class IOSCoreDeviceOneShot<Value: Sendable>: Sendable {
    private struct Slot {
        var continuation: CheckedContinuation<Value, any Error>?
        var result: Result<Value, any Error>?
    }

    private let slot = Mutex(Slot())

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

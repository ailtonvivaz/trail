import Foundation
import ObjectiveC
import Synchronization
import TrailRuntime

/// One explicit choice of the simulator's input on the Mac: the Mac's default input, or a fixed
/// device such as Trail Microphone. Retain this object through teardown, including a retry if
/// restoring the input that was there before fails.
public final class IOSSimulatorAudioRoute: Sendable {
    public struct Selection: Sendable, Equatable {
        public let inputUID: String
        /// The Mac's default input, when it has one.
        public let defaultInputUID: String?

        public var followsSystemDefault: Bool { inputUID == systemDefault }
    }

    /// What the simulator reads as its microphone.
    public enum Input: Sendable, Equatable {
        /// The Mac's default input, following it when it changes.
        case host
        /// One Mac audio device, by its unique ID.
        case device(uid: String)

        var uid: String {
            switch self {
            case .host: systemDefault
            case let .device(uid): uid
            }
        }
    }

    static let systemDefault = "__sim__hostUseSystemDefaultDeviceUID"

    /// The `reason` detail of the error when the simulator does not offer the requested input.

    public static let inputNotOffered = "input_not_offered"

    private let connection: Connection

    public convenience init(udid: String) {
        self.init { try CoreSimulatorAudioPort(udid: udid) }
    }

    init(
        deadlineSleep: @escaping TrailDeadlineSleep = sleepForTrailDeadline,
        open: @escaping @Sendable () throws -> any IOSSimulatorAudioPort
    ) {
        connection = Connection(open: open, deadlineSleep: deadlineSleep)
    }

    public func read() async throws -> Selection {
        try await connection.request("read") { try await $0.read() }
    }

    /// An external input selection ends ownership even if the same input is selected again
    /// before the next read. The default device can disappear while the guest still follows System.
    public func ownsSelection() async throws -> Bool {
        try await connection.request("ownership") { try await $0.ownsSelection() }
    }

    /// Selects an input and keeps the one that was there before for `restore`. Selecting
    /// another input later keeps that original. The callback signals that the caller should
    /// read the route again. It may also fire for the selection itself.
    public func select(_ input: Input, onChange: @escaping @Sendable () -> Void = {}) async throws -> Selection {
        try await connection.request("select") { try await $0.select(input.uid, onChange: onChange) }
    }

    public func selectHost(onChange: @escaping @Sendable () -> Void = {}) async throws -> Selection {
        try await select(.host, onChange: onChange)
    }

    /// Returns false if no change was needed or someone else selected a different input.
    @discardableResult
    public func restore() async throws -> Bool {
        try await connection.request("restore") { try await $0.restore() }
    }

    // The proxy can report several choices before the actor gets to read the latest UID.
    // Record a competing choice on the callback thread, scoped to this observation only.
    private final class Ownership: Sendable {
        private enum State {
            /// `replaced` is the previous selection while a change to `selected` is in flight.
            case active(selected: String, replaced: String?)
            case restoring(to: String, from: String)
            case lost
        }

        private let state: Mutex<State>

        init(selected: String) {
            state = Mutex(.active(selected: selected, replaced: nil))
        }

        var retained: Bool {
            state.withLock {
                if case .lost = $0 { return false }
                return true
            }
        }

        func record(_ input: String?) -> Bool {
            state.withLock { state in
                guard let input, !input.isEmpty else { return true }
                switch state {
                case .lost:
                    return false
                case let .active(selected, replaced):
                    if input == selected || input == replaced { return true }
                case let .restoring(target, selected):
                    if input == selected { return true }
                    if input == target { return false }
                }
                state = .lost
                return true
            }
        }

        func change(to input: String) -> Bool {
            state.withLock { state in
                guard case let .active(selected, _) = state else { return false }
                state = .active(selected: input, replaced: selected)
                return true
            }
        }

        func settle() {
            state.withLock { state in
                if case let .active(selected, _) = state { state = .active(selected: selected, replaced: nil) }
            }
        }

        func beginRestore(to input: String) -> Bool {
            state.withLock { state in
                guard case let .active(selected, _) = state else { return false }
                state = .restoring(to: input, from: selected)
                return true
            }
        }

        func endRestore() {
            state.withLock { state in
                if case let .restoring(_, selected) = state { state = .active(selected: selected, replaced: nil) }
            }
        }

        func release() {
            state.withLock { $0 = .lost }
        }
    }

    // Synchronous CoreSimulator lookups and forwarded property reads can wait for IPC. Keep
    // them off Swift's cooperative pool and keep the descriptor on one queue for its lifetime.
    private actor Connection {
        private let queue = DispatchSerialQueue(label: "dev.trail.ios-simulator.audio-input")
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

        private let open: @Sendable () throws -> any IOSSimulatorAudioPort
        private let deadlineSleep: TrailDeadlineSleep
        private var port: (any IOSSimulatorAudioPort)?
        private var ownership: Ownership?
        /// The input this route selected.
        private var target: String?
        /// The input before the first selection, for restore.
        private var original: String?
        /// The input a selection in flight replaces.
        private var pendingFrom: String?
        private var changing = false
        private var pendingSelection: UUID?
        private var restoreRequested = false

        init(
            open: @escaping @Sendable () throws -> any IOSSimulatorAudioPort,
            deadlineSleep: @escaping TrailDeadlineSleep
        ) {
            self.open = open
            self.deadlineSleep = deadlineSleep
        }

        nonisolated func request<Value: Sendable>(
            _ operation: String,
            _ body: @escaping @Sendable (Connection) async throws -> Value
        ) async throws -> Value {
            try Task.checkCancellation()
            return try await withTrailTimeout(
                nanoseconds: 4_000_000_000,
                operation: "ios_simulator.audio_input.\(operation)",
                deadlineSleep: deadlineSleep
            ) { try await body(self) }
        }

        func read() throws -> Selection {
            try state().selection(requiringDefault: false)
        }

        func ownsSelection() throws -> Bool {
            guard let ownership, ownership.retained, let target else { return false }
            return try state().input == target && ownership.retained
        }

        private func state() throws -> IOSSimulatorAudioState {
            try Task.checkCancellation()
            let state = try (port ?? open()).read()
            if !changing, let target, state.input != target,
               pendingSelection == nil || state.input != pendingFrom {
                _ = ownership?.record(state.input)
                original = nil
            }
            return state
        }

        func select(_ uid: String, onChange: @escaping @Sendable () -> Void) async throws -> Selection {
            try Task.checkCancellation()
            guard !changing else { throw Self.busy }
            let host = uid == systemDefault
            if let port, let ownership, let target {
                let current = try state()
                guard current.input == target, ownership.retained else { throw Self.changed }
                let selection = try current.selection(requiringDefault: host)
                guard uid != target else { return selection }
                guard ownership.change(to: uid) else { throw Self.changed }
                self.target = uid
                let after: IOSSimulatorAudioState
                do {
                    after = try await change(port, from: current, to: uid)
                } catch {
                    // A write that did not take leaves the previous selection in place and ours.
                    if let reread = try? port.read(), reread.input == current.input, ownership.retained {
                        self.target = current.input
                        _ = ownership.change(to: current.input)
                        ownership.settle()
                    }
                    throw error
                }
                guard ownership.retained else { throw Self.changed }
                ownership.settle()
                return try after.selection(requiringDefault: host)
            }

            let port = try open()
            try Task.checkCancellation()
            let ownership = Ownership(selected: uid)
            try port.observe { uid in
                if ownership.record(uid) { onChange() }
            }
            let before: IOSSimulatorAudioState
            let selection: Selection
            do {
                before = try port.read()
                selection = try before.selection(requiringDefault: host)
                try Task.checkCancellation()
                guard ownership.retained else { throw Self.changed }
            } catch {
                ownership.release()
                port.stopObserving()
                throw error
            }
            self.port = port
            self.ownership = ownership
            target = uid
            guard selection.inputUID != uid else { return selection }

            // A fixed device can have the same UID as today's default. Save the guest's own
            // choice so teardown pins that device again.
            let after = try await change(port, from: before, to: uid)
            guard ownership.retained else { throw Self.changed }
            ownership.settle()
            return try after.selection(requiringDefault: host)
        }

        func restore(ifOwner expected: Ownership? = nil) async throws -> Bool {
            try Task.checkCancellation()
            guard let port, let ownership, expected == nil || expected === ownership else { return false }
            if changing {
                if pendingSelection != nil { restoreRequested = true }
                throw Self.busy
            }
            if let original, let target, ownership.retained {
                let current = try port.read()
                // A cancelled call can still be in flight in the service. Keep the original
                // input until a reply or a visible change resolves that ambiguity.
                if pendingSelection != nil, current.input == pendingFrom {
                    restoreRequested = true
                    throw Self.busy
                }
                if current.input == target, ownership.beginRestore(to: original) {
                    defer { ownership.endRestore() }
                    _ = try await change(port, from: current, to: original, restoring: true)
                    clear()
                    return true
                }
            }
            clear()
            return false
        }

        private func clear() {
            ownership?.release()
            port?.stopObserving()
            port = nil
            ownership = nil
            target = nil
            original = nil
            pendingFrom = nil
            pendingSelection = nil
            restoreRequested = false
        }

        private func change(
            _ port: any IOSSimulatorAudioPort,
            from before: IOSSimulatorAudioState,
            to target: String,
            restoring: Bool = false
        ) async throws -> IOSSimulatorAudioState {
            try Task.checkCancellation()
            changing = true
            defer { changing = false }

            let (replies, continuation) = AsyncStream<Result<Void, TrailError>>.makeStream(
                bufferingPolicy: .bufferingOldest(1)
            )
            let token = UUID()
            var setOriginal = false
            if !restoring {
                if original == nil {
                    original = before.input
                    setOriginal = true
                }
                pendingFrom = before.input
                pendingSelection = token
            }
            do {
                try port.routeInput(to: target, queue: queue) { [weak self] result in
                    if case .terminated = continuation.yield(result) {
                        Task { await self?.acknowledge(token) }
                    }
                    continuation.finish()
                }
            } catch {
                if pendingSelection == token, setOriginal { original = nil }
                acknowledge(token)
                throw error
            }
            var iterator = replies.makeAsyncIterator()
            guard let reply = await iterator.next() else { throw CancellationError() }
            acknowledge(token)
            try reply.get()
            let after = try port.read()
            if !restoring, after.input != target, after.input != before.input {
                // The simulator offers only devices that can be a default input, and routes any other
                // UID to an input of its own choosing, often the Mac's microphone. Put the guest's
                // input back rather than leave it listening to something nobody asked for.
                if setOriginal { original = nil }
                do {
                    _ = try await change(port, from: after, to: before.input, restoring: true)
                } catch {
                    IOSSimulatorLog.runtime.debug("Could not put back the simulator audio input: \(error: error)")
                }
                throw Self.rejected
            }
            // The output is another choice, made on its own (`IOSSimulatorSoundRoute`): it may change meanwhile.
            guard after.input == target else {
                // Another input in place now belongs to someone else, unless this route
                // selected it before this change.
                if !restoring, after.input != target, after.input != before.input || setOriginal {
                    original = nil
                }
                throw Self.changed
            }
            return after
        }

        private func acknowledge(_ token: UUID) {
            guard pendingSelection == token else { return }
            pendingSelection = nil
            pendingFrom = nil
            guard restoreRequested, let ownership else { return }
            restoreRequested = false
            // Off may have arrived while the service still showed the old input. Retry
            // against this selection only, even if the original caller has gone away.
            Task {
                do {
                    _ = try await request("restore") { try await $0.restore(ifOwner: ownership) }
                } catch {
                    IOSSimulatorLog.runtime.debug("Could not restore the late simulator audio route: \(error: error)")
                }
            }
        }

        private static let busy = TrailError(
            code: .actionOutcomeUnknown,
            message: "The simulator is still changing its audio input. Try again.",
            retryable: true
        )
        private static let rejected = TrailError(
            code: .capabilityUnavailable,
            message: "The simulator does not offer the selected input device.",
            details: [.init(key: "reason", value: IOSSimulatorAudioRoute.inputNotOffered)]
        )
        private static let changed = TrailError(
            code: .deviceChanged,
            message: "The simulator audio route changed. Check the selected input and try again.",
            retryable: true
        )
    }
}

struct IOSSimulatorAudioState: Equatable, Sendable {
    let input: String
    let output: String
    let defaultInput: String?

    func selection(requiringDefault: Bool) throws -> IOSSimulatorAudioRoute.Selection {
        let defaultInput = defaultInput.flatMap {
            $0.isEmpty || $0 == IOSSimulatorAudioRoute.systemDefault ? nil : $0
        }
        if requiringDefault, defaultInput == nil {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Choose a default sound input on the Mac and try again.",
                retryable: true
            )
        }
        return .init(inputUID: input, defaultInputUID: defaultInput)
    }
}

protocol IOSSimulatorAudioPort: AnyObject {
    func read() throws -> IOSSimulatorAudioState
    func observe(_ onChange: @escaping @Sendable (String?) -> Void) throws
    func stopObserving()
    func routeInput(
        to uid: String,
        queue: DispatchQueue,
        completion: @escaping @Sendable (Result<Void, TrailError>) -> Void
    ) throws
}

// The audio descriptor is a ROCK proxy. These messages must go through Objective-C
// forwarding, even when no method implementation is present on its concrete class.
@objc private protocol SimulatorAudioMessages {
    @objc(updateIOPorts)
    func refreshAudioPorts()

    @objc(routeGuestDeviceScope:toHostDeviceUID:completionQueue:completionHandler:)
    func routeGuestDeviceScope(
        _ scope: UInt, toHostDeviceUID uid: NSString, completionQueue: DispatchQueue,
        completionHandler: @escaping @convention(block) (NSError?) -> Void
    )

    @objc(registerCallbackWithUUID:selectedDeviceUIDChangedCallback:)
    func observeAudioSelection(
        _ id: NSUUID, callback: @escaping @convention(block) (UInt, NSString?) -> Void
    )

    @objc(registerCallbackWithUUID:availableDevicesChangedCallback:)
    func observeAudioDevices(
        _ id: NSUUID, callback: @escaping @convention(block) (NSArray?) -> Void
    )

    @objc(unregisterCallbackWithUUID:)
    func removeAudioObserver(_ id: NSUUID)
}

final class CoreSimulatorAudioPort: IOSSimulatorAudioPort {
    private static let inputScope: UInt = 1
    private static let outputScope: UInt = 2
    private static let route = #selector(SimulatorAudioMessages.routeGuestDeviceScope)
    private static let unavailable = TrailError(
        code: .capabilityUnavailable,
        message: "This simulator does not support audio input routing. Check the active Xcode version."
    )

    private let frameworks: IOSSimulatorPrivateFrameworks
    private let descriptor: NSObject
    private var unregister: (() -> Void)?

    init(udid: String) throws {
        let loaded: IOSSimulatorPrivateFrameworks
        do {
            loaded = try .loadActive(includingSimulatorKit: false)
        } catch {
            throw error.trailError(code: .capabilityUnavailable)
        }
        do {
            let device = try IOSSimulatorCoreSimulatorDevice.resolve(
                udid: udid, toolchain: loaded.toolchain, requireBooted: true,
                unavailableCode: .capabilityUnavailable
            )
            descriptor = try Self.resolveDescriptor(device)
            frameworks = loaded
        } catch {
            loaded.close()
            throw error
        }
    }

    deinit {
        stopObserving()
        frameworks.close()
    }

    private static func resolveDescriptor(_ device: NSObject) throws -> NSObject {
        guard let io = object(device, "io"),
              let refresh = (io as AnyObject).refreshAudioPorts
        else { throw unavailable }
        refresh()
        let container = object(io, "deviceIOPorts")
        let ports = container as? [NSObject] ?? (container as? NSSet)?.allObjects as? [NSObject] ?? []
        guard let descriptor = ports.lazy.compactMap({ object($0, "descriptor") })
            .first(where: { $0.responds(to: route) }),
            let contract = NSProtocolFromString("SimAudioHostRoutable")
        else { throw unavailable }

        let methods: [(Selector, String)] = [
            (route, "v48@0:8Q16@24@32@?40"),
            (#selector(SimulatorAudioMessages.observeAudioSelection), "v32@0:8@16@?24"),
            (#selector(SimulatorAudioMessages.observeAudioDevices), "v32@0:8@16@?24"),
            (#selector(SimulatorAudioMessages.removeAudioObserver), "v24@0:8@16"),
            (NSSelectorFromString("guestInputHostDeviceUID"), "@16@0:8"),
            (NSSelectorFromString("guestOutputHostDeviceUID"), "@16@0:8"),
            (NSSelectorFromString("effectiveDefaultInputDeviceUID"), "@16@0:8"),
        ]
        for (selector, signature) in methods {
            guard descriptor.responds(to: selector),
                  let encoding = protocol_getMethodDescription(contract, selector, true, true).types,
                  String(cString: encoding) == signature else { throw unavailable }
        }
        return descriptor
    }

    private static func object(_ receiver: NSObject, _ key: String) -> NSObject? {
        let selector = NSSelectorFromString(key)
        guard receiver.responds(to: selector) else { return nil }
        return receiver.perform(selector)?.takeUnretainedValue() as? NSObject
    }

    func read() throws -> IOSSimulatorAudioState {
        // Read the guest input last to keep the ownership check adjacent to the write.
        let defaultInput = Self.object(descriptor, "effectiveDefaultInputDeviceUID") as? String
        guard let output = Self.object(descriptor, "guestOutputHostDeviceUID") as? String, !output.isEmpty,
              let input = Self.object(descriptor, "guestInputHostDeviceUID") as? String, !input.isEmpty
        else { throw Self.unavailable }
        return IOSSimulatorAudioState(input: input, output: output, defaultInput: defaultInput)
    }

    func observe(_ onChange: @escaping @Sendable (String?) -> Void) throws {
        let receiver: AnyObject = descriptor
        guard let selection = receiver.observeAudioSelection(_:callback:),
              let devices = receiver.observeAudioDevices(_:callback:),
              let remove = receiver.removeAudioObserver(_:)
        else { throw Self.unavailable }
        let selectionID = NSUUID()
        let devicesID = NSUUID()
        selection(selectionID) { scope, uid in
            if scope == Self.inputScope { onChange(uid as String?) }
        }
        devices(devicesID) { _ in onChange(nil) }
        unregister = {
            remove(selectionID)
            remove(devicesID)
        }
    }

    func stopObserving() {
        unregister?()
        unregister = nil
    }

    func routeInput(
        to uid: String,
        queue: DispatchQueue,
        completion: @escaping @Sendable (Result<Void, TrailError>) -> Void
    ) throws {
        try route(Self.inputScope, to: uid, queue: queue, completion: completion)
    }

    func routeOutput(
        to uid: String,
        queue: DispatchQueue,
        completion: @escaping @Sendable (Result<Void, TrailError>) -> Void
    ) throws {
        try route(Self.outputScope, to: uid, queue: queue, completion: completion)
    }

    private func route(
        _ scope: UInt,
        to uid: String,
        queue: DispatchQueue,
        completion: @escaping @Sendable (Result<Void, TrailError>) -> Void
    ) throws {
        let receiver: AnyObject = descriptor
        guard let send = receiver.routeGuestDeviceScope(_:toHostDeviceUID:completionQueue:completionHandler:)
        else { throw Self.unavailable }
        send(scope, uid as NSString, queue) { error in
            if let error {
                completion(.failure(TrailError(
                    code: .deviceNotReady,
                    message: scope == Self.inputScope
                        ? "The simulator could not switch audio inputs. Check the input on the Mac and try again."
                        : "The simulator could not switch sound outputs. Check the output on the Mac and try again.",
                    retryable: true,
                    details: [.init(key: "status", value: String(error.code))]
                )))
            } else {
                completion(.success(()))
            }
        }
    }
}

import Foundation
import IOSurface
import Synchronization
import TrailRuntime

struct IOSSimulatorFramebufferDescriptor: Sendable, Hashable {
    let identifier: String
}

/// The IOSurface is retained by this value and is only read synchronously by the hub's media
/// queue. SimulatorKit owns and mutates the storage, so consumers must copy before async encode.
struct IOSSimulatorFramebuffer: @unchecked Sendable {
    let descriptor: IOSSimulatorFramebufferDescriptor
    let surface: IOSurface
    let width: Int
    let height: Int
    let seed: UInt32
    let capturedAtMonotonicNanoseconds: UInt64

    init(
        descriptor: IOSSimulatorFramebufferDescriptor,
        surface: IOSurface,
        width: Int,
        height: Int,
        seed: UInt32,
        capturedAtMonotonicNanoseconds: UInt64
    ) {
        self.descriptor = descriptor
        self.surface = surface
        self.width = width
        self.height = height
        self.seed = seed
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
    }

    var area: Int {
        let product = width.multipliedReportingOverflow(by: height)
        return product.overflow ? Int.max : product.partialValue
    }
}

struct IOSSimulatorFramebufferRegistration: Sendable, Hashable {
    let identifier: String
}

protocol IOSSimulatorFramebufferBackendConnection: Sendable {
    func descriptors() throws -> [IOSSimulatorFramebufferDescriptor]
    func currentFrame(
        for descriptor: IOSSimulatorFramebufferDescriptor
    ) -> IOSSimulatorFramebuffer?
    func register(
        descriptor: IOSSimulatorFramebufferDescriptor,
        frameChanged: @escaping @Sendable () -> Void,
        topologyChanged: @escaping @Sendable () -> Void
    ) throws -> IOSSimulatorFramebufferRegistration
    func unregister(_ registration: IOSSimulatorFramebufferRegistration)
    func close()
}

protocol IOSSimulatorFramebufferBackend: Sendable {
    func connect(
        deviceUDID: String,
        callbackQueue: DispatchQueue
    ) throws -> any IOSSimulatorFramebufferBackendConnection
}

protocol IOSSimulatorFramebufferSourcing: Sendable {
    func start(
        onFrame: @escaping @Sendable (IOSSimulatorFramebuffer) -> Void,
        onTerminal: @escaping @Sendable (TrailError) -> Void
    ) throws
    /// Binds the source to the panel whose native buffer has `nativePixelSize` (a multi-panel
    /// device lights one panel at a time), or to the largest framebuffer when `nil`. While
    /// bound, damage on any other panel reports `onUnselectedDamage`: a dark panel draws nothing,
    /// so that damage means the lit panel may have changed.
    func select(
        nativePixelSize: ScreenPixelSize?,
        onUnselectedDamage: (@Sendable () -> Void)?
    )
    /// While a panel is selected, hands over each frame another panel draws (a fold lights one
    /// panel while the other goes dark); `nil` stops.
    func observeUnselectedFrames(_ handler: (@Sendable (IOSSimulatorFramebuffer) -> Void)?)
    func requestCurrentFrame()
    /// Reads the live surface on the media queue without emitting a damage or topology signal.
    func currentRecordingFrame() -> IOSSimulatorFramebuffer?
    func stop()
}

extension IOSSimulatorFramebufferSourcing {
    func select(
        nativePixelSize: ScreenPixelSize?,
        onUnselectedDamage: (@Sendable () -> Void)?
    ) {}

    func observeUnselectedFrames(_ handler: (@Sendable (IOSSimulatorFramebuffer) -> Void)?) {}
    func currentRecordingFrame() -> IOSSimulatorFramebuffer? { nil }
}

final class IOSSimulatorFramebufferSource: IOSSimulatorFramebufferSourcing, Sendable {
    private struct State {
        var connection: (any IOSSimulatorFramebufferBackendConnection)?
        var registrations: [IOSSimulatorFramebufferRegistration] = []
        var descriptors: [IOSSimulatorFramebufferDescriptor] = []
        var onFrame: (@Sendable (IOSSimulatorFramebuffer) -> Void)?
        var onTerminal: (@Sendable (TrailError) -> Void)?
        var selectedNativeSize: ScreenPixelSize?
        var onUnselectedDamage: (@Sendable () -> Void)?
        var onUnselectedFrame: (@Sendable (IOSSimulatorFramebuffer) -> Void)?
        var stopped = true
    }

    /// XCTest measures a panel one pixel short of its framebuffer on some panels (iPhone Duo's
    /// inner panel: 2006×2852 vs 2007×2853); identity is by shape within this tolerance.
    static let panelSizeTolerance = 2
    /// Smallest framebuffer treated as a panel (iPhone Duo's cover is 1398×2034; the TV-out
    /// overlay is 720×480).
    static let minimumPanelArea = 1_000_000

    private let deviceUDID: String
    private let callbackQueue: DispatchQueue
    private let backend: any IOSSimulatorFramebufferBackend
    private let state = Mutex(State())

    init(
        deviceUDID: String,
        callbackQueue: DispatchQueue,
        backend: any IOSSimulatorFramebufferBackend = SimulatorKitFramebufferBackend()
    ) {
        self.deviceUDID = deviceUDID
        self.callbackQueue = callbackQueue
        self.backend = backend
    }

    func start(
        onFrame: @escaping @Sendable (IOSSimulatorFramebuffer) -> Void,
        onTerminal: @escaping @Sendable (TrailError) -> Void
    ) throws {
        let connection = try backend.connect(
            deviceUDID: deviceUDID,
            callbackQueue: callbackQueue
        )
        let admitted = state.withLock { state -> Bool in
            guard state.stopped else { return false }
            state.stopped = false
            state.connection = connection
            state.onFrame = onFrame
            state.onTerminal = onTerminal
            return true
        }
        guard admitted else {
            connection.close()
            throw TrailError(
                code: .claimConflict,
                message: "The iOS Simulator framebuffer source is already active."
            )
        }

        do {
            try rewire()
        } catch {
            stop()
            throw error
        }
    }

    func select(
        nativePixelSize: ScreenPixelSize?,
        onUnselectedDamage: (@Sendable () -> Void)?
    ) {
        state.withLock { state in
            state.selectedNativeSize = nativePixelSize
            state.onUnselectedDamage = nativePixelSize == nil ? nil : onUnselectedDamage
        }
        requestCurrentFrame()
    }

    func observeUnselectedFrames(_ handler: (@Sendable (IOSSimulatorFramebuffer) -> Void)?) {
        state.withLock { $0.onUnselectedFrame = handler }
    }

    func requestCurrentFrame() {
        callbackQueue.async { [weak self] in
            self?.emitCurrent()
        }
    }

    func stop() {
        let terminal = state.withLock { state -> (
            (any IOSSimulatorFramebufferBackendConnection)?,
            [IOSSimulatorFramebufferRegistration]
        ) in
            guard !state.stopped else { return (nil, []) }
            state.stopped = true
            defer {
                state.connection = nil
                state.registrations.removeAll()
                state.descriptors.removeAll()
                state.onFrame = nil
                state.onTerminal = nil
                state.onUnselectedDamage = nil
                state.onUnselectedFrame = nil
            }
            return (state.connection, state.registrations)
        }
        guard let connection = terminal.0 else { return }
        for registration in terminal.1 {
            connection.unregister(registration)
        }
        connection.close()
    }

    private func rewire() throws {
        let connection = try state.withLock { state -> any IOSSimulatorFramebufferBackendConnection in
            guard !state.stopped, let connection = state.connection else {
                throw TrailError(code: .cancelled, message: "Framebuffer source is stopped.")
            }
            return connection
        }
        let oldRegistrations = state.withLock { state -> [IOSSimulatorFramebufferRegistration] in
            defer {
                state.registrations.removeAll()
                state.descriptors.removeAll()
            }
            return state.registrations
        }
        for registration in oldRegistrations {
            connection.unregister(registration)
        }

        let descriptors = try connection.descriptors()
        guard !descriptors.isEmpty else {
            // A booted Simulator always has a display port; none means the guest booted
            // without its display (see `IOSSimulatorFramebufferDisplayProbe`).
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator has no framebuffer display; it must be restarted.",
                retryable: true,
                details: [.init(key: "cause", value: "display_unavailable")]
            )
        }
        var registrations: [IOSSimulatorFramebufferRegistration] = []
        registrations.reserveCapacity(descriptors.count)
        do {
            for descriptor in descriptors {
                registrations.append(try connection.register(
                    descriptor: descriptor,
                    // The callback itself is SimulatorKit's authoritative content-change signal.
                    // A live surface can mutate without changing either its IOSurface ID or seed.
                    frameChanged: { [weak self] in self?.handleDamage(on: descriptor) },
                    topologyChanged: { [weak self] in self?.handleTopologyChange() }
                ))
            }
        } catch {
            for registration in registrations {
                connection.unregister(registration)
            }
            throw error
        }
        let accepted = state.withLock { state -> Bool in
            guard !state.stopped, state.connection != nil else { return false }
            state.registrations = registrations
            state.descriptors = descriptors
            return true
        }
        guard accepted else {
            for registration in registrations {
                connection.unregister(registration)
            }
            return
        }
        guard emitCurrent() else {
            throw TrailError(
                code: .deviceChanged,
                message: "The iOS Simulator framebuffer surface is unavailable after callback registration.",
                retryable: true
            )
        }
    }

    /// SimulatorKit fires surfaces/properties callbacks for surface swaps (rotation, scale) on the
    /// same display, and also in response to our own `updateIOPorts`/registration. Re-reading the
    /// live registration's current surface covers the swap; re-registering on every callback fed
    /// itself and pinned both callback queues at ~100% CPU each (Xcode 27.2). Only a display whose
    /// descriptor no longer yields a surface is rewired.
    private func handleTopologyChange() {
        if emitCurrent() { return }
        do {
            try rewire()
        } catch {
            terminate(with: Self.trailError(
                error,
                message: "The iOS Simulator framebuffer topology could not be refreshed."
            ))
        }
    }

    private func handleDamage(on descriptor: IOSSimulatorFramebufferDescriptor) {
        let context = state.withLock { state -> (
            (any IOSSimulatorFramebufferBackendConnection)?,
            ScreenPixelSize?,
            (@Sendable () -> Void)?,
            (@Sendable (IOSSimulatorFramebuffer) -> Void)?
        ) in
            guard !state.stopped else { return (nil, nil, nil, nil) }
            return (
                state.connection,
                state.selectedNativeSize,
                state.onUnselectedDamage,
                state.onUnselectedFrame
            )
        }
        if let connection = context.0, let selected = context.1,
           let frame = connection.currentFrame(for: descriptor),
           frame.width > 0, frame.height > 0,
           !Self.matches(frame, selected)
        {
            context.2?()
            // Only the other integrated panel: an idle overlay (TV out) is never a panel.
            if frame.area >= Self.minimumPanelArea { context.3?(frame) }
        }
        emitCurrent()
    }

    /// A panel is identified by its shape in either orientation: the guest may lay a panel's
    /// framebuffer out upright (iPhone Duo's inner panel is 2853×2007 while unfolded) even
    /// though XCTest reports its native buffer portrait.
    static func matches(_ frame: IOSSimulatorFramebuffer, _ size: ScreenPixelSize) -> Bool {
        func close(_ a: Int, _ b: Int) -> Bool { abs(a - b) <= panelSizeTolerance }
        return (close(frame.width, size.width) && close(frame.height, size.height))
            || (close(frame.width, size.height) && close(frame.height, size.width))
    }

    /// The selected panel's frame, or the largest framebuffer when no panel is selected.
    static func pick(
        _ frames: [IOSSimulatorFramebuffer],
        selected: ScreenPixelSize?
    ) -> IOSSimulatorFramebuffer? {
        if let selected {
            let matching = frames.filter { matches($0, selected) }
            return matching.count == 1 ? matching[0] : nil
        }
        return frames.reduce(nil as IOSSimulatorFramebuffer?) { current, candidate in
            guard let current else { return candidate }
            // SimulatorKit exposes the primary display first. Preserve that order for equal-area
            // planes instead of sorting private-object identities and accidentally selecting an
            // idle full-size overlay.
            return candidate.area > current.area ? candidate : current
        }
    }

    func currentRecordingFrame() -> IOSSimulatorFramebuffer? {
        dispatchPrecondition(condition: .onQueue(callbackQueue))
        return readCurrent(reportMissingPanel: false)
    }

    private func readCurrent(reportMissingPanel: Bool) -> IOSSimulatorFramebuffer? {
        let active = state.withLock { state -> (
            (any IOSSimulatorFramebufferBackendConnection)?,
            [IOSSimulatorFramebufferDescriptor],
            ScreenPixelSize?,
            (@Sendable () -> Void)?
        ) in
            guard !state.stopped else { return (nil, [], nil, nil) }
            return (
                state.connection,
                state.descriptors,
                state.selectedNativeSize,
                state.onUnselectedDamage
            )
        }
        guard let connection = active.0 else { return nil }
        let frames = active.1.compactMap { connection.currentFrame(for: $0) }
        guard let best = Self.pick(frames, selected: active.2) else {
            // The bound panel is gone (topology changed) or ambiguous: ask for re-resolution
            // instead of streaming another panel.
            if reportMissingPanel { active.3?() }
            return nil
        }
        guard best.width > 0, best.height > 0 else { return nil }
        return best
    }

    @discardableResult
    private func emitCurrent() -> Bool {
        guard let best = readCurrent(reportMissingPanel: true) else { return false }
        let callback = state.withLock { state -> (@Sendable (IOSSimulatorFramebuffer) -> Void)? in
            guard !state.stopped else { return nil }
            return state.onFrame
        }
        callback?(best)
        return true
    }

    private func terminate(with error: TrailError) {
        let callback = state.withLock { state -> (@Sendable (TrailError) -> Void)? in
            guard !state.stopped else { return nil }
            return state.onTerminal
        }
        guard let callback else { return }
        stop()
        callback(error)
    }

    private static func trailError(_ error: any Error, message: String) -> TrailError {
        if let error = error as? TrailError { return error }
        return TrailError(
            code: .hostTransportUnavailable,
            message: message,
            retryable: true
        )
    }
}

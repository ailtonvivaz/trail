import Foundation
import IOSurface
import ObjectiveC
import TrailRuntime

struct SimulatorKitFramebufferBackend: IOSSimulatorFramebufferBackend {
    private let clock: any RuntimeClock
    private let metricsRecorder: ScreenStreamProducerMetricsRecorder
    private let runtime: SimulatorKitFramebufferRuntime

    init(
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        metricsRecorder: ScreenStreamProducerMetricsRecorder = .init(),
        runtime: SimulatorKitFramebufferRuntime = .live
    ) {
        self.clock = clock
        self.metricsRecorder = metricsRecorder
        self.runtime = runtime
    }

    func connect(
        deviceUDID: String,
        callbackQueue: DispatchQueue
    ) throws -> any IOSSimulatorFramebufferBackendConnection {
        let developerDirectory = try runtime.loadFrameworks()
        guard let device = try runtime.resolveDevice(deviceUDID, developerDirectory) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The booted iOS Simulator could not be resolved through CoreSimulator."
            )
        }
        let state = try runtime.deviceState(device)
        guard state == "Booted" else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator framebuffer requires an already booted device.",
                retryable: true
            )
        }
        let ioClient = try runtime.ioClient(device)
        return SimulatorKitFramebufferConnection(
            ioClient: ioClient,
            callbackQueue: callbackQueue,
            clock: clock,
            metricsRecorder: metricsRecorder,
            runtime: runtime
        )
    }
}

/// Injectable boundary around private framework loading and selector dispatch. Tests exercise
/// toolchain drift without loading Xcode frameworks or touching a Simulator process.
struct SimulatorKitFramebufferRuntime: @unchecked Sendable {
    let loadFrameworks: () throws -> String
    let resolveDevice: (_ udid: String, _ developerDirectory: String) throws -> NSObject?
    let deviceState: (_ device: NSObject) throws -> String
    let ioClient: (_ device: NSObject) throws -> NSObject
    let framebufferDescriptors: (_ ioClient: NSObject) throws -> [NSObject]
    let framebufferSurface: (_ descriptor: NSObject) throws -> IOSurface?
    let registerCallbacks: (
        _ descriptor: NSObject,
        _ callbackQueue: DispatchQueue,
        _ frameChanged: @escaping @Sendable () -> Void,
        _ topologyChanged: @escaping @Sendable () -> Void
    ) throws -> SimulatorKitFramebufferCallbackRegistration
    let unregisterCallbacks: (
        _ descriptor: NSObject,
        _ registration: SimulatorKitFramebufferCallbackRegistration
    ) throws -> Void

    static let live = Self(
        loadFrameworks: SimulatorFrameworkLoader.load,
        resolveDevice: resolveLiveDevice,
        deviceState: liveDeviceState,
        ioClient: liveIOClient,
        framebufferDescriptors: liveFramebufferDescriptors,
        framebufferSurface: liveFramebufferSurface,
        registerCallbacks: registerLiveCallbacks,
        unregisterCallbacks: unregisterLiveCallbacks
    )

    private static func resolveLiveDevice(
        udid: String,
        developerDirectory: String
    ) throws -> NSObject? {
        guard let contextClass = NSClassFromString("SimServiceContext") as? NSObject.Type else {
            throw unavailable("CoreSimulator did not expose SimServiceContext.")
        }
        let shared = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
        guard contextClass.responds(to: shared) else {
            throw unavailable(
                "CoreSimulator changed the shared service-context selector.",
                selector: NSStringFromSelector(shared)
            )
        }
        guard let context = contextClass.perform(
            shared,
            with: developerDirectory,
            with: nil
        )?.takeUnretainedValue() as? NSObject else {
            throw unavailable("CoreSimulator could not create its shared service context.")
        }

        let defaultSet = NSSelectorFromString("defaultDeviceSetWithError:")
        guard context.responds(to: defaultSet) else {
            throw unavailable(
                "CoreSimulator changed the default device-set selector.",
                selector: NSStringFromSelector(defaultSet)
            )
        }
        guard let deviceSet = context.perform(defaultSet, with: nil)?
            .takeUnretainedValue() as? NSObject else {
            throw unavailable("CoreSimulator could not resolve its default device set.")
        }
        let devices = try objectCollection(
            from: deviceSet,
            selectorName: "devices",
            unavailableMessage: "CoreSimulator devices are unavailable."
        )
        let udidSelector = NSSelectorFromString("UDID")
        for device in devices {
            guard device.responds(to: udidSelector) else {
                throw unavailable(
                    "CoreSimulator changed the device UDID selector.",
                    selector: NSStringFromSelector(udidSelector)
                )
            }
            guard let value = device.perform(udidSelector)?.takeUnretainedValue() else {
                continue
            }
            let candidate: String?
            if let value = value as? UUID {
                candidate = value.uuidString
            } else if let value = value as? NSUUID {
                candidate = value.uuidString
            } else {
                candidate = nil
            }
            if candidate?.caseInsensitiveCompare(udid) == .orderedSame {
                return device
            }
        }
        return nil
    }

    private static func liveDeviceState(_ device: NSObject) throws -> String {
        let selector = NSSelectorFromString("stateString")
        guard device.responds(to: selector),
              let value = device.perform(selector)?.takeUnretainedValue()
        else {
            throw unavailable(
                "CoreSimulator changed the device-state selector.",
                selector: NSStringFromSelector(selector)
            )
        }
        return String(describing: value)
    }

    private static func liveIOClient(_ device: NSObject) throws -> NSObject {
        let selector = NSSelectorFromString("io")
        guard device.responds(to: selector),
              let ioClient = device.perform(selector)?.takeUnretainedValue() as? NSObject
        else {
            throw unavailable(
                "SimulatorKit did not expose device IO for framebuffer capture.",
                selector: NSStringFromSelector(selector)
            )
        }
        return ioClient
    }

    private static func liveFramebufferDescriptors(_ ioClient: NSObject) throws -> [NSObject] {
        let updateSelector = NSSelectorFromString("updateIOPorts")
        guard ioClient.responds(to: updateSelector) else {
            throw unavailable(
                "SimulatorKit changed the IO-port update selector.",
                selector: NSStringFromSelector(updateSelector)
            )
        }
        ioClient.perform(updateSelector)
        let ports = try objectCollection(
            from: ioClient,
            selectorName: "deviceIOPorts",
            unavailableMessage: "SimulatorKit framebuffer IO ports are unavailable."
        )
        let portIdentifier = NSSelectorFromString("portIdentifier")
        let descriptorSelector = NSSelectorFromString("descriptor")
        var descriptors: [NSObject] = []
        var identifiedPorts = 0
        for port in ports {
            // Not every IO port kind carries an identifier (Xcode 27.2): such a port is not the
            // display, so it is skipped; only when no port answers has the selector drifted.
            guard port.responds(to: portIdentifier),
                  let identifier = port.perform(portIdentifier)?.takeUnretainedValue()
            else {
                continue
            }
            identifiedPorts += 1
            guard String(describing: identifier) == "com.apple.framebuffer.display" else {
                continue
            }
            guard port.responds(to: descriptorSelector),
                  let descriptor = port.perform(descriptorSelector)?
                    .takeUnretainedValue() as? NSObject
            else {
                throw unavailable(
                    "SimulatorKit changed the framebuffer descriptor selector.",
                    selector: NSStringFromSelector(descriptorSelector)
                )
            }
            descriptors.append(descriptor)
        }
        if identifiedPorts == 0, !ports.isEmpty {
            throw unavailable(
                "SimulatorKit changed the IO-port identifier selector.",
                selector: NSStringFromSelector(portIdentifier)
            )
        }
        // No display port on a booted device is a device-health fact, not a selector drift:
        // callers decide (the stream reports it, the display probe heals it).
        return descriptors
    }

    private static func liveFramebufferSurface(_ descriptor: NSObject) throws -> IOSurface? {
        let selector = NSSelectorFromString("framebufferSurface")
        guard descriptor.responds(to: selector) else {
            throw unavailable(
                "SimulatorKit changed the framebuffer-surface selector.",
                selector: NSStringFromSelector(selector)
            )
        }
        guard let opaque = descriptor.perform(selector)?.takeUnretainedValue() else {
            return nil
        }
        guard let surface = opaque as? IOSurface else {
            throw unavailable("SimulatorKit returned an incompatible framebuffer surface.")
        }
        return surface
    }

    private static func registerLiveCallbacks(
        descriptor: NSObject,
        callbackQueue: DispatchQueue,
        frameChanged: @escaping @Sendable () -> Void,
        topologyChanged: @escaping @Sendable () -> Void
    ) throws -> SimulatorKitFramebufferCallbackRegistration {
        let screenSelector = NSSelectorFromString(
            "registerScreenCallbacksWithUUID:callbackQueue:frameCallback:" +
                "surfacesChangedCallback:propertiesChangedCallback:"
        )
        let damageSelector = NSSelectorFromString(
            "registerCallbackWithUUID:damageRectanglesCallback:"
        )
        let unregisterScreenSelector = NSSelectorFromString(
            "unregisterScreenCallbacksWithUUID:"
        )
        let unregisterDamageSelector = NSSelectorFromString(
            "unregisterDamageRectanglesCallbackWithUUID:"
        )
        guard descriptor.responds(to: screenSelector),
              descriptor.responds(to: damageSelector),
              descriptor.responds(to: unregisterScreenSelector),
              descriptor.responds(to: unregisterDamageSelector),
              let messageSend = dlsym(
                  UnsafeMutableRawPointer(bitPattern: -2),
                  "objc_msgSend"
              )
        else {
            throw unavailable(
                "SimulatorKit screen callbacks are unavailable.",
                selector: NSStringFromSelector(screenSelector)
            )
        }
        typealias RegisterScreen = @convention(c) (
            AnyObject,
            Selector,
            AnyObject,
            AnyObject,
            AnyObject,
            AnyObject,
            AnyObject
        ) -> Void
        typealias RegisterDamage = @convention(c) (
            AnyObject,
            Selector,
            AnyObject,
            AnyObject
        ) -> Void
        let screenUUID = NSUUID()
        let damageUUID = NSUUID()
        // SimScreen's aggregate registration activates the remote display and owns topology.
        // SimDisplayRenderable's damage callback is the authoritative event for changed pixels;
        // unlike a one-shot current-frame read, it resumes after an arbitrarily long idle period.
        let screenFrameBlock: @convention(block) () -> Void = {}
        let surfacesBlock: @convention(block) (AnyObject?, AnyObject?) -> Void = { _, _ in
            topologyChanged()
        }
        let propertiesBlock: @convention(block) (AnyObject?) -> Void = { _ in
            IOSSimulatorLog.runtime.debug("SimulatorKit screen properties changed")
            topologyChanged()
        }
        let damageBlock: @convention(block) (AnyObject?) -> Void = { _ in
            frameChanged()
        }
        // Use objc_msgSend exactly as SimulatorKit's dynamic Objective-C contract expects. Calling
        // a class IMP directly can bypass forwarding used by private descriptor implementations.
        unsafeBitCast(messageSend, to: RegisterScreen.self)(
            descriptor,
            screenSelector,
            screenUUID,
            callbackQueue as AnyObject,
            screenFrameBlock as AnyObject,
            surfacesBlock as AnyObject,
            propertiesBlock as AnyObject
        )
        unsafeBitCast(messageSend, to: RegisterDamage.self)(
            descriptor,
            damageSelector,
            damageUUID,
            damageBlock as AnyObject
        )
        return SimulatorKitFramebufferCallbackRegistration(
            screenUUID: screenUUID,
            damageUUID: damageUUID,
            retainedBlocks: [
                screenFrameBlock as AnyObject,
                surfacesBlock as AnyObject,
                propertiesBlock as AnyObject,
                damageBlock as AnyObject,
            ]
        )
    }

    private static func unregisterLiveCallbacks(
        descriptor: NSObject,
        registration: SimulatorKitFramebufferCallbackRegistration
    ) throws {
        let screenSelector = NSSelectorFromString("unregisterScreenCallbacksWithUUID:")
        let damageSelector = NSSelectorFromString(
            "unregisterDamageRectanglesCallbackWithUUID:"
        )
        guard descriptor.responds(to: screenSelector),
              descriptor.responds(to: damageSelector)
        else {
            throw unavailable(
                "SimulatorKit changed the screen-callback unregister selector.",
                selector: NSStringFromSelector(screenSelector)
            )
        }
        descriptor.perform(damageSelector, with: registration.damageUUID)
        descriptor.perform(screenSelector, with: registration.screenUUID)
    }

    private static func objectCollection(
        from object: NSObject,
        selectorName: String,
        unavailableMessage: String
    ) throws -> [NSObject] {
        let selector = NSSelectorFromString(selectorName)
        guard object.responds(to: selector),
              let value = object.perform(selector)?.takeUnretainedValue()
        else {
            throw unavailable(unavailableMessage, selector: selectorName)
        }
        if let values = value as? [NSObject] {
            return values
        }
        if let values = value as? NSArray {
            return values.compactMap { $0 as? NSObject }
        }
        if let values = value as? NSSet {
            return values.allObjects.compactMap { $0 as? NSObject }
        }
        throw unavailable(unavailableMessage, selector: selectorName)
    }

    private static func unavailable(_ message: String, selector: String? = nil) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: message,
            details: selector.map { [.init(key: "selector", value: $0)] } ?? []
        )
    }
}

/// Keeps both private callback registrations and their block objects alive for the full lifetime
/// of the remote ROCK proxy registration. SimulatorKit does not document ownership of the blocks.
final class SimulatorKitFramebufferCallbackRegistration: @unchecked Sendable {
    let screenUUID: NSUUID
    let damageUUID: NSUUID
    private let retainedBlocks: [AnyObject]

    init(
        screenUUID: NSUUID,
        damageUUID: NSUUID,
        retainedBlocks: [AnyObject] = []
    ) {
        self.screenUUID = screenUUID
        self.damageUUID = damageUUID
        self.retainedBlocks = retainedBlocks
    }
}

/// Objective-C SimulatorKit objects are confined to the callback queue or protected by `lock`.
/// They never escape; only retained IOSurface values cross into the media queue.
/// Thread-safe by construction: every mutable field is protected by `lock`, and callbacks are
/// copied out before invocation so foreign/client code never runs inside the critical section.
private final class SimulatorKitLatestCallbackCoalescer: @unchecked Sendable {
    private struct State {
        var deliveryScheduled = false
        var dirty = false
        var latest: (@Sendable () -> Void)?
    }

    private let callbackQueue: DispatchQueue
    private let lock = NSLock()
    private var state = State()

    init(callbackQueue: DispatchQueue) {
        self.callbackQueue = callbackQueue
    }

    /// SimulatorKit may invoke its block synchronously or on a foreign queue. Always cross the
    /// queue boundary, while admitting at most one queued/running delivery. Events received while
    /// that delivery is pending collapse into one latest callback scheduled at the tail afterward.
    func submit(_ callback: @escaping @Sendable () -> Void) {
        lock.lock()
        state.latest = callback
        guard !state.deliveryScheduled else {
            state.dirty = true
            lock.unlock()
            return
        }
        state.deliveryScheduled = true
        lock.unlock()
        enqueueDelivery()
    }

    private func enqueueDelivery() {
        callbackQueue.async { [self] in
            deliverOnce()
        }
    }

    private func deliverOnce() {
        lock.lock()
        let callback = state.latest
        state.dirty = false
        lock.unlock()

        callback?()

        lock.lock()
        if state.dirty {
            state.dirty = false
            lock.unlock()
            enqueueDelivery()
        } else {
            state.deliveryScheduled = false
            state.latest = nil
            lock.unlock()
        }
    }
}

private final class SimulatorKitFramebufferConnection:
    IOSSimulatorFramebufferBackendConnection,
    @unchecked Sendable
{
    private struct Registration {
        let descriptor: NSObject
        let callbacks: SimulatorKitFramebufferCallbackRegistration
    }

    private let ioClient: NSObject
    private let callbackQueue: DispatchQueue
    private let clock: any RuntimeClock
    private let metricsRecorder: ScreenStreamProducerMetricsRecorder
    private let runtime: SimulatorKitFramebufferRuntime
    private let frameCallbacks: SimulatorKitLatestCallbackCoalescer
    private let topologyCallbacks: SimulatorKitLatestCallbackCoalescer
    private let lock = NSLock()
    private var descriptorObjects: [String: NSObject] = [:]
    private var descriptorOrder: [String] = []
    private var registrations: [String: Registration] = [:]
    private var closed = false

    init(
        ioClient: NSObject,
        callbackQueue: DispatchQueue,
        clock: any RuntimeClock,
        metricsRecorder: ScreenStreamProducerMetricsRecorder,
        runtime: SimulatorKitFramebufferRuntime
    ) {
        self.ioClient = ioClient
        self.callbackQueue = callbackQueue
        self.clock = clock
        self.metricsRecorder = metricsRecorder
        self.runtime = runtime
        frameCallbacks = SimulatorKitLatestCallbackCoalescer(callbackQueue: callbackQueue)
        topologyCallbacks = SimulatorKitLatestCallbackCoalescer(callbackQueue: callbackQueue)
        metricsRecorder.setActiveSource(true)
        metricsRecorder.setRegisteredFramebufferCallbackCount(0)
    }

    deinit {
        close()
    }

    func descriptors() throws -> [IOSSimulatorFramebufferDescriptor] {
        lock.lock()
        guard !closed else {
            lock.unlock()
            throw TrailError(code: .cancelled, message: "Framebuffer backend is closed.")
        }
        lock.unlock()
        let objects = try runtime.framebufferDescriptors(ioClient)
        var next: [String: NSObject] = [:]
        var nextOrder: [String] = []
        for object in objects {
            let identifier = String(describing: ObjectIdentifier(object))
            if next[identifier] == nil { nextOrder.append(identifier) }
            next[identifier] = object
        }
        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            throw TrailError(code: .cancelled, message: "Framebuffer backend is closed.")
        }
        descriptorObjects = next
        descriptorOrder = nextOrder
        return nextOrder.map(IOSSimulatorFramebufferDescriptor.init(identifier:))
    }

    func currentFrame(
        for descriptor: IOSSimulatorFramebufferDescriptor
    ) -> IOSSimulatorFramebuffer? {
        lock.lock()
        guard !closed, let object = descriptorObjects[descriptor.identifier] else {
            lock.unlock()
            return nil
        }
        lock.unlock()
        let surface: IOSurface
        do {
            guard let current = try runtime.framebufferSurface(object) else { return nil }
            surface = current
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not read the current SimulatorKit framebuffer surface: \(error: error)"
            )
            return nil
        }
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return nil }
        return IOSSimulatorFramebuffer(
            descriptor: descriptor,
            surface: surface,
            width: width,
            height: height,
            seed: IOSurfaceGetSeed(surface),
            capturedAtMonotonicNanoseconds: clock.now()
        )
    }

    func register(
        descriptor: IOSSimulatorFramebufferDescriptor,
        frameChanged: @escaping @Sendable () -> Void,
        topologyChanged: @escaping @Sendable () -> Void
    ) throws -> IOSSimulatorFramebufferRegistration {
        lock.lock()
        guard !closed, let object = descriptorObjects[descriptor.identifier] else {
            lock.unlock()
            throw TrailError(code: .deviceChanged, message: "Framebuffer descriptor changed.")
        }
        lock.unlock()

        let scheduledFrameChanged: @Sendable () -> Void = { [frameCallbacks] in
            frameCallbacks.submit(frameChanged)
        }
        let scheduledTopologyChanged: @Sendable () -> Void = { [topologyCallbacks] in
            topologyCallbacks.submit(topologyChanged)
        }
        let callbacks = try runtime.registerCallbacks(
            object,
            callbackQueue,
            scheduledFrameChanged,
            scheduledTopologyChanged
        )
        let identifier = UUID().uuidString.lowercased()

        lock.lock()
        guard !closed,
              let current = descriptorObjects[descriptor.identifier],
              current === object
        else {
            let wasClosed = closed
            lock.unlock()
            do {
                try runtime.unregisterCallbacks(object, callbacks)
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Could not unregister a stale SimulatorKit framebuffer callback: \(error: error)"
                )
            }
            throw TrailError(
                code: wasClosed ? .cancelled : .deviceChanged,
                message: wasClosed
                    ? "Framebuffer backend is closed."
                    : "Framebuffer descriptor changed during callback registration.",
                retryable: !wasClosed
            )
        }
        registrations[identifier] = Registration(descriptor: object, callbacks: callbacks)
        let registrationCount = registrations.count
        lock.unlock()
        metricsRecorder.setRegisteredFramebufferCallbackCount(registrationCount)
        return IOSSimulatorFramebufferRegistration(identifier: identifier)
    }

    func unregister(_ registration: IOSSimulatorFramebufferRegistration) {
        lock.lock()
        let value = registrations.removeValue(forKey: registration.identifier)
        let count = registrations.count
        lock.unlock()
        guard let value else { return }
        metricsRecorder.setRegisteredFramebufferCallbackCount(count)
        do {
            try runtime.unregisterCallbacks(value.descriptor, value.callbacks)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not unregister a SimulatorKit framebuffer callback: \(error: error)"
            )
        }
    }

    func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let values = Array(registrations.values)
        registrations.removeAll()
        descriptorObjects.removeAll()
        descriptorOrder.removeAll()
        lock.unlock()
        metricsRecorder.setRegisteredFramebufferCallbackCount(0)
        metricsRecorder.setActiveSource(false)
        for value in values {
            do {
                try runtime.unregisterCallbacks(value.descriptor, value.callbacks)
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Could not unregister a SimulatorKit framebuffer callback while closing: \(error: error)"
                )
            }
        }
    }
}

private enum SimulatorFrameworkLoader {
    /// Loads CoreSimulator and the selected Xcode 27 SimulatorKit through the shared toolchain
    /// resolver and returns the developer directory the service context must be created with.
    static func load() throws -> String {
        do {
            let frameworks = try IOSSimulatorPrivateFrameworks.loadActive(
                includingSimulatorKit: true
            )
            return frameworks.toolchain.developerDirectory
        } catch {
            throw error.trailError(code: .capabilityUnavailable)
        }
    }
}

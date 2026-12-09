import Dispatch
import Foundation
import Synchronization
import TrailRuntime
import XPC

/// Host-side client of one booted simulator's CoreDevice features: displays, display updates,
/// motion capabilities, the hinge angle and the hinge/orientation controls. Needs no Device Hub.
///
/// Reads hold one connection per service for the life of the client (a warm `displayinfo` costs
/// 1–4 ms; a fresh connection pays the guest's per-peer setup). Each stream owns a connection of
/// its own, cancelled when its consumer stops iterating.
final class IOSCoreDeviceClient: Sendable {
    struct Timing: Sendable {
        var requestTimeoutNanoseconds: UInt64 = 5_000_000_000
        /// Bounds only the wait for a stream's first push; the provider sends the current state first.
        var firstPushTimeoutNanoseconds: UInt64 = 5_000_000_000
        var streamBufferLimit = 64
    }

    typealias Connect = @Sendable (_ service: String) throws -> any IOSCoreDeviceChannel

    private let deviceIdentifier: String
    /// The device type's display list; `nil` only for clients built without one (tests).
    let screenMap: IOSCoreDeviceScreenMap?
    private let timing: Timing
    private let connect: Connect
    private let readVersion: @Sendable () throws -> IOSCoreDeviceVersion
    private let onClose: @Sendable () -> Void
    private let version = Mutex<IOSCoreDeviceVersion?>(nil)
    private let readChannels = Mutex<[String: any IOSCoreDeviceChannel]>([:])

    init(
        deviceIdentifier: String,
        screenMap: IOSCoreDeviceScreenMap?,
        timing: Timing = .init(),
        version: @escaping @Sendable () throws -> IOSCoreDeviceVersion = IOSCoreDeviceVersion.installed,
        onClose: @escaping @Sendable () -> Void = {},
        connect: @escaping Connect
    ) {
        self.deviceIdentifier = deviceIdentifier
        self.screenMap = screenMap
        self.timing = timing
        readVersion = version
        self.onClose = onClose
        self.connect = connect
    }

    /// A client for the booted simulator `udid`, resolved through the in-process CoreSimulator of
    /// the active toolchain, which stays loaded until `close()`. The device type's display list
    /// supplies the `screenID` of each display.
    static func live(udid: String, timing: Timing = .init()) throws -> IOSCoreDeviceClient {
        let frameworks: IOSSimulatorPrivateFrameworks
        do {
            frameworks = try IOSSimulatorPrivateFrameworks.loadActive(includingSimulatorKit: false)
        } catch {
            throw error.trailError(code: .capabilityUnavailable)
        }
        do {
            let device = try IOSSimulatorCoreSimulatorDevice.resolve(
                udid: udid,
                toolchain: frameworks.toolchain,
                requireBooted: true,
                unavailableCode: .capabilityUnavailable
            )
            let deviceType = device.value(forKey: "deviceType") as? NSObject
            let screenMap = try IOSCoreDeviceScreenMap(capabilities: deviceType?.value(forKey: "capabilities"))
            let simDevice = IOSCoreDeviceSimDevice(device: device)
            return IOSCoreDeviceClient(
                deviceIdentifier: udid,
                screenMap: screenMap,
                timing: timing,
                onClose: { frameworks.close() },
                connect: { service in
                    try IOSCoreDeviceXPCConnection.connect(device: simDevice.device, service: service)
                }
            )
        } catch {
            frameworks.close()
            throw error
        }
    }

    // MARK: Displays

    func displayReport() async throws -> IOSCoreDeviceDisplayReport {
        let reply = try await read(
            service: IOSCoreDeviceDisplayInfo.service,
            action: IOSCoreDeviceDisplayInfo.action
        )
        return try IOSCoreDeviceDisplayInfo.report(reply: reply.object, screenMap: screenMap)
    }

    /// `displayinfoupdates`: the current report first, then a full report whenever a display
    /// changes (activity, backlight, rotation). Pushed by the guest, no polling.
    func displayReports() -> AsyncThrowingStream<IOSCoreDeviceDisplayReport, any Error> {
        let screenMap = screenMap
        return subscribe(
            service: IOSCoreDeviceDisplayInfo.updatesService,
            action: IOSCoreDeviceDisplayInfo.updatesAction,
            input: { IOSCoreDeviceWire.streamInput(sideChannel: $0) }
        ) { event, sideChannel in
            try IOSCoreDeviceWire.pushedElements(of: event, sideChannel: sideChannel)
                .enumerated()
                .map { index, element in
                    try IOSCoreDeviceDisplayInfo.report(
                        output: IOSXPCDictionary(element, path: "event.elements[\(index)]"),
                        screenMap: screenMap
                    )
                }
        }
    }

    // MARK: Motion

    func motionCapabilities() async throws -> IOSCoreDeviceMotionCapabilities {
        let reply = try await read(
            service: IOSCoreDeviceMotion.service,
            action: IOSCoreDeviceMotion.capabilitiesAction
        )
        return try IOSCoreDeviceMotion.capabilities(reply: reply.object)
    }

    /// `streamhingeangle`: the provider's last known angle first, then every change of 0.1° at
    /// most every 100 ms. Callers check `motionCapabilities().hingeAngle` first; a device without
    /// a hinge refuses the stream.
    func hingeAngles() -> AsyncThrowingStream<IOSHingeAngleSample, any Error> {
        subscribe(
            service: IOSCoreDeviceMotion.service,
            action: IOSCoreDeviceMotion.hingeStreamAction,
            input: { IOSCoreDeviceMotion.hingeStreamInput(sideChannel: $0) }
        ) { event, sideChannel in
            try IOSCoreDeviceMotion.hingeSamples(
                event: event,
                sideChannel: sideChannel,
                now: ProcessInfo.processInfo.systemUptime
            )
        }
    }

    /// `streamdevicemotionstate`: the device's physical orientation, current state first, then
    /// every change. Callers check `motionCapabilities().deviceMotionState` first.
    func deviceMotionStates() -> AsyncThrowingStream<IOSDeviceMotionStateSample, any Error> {
        subscribe(
            service: IOSCoreDeviceMotion.service,
            action: IOSCoreDeviceMotion.motionStateStreamAction,
            input: { IOSCoreDeviceMotion.motionStateStreamInput(sideChannel: $0) }
        ) { event, sideChannel in
            try IOSCoreDeviceMotion.motionStateSamples(event: event, sideChannel: sideChannel)
        }
    }

    // MARK: Controls

    /// A writer for the hinge and orientation controls, over its own connection into the same
    /// simulator. Close it before the client, which owns the loaded CoreSimulator.
    func virtualMachineControlWriter(
        timing: IOSVirtualMachineControlWriter.Timing = .init()
    ) -> IOSVirtualMachineControlWriter {
        let connect = connect
        return IOSVirtualMachineControlWriter(timing: timing) {
            try connect(IOSVirtualMachineControl.service)
        }
    }

    func close() {
        let channels = readChannels.withLock { channels in
            defer { channels.removeAll() }
            return Array(channels.values)
        }
        channels.forEach { $0.cancel() }
        onClose()
    }

    // MARK: Plumbing

    private func installedVersion() throws -> IOSCoreDeviceVersion {
        if let cached = version.withLock({ $0 }) { return cached }
        let read = try readVersion()
        version.withLock { $0 = read }
        return read
    }

    private func read(service: String, action: String) async throws -> IOSXPCReply {
        let request = try IOSCoreDeviceWire.request(
            action: action,
            deviceIdentifier: deviceIdentifier,
            version: installedVersion()
        )
        let channel = try readChannel(service)
        do {
            return IOSXPCReply(object: try await channel.request(
                request,
                timeoutNanoseconds: timing.requestTimeoutNanoseconds
            ))
        } catch {
            if channel.isInvalidated { dropReadChannel(service, channel) }
            throw error
        }
    }

    private func readChannel(_ service: String) throws -> any IOSCoreDeviceChannel {
        if let channel = readChannels.withLock({ $0[service] }), !channel.isInvalidated {
            return channel
        }
        let channel = try connect(service)
        let (kept, extra) = readChannels.withLock { channels -> (any IOSCoreDeviceChannel, (any IOSCoreDeviceChannel)?) in
            if let existing = channels[service], !existing.isInvalidated { return (existing, channel) }
            channels[service] = channel
            return (channel, nil)
        }
        extra?.cancel()
        return kept
    }

    private func dropReadChannel(_ service: String, _ channel: any IOSCoreDeviceChannel) {
        readChannels.withLock { channels in
            if let current = channels[service], (current as AnyObject) === (channel as AnyObject) {
                channels[service] = nil
            }
        }
        channel.cancel()
    }

    private func subscribe<Element: Sendable>(
        service: String,
        action: String,
        input: (UUID) -> xpc_object_t,
        elements: @escaping @Sendable (xpc_object_t, UUID) throws -> [Element]
    ) -> AsyncThrowingStream<Element, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Element, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(max(1, timing.streamBufferLimit))
        )
        let sideChannel = UUID()
        let channel: any IOSCoreDeviceChannel
        let request: xpc_object_t
        do {
            request = try IOSCoreDeviceWire.request(
                action: action,
                deviceIdentifier: deviceIdentifier,
                version: installedVersion(),
                input: input(sideChannel)
            )
            channel = try connect(service)
        } catch {
            continuation.finish(throwing: error)
            return stream
        }
        let subscription = IOSCoreDeviceSubscription(
            action: action,
            channel: channel,
            continuation: continuation
        )
        continuation.onTermination = { _ in channel.cancel() }
        channel.stream(request) { event in
            subscription.handle(event) { try elements($0, sideChannel) }
        }
        DispatchQueue.global().asyncAfter(
            deadline: .now() + .nanoseconds(Int(min(timing.firstPushTimeoutNanoseconds, UInt64(Int.max))))
        ) {
            subscription.expireIfSilent()
        }
        return stream
    }
}

/// Bookkeeping of one stream: acknowledges every push without asking the provider to stop, and
/// finishes the consumer's stream exactly once, on the final reply, a lost connection, a push it
/// cannot read, or silence before the first push.
final class IOSCoreDeviceSubscription<Element: Sendable>: Sendable {
    private struct State {
        var received = false
        var finished = false
    }

    private let action: String
    private let channel: any IOSCoreDeviceChannel
    private let continuation: AsyncThrowingStream<Element, any Error>.Continuation
    private let state = Mutex(State())

    init(
        action: String,
        channel: any IOSCoreDeviceChannel,
        continuation: AsyncThrowingStream<Element, any Error>.Continuation
    ) {
        self.action = action
        self.channel = channel
        self.continuation = continuation
    }

    func handle(_ event: IOSCoreDeviceStreamEvent, elements: (xpc_object_t) throws -> [Element]) {
        switch event {
        case let .pushed(message):
            guard state.withLock({ current in
                current.received = true
                return !current.finished
            }) else { return }
            do {
                for element in try elements(message) {
                    continuation.yield(element)
                }
                channel.reply(to: message) {
                    xpc_dictionary_set_bool($0, IOSCoreDeviceWire.cancellationKey, false)
                }
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "CoreDevice push unreadable; action=\(self.action, privacy: .private) cause=\(error: error)"
                )
                finish(throwing: error)
            }
        case let .finalReply(reply):
            do {
                try IOSCoreDeviceWire.validate(reply, action: action)
                finish(throwing: nil)
            } catch {
                finish(throwing: error)
            }
        case let .connectionLost(interrupted):
            IOSSimulatorLog.runtime.debug(
                "CoreDevice stream lost its connection; action=\(self.action, privacy: .private) interrupted=\(interrupted, privacy: .public)"
            )
            finish(throwing: TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator CoreDevice stream ended unexpectedly.",
                retryable: true,
                details: [.init(key: "action", value: action)]
            ))
        }
    }

    func expireIfSilent() {
        guard !state.withLock({ $0.received }) else { return }
        finish(throwing: TrailError(
            code: .timeout,
            message: "The iOS Simulator CoreDevice stream sent nothing in time.",
            retryable: true,
            details: [.init(key: "action", value: action)]
        ))
    }

    private func finish(throwing error: (any Error)?) {
        guard state.withLock({ current -> Bool in
            defer { current.finished = true }
            return !current.finished
        }) else { return }
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
        channel.cancel()
    }
}

/// A CoreSimulator `SimDevice`, used only to look services up by name.
private struct IOSCoreDeviceSimDevice: @unchecked Sendable {
    // SAFETY: only `lookup:error:` is called on it, which CoreSimulator serves from any thread.
    let device: NSObject
}

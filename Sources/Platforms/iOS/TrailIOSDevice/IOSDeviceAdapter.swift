import Foundation
import TrailIOSShared
import Synchronization
import TrailIOSDeviceFrame
import TrailLogging
import TrailMedia
import TrailRuntime

/// Session adapter of physical iPhones and iPads (`ios-device:<UDID>`).
///
/// Discovery: presence from usbmuxd's `Listen` stream (cheap, no lockdown per catalog read)
/// and lockdown values read once per attach.
///
/// Sessions: one generation per Session, opened over USB when the cable is there and over
/// the network otherwise, and bound to that transport for its whole life. `livePowerState` answers
/// from presence in memory for the transport of the live generation, so pulling the cable (or the
/// Wi-Fi going away) ends the Session through the Runtime's power watch; the next lease opens the
/// next generation over whatever transport is left. Always cable priority (as on Android):
/// plugging the cable in under a live Wi-Fi generation makes `livePreferredRouteAvailable` true, and
/// the Runtime moves the Session to USB when no action runs. The adapter never reconnects by itself.
///
/// Mirror: the Session connection offers the HEVC screen stream (`ScreenStreamOutputConnection`);
/// the media sessions this daemon starts are marked under `mediaMarkerDirectory`, so a stream orphaned by
/// a killed daemon is recognised as ours and stopped on the next open, and no other client's is touched.
///
/// Trail never powers a physical device on or off: `startDevice` and `stopDevice` keep the
/// protocol defaults, which only succeed as a no-op on a device already in that state and
/// otherwise throw `capabilityUnavailable`.
public final class IOSDeviceAdapter: SessionAdapter, Sendable {
    public let adapterID = "ios-device"
    public let namespace = DeviceNamespace.iOSDevice

    /// How long an unreadable, untrusted or Developer-Mode-off answer is trusted before lockdown is asked again.
    /// The user tapping "Trust", unlocking the phone or turning Developer Mode on raises no usbmuxd event, so such
    /// an answer must not stick; a usable answer is kept until the device is replugged.
    static let failureRetryNanoseconds: UInt64 = 3_000_000_000

    private static let logger = TrailLogger(.ios, "device-discovery")
    private static let sessionLogger = TrailLogger(.ios, "device-session")

    private struct CacheEntry {
        let attachGeneration: UInt64
        let outcome: IOSLockdownOutcome
        let isFailure: Bool
        let readAtNanoseconds: UInt64
    }

    /// The generation a live Session rides on.
    private struct LiveGeneration {
        let sessionID: String
        let generation: any IOSDeviceGeneration
        let slowLink: IOSDeviceSlowLinkTracker
        /// The cable was there when this generation opened and did not come up, so it rides Wi-Fi on
        /// purpose: the cable does not count as a better route for it (no retire-and-fail loop).
        let usbFailedAtOpen: Bool
    }

    private let presence: IOSDevicePresenceMonitor
    private let lockdown: any IOSLockdownReading
    private let generations: any IOSDeviceGenerationOpening
    /// Turns the device's Wi-Fi switches on through the cable (nil: never touched).
    private let wireless: (any IOSWirelessEnabling)?
    /// Read-only sources of the Doctor's per-device checks; nil leaves the matching check out or `unknown`.
    private let ddiStatus: (any IOSDDIStatusReading)?
    private let wirelessState: (any IOSWirelessStateReading)?
    private let libraryABI: (@Sendable () -> IOSLibraryABI)?
    /// The attach generation each device's Wi-Fi switches were last handled for: once per plug.
    private let wirelessHandled = Mutex<[String: UInt64]>([:])
    /// The attach generation each device's Wi-Fi switches were turned on in by Trail: the descriptor
    /// says `wirelessSetUp` from it without reading lockdown again.
    private let wirelessTurnedOn = Mutex<[String: UInt64]>([:])
    /// Whether plugging a device turns its Wi-Fi on (daemon setting, off by default).
    private let wirelessOnPlug: WirelessOnPlugPolicy
    /// Applies the setting to the devices on the cable when it turns on.
    private let wirelessPolicyWatch = Mutex<Task<Void, Never>?>(nil)
    /// Applies the setting to a device that just became owned.
    private let wirelessOwnershipWatch = Mutex<Task<Void, Never>?>(nil)
    private let clock: any RuntimeClock
    /// Where the media sessions this daemon started are marked, one file per device; `nil` keeps them in
    /// memory only.
    private let mediaMarkerDirectory: URL?
    private let cache = Mutex<[String: CacheEntry]>([:])
    /// The DeviceKit frames of the physical devices (`resolveShellFrame`, `resolveDeviceFrame`).
    let deviceFrames = IOSDeviceFrameResolvers()
    private let live = Mutex<[DeviceID: LiveGeneration]>([:])
    /// Consecutive timeouts, with the tunnel alive, after which a device reports `slow_link`.
    private let slowLinkThreshold: Int
    /// Installs through the host's CoreDevice tooling when it is there (nil: always through the device services).
    private let hostInstaller: (any IOSDeviceHostInstalling)?
    /// A Session generation opened, closed or lost its tunnel.
    private let sessionChanges = IOSSignalBroadcast()

    public init(
        lockdown: any IOSLockdownReading,
        generations: any IOSDeviceGenerationOpening,
        wireless: (any IOSWirelessEnabling)? = nil,
        ddiStatus: (any IOSDDIStatusReading)? = nil,
        wirelessState: (any IOSWirelessStateReading)? = nil,
        libraryABI: (@Sendable () -> IOSLibraryABI)? = nil,
        wirelessOnPlug: WirelessOnPlugPolicy = WirelessOnPlugPolicy(),
        presence: IOSDevicePresenceMonitor = IOSDevicePresenceMonitor(),
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        mediaMarkerDirectory: URL? = nil,
        slowLinkThreshold: Int = IOSDeviceSlowLinkTracker.defaultThreshold,
        hostInstaller: (any IOSDeviceHostInstalling)? = nil
    ) {
        self.slowLinkThreshold = slowLinkThreshold
        self.hostInstaller = hostInstaller
        self.mediaMarkerDirectory = mediaMarkerDirectory
        self.lockdown = lockdown
        self.generations = generations
        self.wireless = wireless
        self.ddiStatus = ddiStatus
        self.wirelessState = wirelessState
        self.libraryABI = libraryABI
        self.wirelessOnPlug = wirelessOnPlug
        self.presence = presence
        self.clock = clock
        // Subscribed before the Task starts, so a change right after init is not missed.
        let policyChanges = wirelessOnPlug.changes()
        let ownershipChanges = wirelessOnPlug.ownershipChanges()
        wirelessPolicyWatch.withLock { watch in
            watch = Task { [weak self] in
                for await enabled in policyChanges {
                    guard let self else { return }
                    if enabled { applyWirelessToPluggedDevices() }
                }
            }
        }
        // A device that became owned gets its plug applied once (unowned plugs are never marked handled).
        wirelessOwnershipWatch.withLock { watch in
            watch = Task { [weak self] in
                for await _ in ownershipChanges {
                    guard let self else { return }
                    applyWirelessToPluggedDevices(resetHandled: false)
                }
            }
        }
    }

    deinit {
        wirelessPolicyWatch.withLock { $0?.cancel() }
        wirelessOwnershipWatch.withLock { $0?.cancel() }
    }

    /// Fires when a physical device appears, disappears or changes transport, and when a Session
    /// generation opens, closes or loses its tunnel (its `livePowerState` and active transport
    /// moved).
    public func catalogChanges() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let sources = [presence.changes(), sessionChanges.subscribe()]
        let forwarder = Task {
            await withTaskGroup(of: Void.self) { group in
                for source in sources {
                    group.addTask {
                        for await _ in source { continuation.yield() }
                    }
                }
            }
            // Both sources end with `shutdownAdapter()`.
            continuation.finish()
        }
        continuation.onTermination = { @Sendable _ in forwarder.cancel() }
        return stream
    }

    public func discoverDevices() async throws -> [DeviceDescriptor] {
        let present = try await presence.currentDevices()
        let udids = Set(present.map(\.udid))
        cache.withLock { cache in cache = cache.filter { udids.contains($0.key) } }

        let outcomes = await withTaskGroup(
            of: (IOSPresentDevice, IOSLockdownOutcome).self,
            returning: [(IOSPresentDevice, IOSLockdownOutcome)].self
        ) { group in
            for device in present {
                group.addTask { (device, await self.outcome(for: device)) }
            }
            var collected: [(IOSPresentDevice, IOSLockdownOutcome)] = []
            for await element in group { collected.append(element) }
            return collected
        }

        let observedAt = clock.now()
        let sessionTransports = live.withLock { live in
            Dictionary(uniqueKeysWithValues: live.map { ($0.key.nativeIdentifier, $0.value.generation.info.transport) })
        }
        let slowUDIDs = live.withLock { live in
            Set(live.filter { $0.value.slowLink.isSlow }.map(\.key.nativeIdentifier))
        }
        let turnedOn = wirelessTurnedOn.withLock { $0 }
        var descriptors: [DeviceDescriptor] = []
        for (device, outcome) in outcomes {
            do {
                descriptors.append(
                    try IOSDeviceDescriptorMapper.descriptor(
                        present: device,
                        outcome: outcome,
                        sessionTransport: sessionTransports[device.udid],
                        slowLink: slowUDIDs.contains(device.udid),
                        wirelessTurnedOn: turnedOn[device.udid] == device.attachGeneration,
                        observedMonotonicNanoseconds: observedAt
                    )
                )
            } catch {
                Self.logger.debug(
                    "physical device skipped: its descriptor is invalid",
                    ["device": .id(device.udid), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
        return descriptors.sorted(by: { $0.deviceID < $1.deviceID })
    }

    /// The Doctor's host checks, then one entry per present iPhone. Read-only: no Session, nothing
    /// written to a device, so it is safe for devices this daemon does not own. A silent usbmuxd makes
    /// the probe `unavailable`.
    public func probeHostReadiness() async throws -> HostReadinessProbe {
        let checks = IOSDeviceReadinessChecks(
            usbmuxdProbe: { [presence] in try await presence.probeUSBMuxd() },
            libraryABI: libraryABI,
            lockdown: lockdown,
            ddiStatus: ddiStatus,
            wirelessState: wirelessState,
            localNetworkAccess: { [presence] in presence.localNetworkAccess }
        )
        let hostChecks = try await checks.hostChecks()
        // A silent usbmuxd, or a library of another ABI (every lockdown read would fail), leaves
        // no iPhone usable: the platform is unavailable, not ready with unknown devices.
        let blocking = [IOSDeviceReadinessChecks.usbmuxdCode, IOSDeviceReadinessChecks.libraryCode]
        if let blocked = hostChecks.first(where: { blocking.contains($0.code) && $0.status == .blocked }) {
            return try HostReadinessProbe.unavailable(
                adapterID: adapterID,
                namespace: namespace,
                diagnostic: blocked.diagnostic ?? SafeDiagnostic(
                    code: "\(blocked.code)_unavailable",
                    message: "The iPhone host check \(blocked.code) is blocked."
                ),
                hostChecks: hostChecks
            )
        }
        let devices = try await discoverDevices()
        let present = try await presence.currentDevices()
        let physicalDevices = try await checks.run(devices: present)
        return try HostReadinessProbe.discovery(
            adapterID: adapterID,
            namespace: namespace,
            devices: devices,
            hostChecks: hostChecks,
            physicalDevices: physicalDevices
        )
    }

    public func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID.namespace == namespace,
              let device = try await discoverDevices().first(where: { $0.deviceID == deviceID })
        else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return device
    }

    public func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        let deviceID = device.deviceID
        guard deviceID.namespace == namespace else {
            throw Self.setupFailure(TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            ))
        }
        guard device.observedState == .started else {
            throw Self.setupFailure(Self.notReady(
                deviceID,
                message: "The physical device is not ready for a Session.",
                reason: device.diagnostic?.code ?? PhysicalDeviceDiagnostic.deviceDisconnected.rawValue
            ))
        }
        let udid = deviceID.nativeIdentifier
        let known: [IOSPresentDevice]
        do {
            known = try await presence.currentDevices()
        } catch {
            Self.logger.debug(
                "usbmuxd could not be read to open a session",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            throw Self.setupFailure(Self.error(for: .unavailable("usbmuxd"), deviceID: deviceID))
        }
        // USB first: the tunnel is faster and does not depend on the network (DeviceTransport order).
        let transports = known.first(where: { $0.udid == udid })?.transports ?? []

        let lockSignals = IOSSignalBroadcast()
        let sessionChanges = sessionChanges
        let events: @Sendable (IOSDeviceGenerationEvent) -> Void = { event in
            switch event {
            case .lockChanged: lockSignals.signal()
            case .tunnelLost: sessionChanges.signal()
            case let .issue(detail):
                Self.sessionLogger.debug(
                    "physical device generation: best-effort step failed",
                    ["device": .id(udid), "detail": .private(detail)]
                )
            }
        }

        var lastFailure: IOSDeviceGenerationFailure?
        let osMajorVersion = Self.majorVersion(from: device.runtime)
        if osMajorVersion == nil {
            // The mirror (CMIO) and VoiceOver host touch choices then fall back to iOS 27+ behavior.
            Self.logger.debug(
                "physical device iOS version unreadable; assuming iOS 27+ behavior",
                ["device": .id(udid), "runtime": .private(device.runtime)]
            )
        }
        for transport in transports {
            let generation: any IOSDeviceGeneration
            do {
                generation = try await generations.open(udid: udid, transport: transport, events: events)
            } catch let failure as IOSDeviceGenerationFailure {
                Self.logger.debug(
                    "physical device generation did not open",
                    ["device": .id(udid), "transport": .public(transport), "failure": .private(failure)]
                )
                switch failure {
                case .untrusted, .locked:
                    // The device refuses whatever the transport: the user must act first.
                    forgetUsableAnswer(for: udid)
                    throw Self.setupFailure(Self.error(for: failure, deviceID: deviceID))
                case .notFound, .unavailable, .other:
                    lastFailure = failure
                    continue
                }
            }
            // Which transport carries the Session: a cable pulled reopens over Wi-Fi.
            Self.logger.info(
                "physical device generation opened",
                ["device": .id(udid), "transport": .public(transport), "rsdPort": .public(generation.info.rsdPort)]
            )
            return register(
                generation, deviceID: deviceID, deviceName: device.name, osMajorVersion: osMajorVersion,
                sessionID: token.sessionID,
                usbFailedAtOpen: transport == .network && transports.contains(.usb),
                lockSignals: lockSignals,
                deviceFrameResolver: deviceFrames.frame(for: device)?.resolver
            )
        }
        throw Self.setupFailure(Self.error(
            for: lastFailure ?? .notFound("The device is not reachable over any transport."),
            deviceID: deviceID
        ))
    }

    /// Answers from presence in memory, never a device round trip (`SessionAdapter` contract): a
    /// device with a live generation is `started` only while that generation's transport is present
    /// and its tunnel was not found gone; without one, present over any transport is `started`.
    /// `nil` before the presence monitor has its first snapshot.
    public func livePowerState(of deviceID: DeviceID) async -> DeviceObservedState? {
        guard deviceID.namespace == namespace, let known = presence.knownDevices() else { return nil }
        let transports = known.first(where: { $0.udid == deviceID.nativeIdentifier })?.transports ?? []
        guard let generation = live.withLock({ $0[deviceID]?.generation }) else {
            return transports.isEmpty ? .unavailable : .started
        }
        return generation.isAlive && transports.contains(generation.info.transport) ? .started : .unavailable
    }

    /// From memory, like `livePowerState`: the live generation rides Wi-Fi, is still up, and the
    /// cable is present now (always cable priority). A generation that went to Wi-Fi because the
    /// cable failed at open never counts the cable as better.
    public func livePreferredRouteAvailable(of deviceID: DeviceID) async -> Bool {
        guard deviceID.namespace == namespace,
              let known = presence.knownDevices(),
              let live = live.withLock({ $0[deviceID] }),
              live.generation.isAlive,
              live.generation.info.transport == .network,
              !live.usbFailedAtOpen
        else { return false }
        let transports = known.first(where: { $0.udid == deviceID.nativeIdentifier })?.transports ?? []
        return transports.contains(.usb)
    }

    public func expectsTransientReconnect(of deviceID: DeviceID) async -> Bool {
        guard deviceID.namespace == namespace else { return false }
        return presence.isExpectingUSBReenumeration(of: deviceID.nativeIdentifier)
    }

    private static func majorVersion(from runtime: String) -> Int? {
        guard let versionPart = runtime.split(separator: " ").last,
              let major = Int(versionPart.split(separator: ".").first ?? "")
        else { return nil }
        return major
    }

    private func register(
        _ generation: any IOSDeviceGeneration,
        deviceID: DeviceID,
        deviceName: String,
        osMajorVersion: Int?,
        sessionID: String,
        usbFailedAtOpen: Bool,
        lockSignals: IOSSignalBroadcast,
        deviceFrameResolver: (any IOSDeviceFrameResolving)?
    ) -> IOSDeviceSessionConnection {
        let slowLink = IOSDeviceSlowLinkTracker(threshold: slowLinkThreshold) { [sessionChanges] in
            sessionChanges.signal()
        }
        live.withLock {
            $0[deviceID] = LiveGeneration(
                sessionID: sessionID, generation: generation, slowLink: slowLink, usbFailedAtOpen: usbFailedAtOpen
            )
        }
        sessionChanges.signal()
        let udid = deviceID.nativeIdentifier
        let usesCMIOStream = osMajorVersion.map { $0 <= PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion } ?? false
        let presence = self.presence
        let sessionChanges = self.sessionChanges
        let cmioOpener: IOSDeviceScreenStreamHub.CMIOStreamOpener?
        #if os(macOS)
        if usesCMIOStream {
            cmioOpener = { events in
                let stream = try await IOSDeviceCMIOScreenStream.open(
                    udid: udid,
                    deviceName: deviceName,
                    onUSBModeTransition: { window in
                        presence.expectUSBReenumeration(udid: udid, for: window)
                        // The power watch skips a device while the window is open; a signal when it
                        // closes makes it look again, so a cable pulled inside the window still ends the Session.
                        Task {
                            do {
                                try await Task.sleep(for: window + .milliseconds(250))
                            } catch {
                                Self.logger.debug(
                                    "USB reconfiguration window re-check cancelled",
                                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                                )
                                return
                            }
                            sessionChanges.signal()
                        }
                    },
                    events: events
                )
                let ready = await stream.waitUntilReady(generationAlive: { generation.isAlive })
                if !ready {
                    do {
                        try await stream.close()
                    } catch {
                        Self.logger.debug(
                            "CMIO stream close during USB reconfiguration failed",
                            ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                        )
                    }
                    throw TrailError(
                        code: .deviceNotReady,
                        message: "The device's USB screen capture mode is initializing.",
                        retryable: true,
                        details: [
                            .init(key: "deviceId", value: deviceID.rawValue),
                            .init(key: "reason", value: "cmio_usb_reconfiguration"),
                        ]
                    )
                }
                return stream
            }
        } else {
            cmioOpener = nil
        }
        #else
        cmioOpener = nil
        #endif
        return IOSDeviceSessionConnection(
            deviceID: deviceID,
            udid: udid,
            generation: generation,
            lockSignals: lockSignals,
            screenStream: IOSDeviceScreenStreamHub(
                generation: generation,
                deviceID: deviceID,
                marker: IOSDeviceMediaMarker(directory: mediaMarkerDirectory, udid: udid),
                clock: clock,
                screenGeometry: {
                    try await IOSDeviceDisplayGeometry.resolve(generation: generation, deviceID: deviceID)
                },
                cmioStreamOpener: cmioOpener
            ),
            clock: clock,
            onShutdown: { [weak self] in
                guard let self else { return }
                let removed = live.withLock { live in
                    guard live[deviceID]?.sessionID == sessionID else { return false }
                    live[deviceID] = nil
                    return true
                }
                if removed { sessionChanges.signal() }
            },
            deviceFrameResolver: deviceFrameResolver,
            slowLink: slowLink,
            supportsCommandRotation: !usesCMIOStream,
            voiceOverReadsHostTouch: osMajorVersion.map { $0 >= PhysicalDeviceVoiceOver.firstHostTouchMajorVersion } ?? true,
            hostInstaller: hostInstaller
        )
    }

    private static func error(for failure: IOSDeviceGenerationFailure, deviceID: DeviceID) -> TrailError {
        switch failure {
        case .untrusted:
            notReady(
                deviceID,
                message: "The physical device does not trust this computer. Ask the user to unlock it "
                    + "and tap Trust, then retry.",
                reason: PhysicalDeviceDiagnostic.deviceUntrusted.rawValue
            )
        case .locked:
            notReady(
                deviceID,
                message: "The physical device refused the session because it is locked. Ask the user "
                    + "to unlock it, then retry. Trail never unlocks a device.",
                reason: PhysicalDeviceDiagnostic.requiresUnlock.rawValue
            )
        case .notFound, .unavailable:
            notReady(
                deviceID,
                message: "The physical device could not be reached. Check the cable or the network, then retry.",
                reason: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue
            )
        case .other:
            notReady(
                deviceID,
                message: "The session with the physical device could not be opened. Retry; if it keeps "
                    + "failing, reconnect the device.",
                reason: "session_open_failed"
            )
        }
    }

    private static func notReady(_ deviceID: DeviceID, message: String, reason: String) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: message,
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: reason),
            ]
        )
    }

    /// Nothing was left behind: a generation that did not open closed its own tunnel.
    private static func setupFailure(_ error: TrailError) -> SessionSetupFailure {
        SessionSetupFailure(error: error, resourceAbsenceProven: true)
    }

    public func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    public func shutdownAdapter() async -> [CleanupFailure] {
        // The Runtime shut every Session down before this; finishing the signal ends the
        // forwarders of `catalogChanges()`.
        presence.stop()
        sessionChanges.finish()
        return []
    }

    /// Once per plug of a trusted device on the cable: turns its Wi-Fi switches on, so the device
    /// stays reachable over Wi-Fi when the cable goes (Finder's and Xcode's switches, set by Trail;
    /// the owner chose automatic over a button). In the background: discovery never waits for it.
    private func enableWirelessOnce(for device: IOSPresentDevice) {
        // Off: the plug is not marked handled, so turning the setting on applies to it.
        guard wirelessOnPlug.isEnabled, let wireless, device.transports.contains(.usb) else { return }
        // A device this daemon does not own is not touched nor marked handled: it is applied once
        // when it becomes owned.
        let deviceID: DeviceID
        do {
            deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: device.udid)
        } catch {
            Self.logger.debug(
                "Wi-Fi on plug skipped: device id invalid",
                ["device": .id(device.udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return
        }
        // Already reachable over Wi-Fi: nothing to turn on, and the plug counts as handled whoever
        // uses the device, so a switch the user turns off by hand stays off.
        if device.transports.contains(.network) {
            wirelessHandled.withLock { $0[device.udid] = device.attachGeneration }
            return
        }
        guard wirelessOnPlug.mayChange(deviceID) else {
            Self.logger.debug("Wi-Fi on plug skipped: device not in use here", ["device": .id(device.udid)])
            return
        }
        guard markWirelessHandled(udid: device.udid, generation: device.attachGeneration) else { return }
        let udid = device.udid
        let generation = device.attachGeneration
        Task { [weak self] in
            do {
                try await self?.switchWirelessOn(wireless, udid: udid, generation: generation)
            } catch {
                Self.logger.debug(
                    "physical device Wi-Fi could not be turned on",
                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
    }

    /// Marks the plug of `udid` as handled; false when it already was, so a plug turns the switches
    /// on once whoever asks (the policy on plug, or an explicit "Use over Wi‑Fi").
    private func markWirelessHandled(udid: String, generation: UInt64) -> Bool {
        wirelessHandled.withLock { handled in
            guard handled[udid] != generation else { return false }
            handled[udid] = generation
            return true
        }
    }

    /// Turns the device's Wi-Fi switches on through the cable and logs what changed. The one place
    /// that does it, for the plug policy and for the explicit request.
    private func switchWirelessOn(
        _ wireless: any IOSWirelessEnabling,
        udid: String,
        generation: UInt64
    ) async throws {
        let switches = try await wireless.enableWireless(udid: udid, transport: .usb)  // only ever through the cable
        // Set up now, by Trail's own write (or already on): the descriptor says so without another read.
        let changed = wirelessTurnedOn.withLock { turnedOn in
            guard turnedOn[udid] != generation else { return false }
            turnedOn[udid] = generation
            return true
        }
        if changed { sessionChanges.signal() }
        if switches.enabled.isEmpty {
            Self.logger.debug("physical device Wi-Fi already on", ["device": .id(udid)])
        } else {
            Self.logger.info(
                "physical device Wi-Fi turned on through the cable",
                ["device": .id(udid), "switches": .private(switches.enabled.joined(separator: ",")), "count": .public(switches.enabled.count)]
            )
        }
    }

    /// The setting just turned on: every trusted device on the cable now gets its Wi-Fi switched on
    /// once, as if it had just been plugged.
    private func applyWirelessToPluggedDevices(resetHandled: Bool = true) {
        if resetHandled { wirelessHandled.withLock { $0.removeAll() } }
        guard let known = presence.knownDevices() else {
            Self.logger.debug("Wi-Fi on plug turned on before the presence had a snapshot; the next plug applies")
            return
        }
        for device in known where device.transports.contains(.usb) {
            let trusted = cache.withLock { cache in
                cache[device.udid].map { $0.attachGeneration == device.attachGeneration && !$0.isFailure } ?? false
            }
            // A device without a good lockdown answer yet is applied when discovery reads it.
            if trusted { enableWirelessOnce(for: device) }
        }
    }

    /// A device that refused a Session as untrusted or locked no longer matches a usable lockdown answer
    /// read earlier in this plug (the trust was cleared, the phone locked: neither raises a usbmuxd event).
    /// Drops that answer and asks for a new discovery, so the catalog says what the device needs. Only a
    /// usable answer is dropped: a failure already cached signals nothing, so a retrying open cannot
    /// feed its own next try through the catalog.
    private func forgetUsableAnswer(for udid: String) {
        let dropped = cache.withLock { cache -> Bool in
            guard let entry = cache[udid], !entry.isFailure else { return false }
            cache[udid] = nil
            return true
        }
        if dropped { sessionChanges.signal() }
    }

    private func outcome(for device: IOSPresentDevice) async -> IOSLockdownOutcome {
        let now = clock.now()
        let cached = cache.withLock { $0[device.udid] }
        if let cached, cached.attachGeneration == device.attachGeneration,
           !cached.isFailure || now &- cached.readAtNanoseconds < Self.failureRetryNanoseconds
        {
            return cached.outcome
        }

        let outcome: IOSLockdownOutcome
        let isFailure: Bool
        do {
            let values = try await lockdown.readValues(udid: device.udid, transport: device.activeTransport)
            outcome = .values(values)
            enableWirelessOnce(for: device)
            // Developer Mode turned on (restart + "Turn On") raises no usbmuxd event either: an answer that still
            // needs the user is asked again like a failure, or the device would stay unavailable until replugged.
            isFailure = values.developerModeEnabled == false
        } catch let failure as IOSLockdownFailure {
            Self.logger.debug(
                "lockdown read failed",
                ["device": .id(device.udid), "failure": .private(failure)]
            )
            isFailure = true
            switch failure {
            case .untrusted: outcome = .untrusted
            case .locked: outcome = .locked
            case let .notFound(message), let .other(message): outcome = .unreadable(message)
            }
        } catch {
            Self.logger.debug(
                "lockdown read failed unexpectedly",
                ["device": .id(device.udid), "error.type": .type(of: error), "error": .error(error)]
            )
            isFailure = true
            outcome = .unreadable("internal")
        }
        cache.withLock {
            $0[device.udid] = CacheEntry(
                attachGeneration: device.attachGeneration,
                outcome: outcome,
                isFailure: isFailure,
                readAtNanoseconds: now
            )
        }
        return outcome
    }
}

// MARK: Use over Wi-Fi (explicit request)

extension IOSDeviceAdapter: PhysicalDeviceWirelessUsing {
    /// "Use over Wi-Fi" for an iPhone on its cable: turns the same two switches the plug policy turns
    /// (Finder's "Show this iPhone when on Wi-Fi" and Xcode's "Connect via network") for this Mac, now,
    /// whatever the global setting says and whoever owns the device: the person asked. Returns once
    /// the switches are on; the phone then announces itself on the network and the route shows on the
    /// device catalog (there is no route to wait for on the host as there is on Android).
    public func useWirelessConnection(for deviceID: DeviceID) async throws {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let wireless else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail cannot turn on the Wi-Fi of an iPhone without its device library.",
                details: [.init(key: "capability", value: "wirelessSwitches")]
            )
        }
        let udid = deviceID.nativeIdentifier
        let device: IOSPresentDevice?
        do {
            device = try await presence.currentDevices().first { $0.udid == udid }
        } catch {
            Self.logger.debug(
                "Use over Wi-Fi: usbmuxd unreachable",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            throw Self.wirelessError(
                message: "The physical device could not be reached. Check the cable, then retry.",
                diagnostic: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue,
                deviceID: deviceID,
                retryable: true
            )
        }
        guard let device else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        // Already reachable over Wi-Fi: nothing to turn on, and the plug counts as handled.
        if device.transports.contains(.network) {
            _ = markWirelessHandled(udid: udid, generation: device.attachGeneration)
            return
        }
        guard device.transports.contains(.usb) else {
            throw Self.needsCable(deviceID)
        }
        _ = markWirelessHandled(udid: udid, generation: device.attachGeneration)
        do {
            try await switchWirelessOn(wireless, udid: udid, generation: device.attachGeneration)
        } catch let failure as IOSLockdownFailure {
            // Not turned on: the plug is not handled, so the policy (or another request) may still try.
            unmarkWirelessHandled(udid: udid, generation: device.attachGeneration)
            Self.logger.debug(
                "Use over Wi-Fi refused by the device",
                ["device": .id(udid), "failure": .private(failure)]
            )
            throw Self.wirelessError(for: failure, deviceID: deviceID)
        } catch {
            unmarkWirelessHandled(udid: udid, generation: device.attachGeneration)
            throw error
        }
    }

    private func unmarkWirelessHandled(udid: String, generation: UInt64) {
        wirelessHandled.withLock { handled in
            if handled[udid] == generation { handled[udid] = nil }
        }
    }

    private static func needsCable(_ deviceID: DeviceID) -> TrailError {
        wirelessError(
            message: "Use over Wi‑Fi starts from a USB cable: plug the phone in.",
            diagnostic: PhysicalDevicePairingDiagnostic.wirelessNeedsCable.rawValue,
            deviceID: deviceID,
            retryable: false
        )
    }

    private static func wirelessError(for failure: IOSLockdownFailure, deviceID: DeviceID) -> TrailError {
        switch failure {
        case .untrusted:
            wirelessError(
                message: "The physical device does not trust this computer. Ask the user to unlock it "
                    + "and tap Trust, then retry.",
                diagnostic: PhysicalDeviceDiagnostic.deviceUntrusted.rawValue,
                deviceID: deviceID,
                retryable: true
            )
        case .locked:
            wirelessError(
                message: "The physical device is locked. Ask the user to unlock it, then retry. "
                    + "Trail never unlocks a device.",
                diagnostic: PhysicalDeviceDiagnostic.requiresUnlock.rawValue,
                deviceID: deviceID,
                retryable: true
            )
        case .notFound:
            // The cable went away while asking.
            needsCable(deviceID)
        case .other:
            // No diagnostic of its own: the client says something went wrong and offers a retry.
            TrailError(
                code: .deviceNotReady,
                message: "The physical device did not turn its Wi‑Fi on. Retry; if it keeps failing, "
                    + "reconnect the device.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
    }

    private static func wirelessError(
        message: String,
        diagnostic: String,
        deviceID: DeviceID,
        retryable: Bool
    ) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: message,
            retryable: retryable,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "diagnostic", value: diagnostic),
                .init(key: "reason", value: diagnostic),
            ]
        )
    }
}

extension IOSDeviceAdapter: PhysicalDeviceDisconnectionExplaining {
    public func disconnectionExplanation(for deviceID: DeviceID) -> SafeDiagnostic? {
        guard deviceID.namespace == namespace else { return nil }
        return IOSNetworkLossExplanation.diagnostic(
            reason: presence.networkLossReason(of: deviceID.nativeIdentifier),
            localNetworkAccess: presence.localNetworkAccess
        )
    }
}

extension IOSDeviceAdapter: PhysicalDeviceDeferredPresenceReporting {
    public func deferredNetworkDeviceIDs() -> Set<DeviceID> {
        Set(presence.deferredNetworkUDIDs().compactMap { udid in
            try? DeviceID(namespace: namespace, nativeIdentifier: udid)
        })
    }
}

/// VoiceOver on a physical iPhone/iPad.
enum PhysicalDeviceVoiceOver {
    /// The first iOS major version where VoiceOver reads touches that come from the host. On iOS 26 they reach the app
    /// under VoiceOver and never VoiceOver itself. Decided by the version,
    /// like `usesCMIOStream`, not by a per-touch configuration read.
    static let firstHostTouchMajorVersion = 27
}

import CryptoKit
import TrailIOSShared
import Foundation
import Synchronization
import TrailIOSDeviceFrame
import TrailLogging
import TrailRuntime

/// The Session connection of a physical iPhone for one generation: the tunnel is the
/// substrate, `ping` is a round trip over it, and the lock state comes from the generation's
/// monitor (`PasswordProtected` re-read on SpringBoard's lock-state notification), pushed to the
/// `deviceLock` topic through `deviceLockChanges()`. Trail never unlocks the device.
///
/// The screen mirror is the HEVC display stream of the same tunnel, through `openScreenStream()`:
/// one device stream per connection, opened with the first subscriber and stopped on the device when the
/// last one leaves (a media session also holds the iPhone microphone), after the check that no other
/// client's stream runs. `shutdown()` stops it, confirmed, before the tunnel closes.
/// Geometry and screenshots (`ScreenOutputConnection`): the screen's size comes from lockdown, the PNG from the
/// device's screen-capture service, which does not start a media session (the microphone stays free). A
/// screenshot always goes through that service, even with the mirror open: 1-5 s over Wi-Fi, a known latency
/// that a frame of the stream could later spare.
/// Touch input is the universal HID service of the same tunnel, no media session: see
/// `IOSDeviceSessionConnection+Input.swift`. Keys, buttons and element input and perception
/// arrive as further capabilities.
///
/// The generation is bound to one transport. Losing that transport is not this connection's
/// business: the adapter's `livePowerState` answers from presence in memory and the Runtime's
/// power watch ends the Session; the next lease opens the next generation.
public final class IOSDeviceSessionConnection: DeviceLockChangeObserving, SessionContextBindingConnection, ScreenStreamOutputConnection, ScreenOutputConnection, Sendable {
    static let logger = TrailLogger(.ios, "device-session")

    public let deviceID: DeviceID
    public let udid: String
    public let info: IOSDeviceGenerationInfo

    let generation: any IOSDeviceGeneration
    let clock: any RuntimeClock
    private let lockSignals: IOSSignalBroadcast
    let screenStream: IOSDeviceScreenStreamHub
    private let onShutdown: @Sendable () -> Void
    /// The device's DeviceKit frame (`resolveDeviceFrame`); nil when its hardware model is unknown.
    let deviceFrameResolver: (any IOSDeviceFrameResolving)?
    /// The application operations (`IOSDeviceSessionConnection+Applications.swift`); nil when the generation offers
    /// no device tools (a fake without them), which answers `capability_unavailable`.
    let applications: IOSDeviceApplicationProvider?
    /// The foreground application read (`IOSDeviceSessionConnection+ApplicationContext.swift`); nil without device tools.
    let applicationContext: IOSDeviceApplicationContextProvider?
    /// The remote accessibility connection; nil when the generation cannot open the service (a fake).
    let remoteAX: IOSDeviceRemoteAXSession?
    /// Which process runs an application; the remote accessibility service reads by pid. Nil without device tools.
    let processLookup: IOSDeviceApplicationProcessLookup?
    /// The Session's view of this generation (app under test, confirmation), bound by the Runtime right after
    /// creation (`SessionContextBindingConnection`).
    let sessionBinding: IOSDeviceSessionBinding
    /// Exits this connection asked for, read by the crash watcher.
    public let expectedExits: IOSDeviceExpectedExits
    /// Fired after each launch, activation, URL or input action Trail performs: the application context and the log
    /// companion look again on it.
    public let activity: IOSDeviceActivitySignal
    /// Fired after each launch, activation or URL (with the launched pid when the device gave one): the crash watch's
    /// cue. Input does not fire it.
    public let processStarts = IOSDeviceProcessStartSignal()
    /// The generation's device tools with the large tables (process lists, installed apps) read once for every
    /// consumer at a time (`IOSDeviceSharedReads`); nil when the generation offers no device tools (a fake).
    let sharedReads: IOSDeviceSharedReads?
    /// What the tool providers keep for this generation (the log ring): it ends with the connection.
    public let attachments = IOSDeviceGenerationAttachments()
    /// How the device is held, for the geometry and its change signal.
    let orientationWatch: IOSDeviceOrientationWatch
    /// Whether `devicecontrol` can turn the device by command (iOS 27+; no-op on iOS 26).
    let supportsCommandRotation: Bool
    /// Whether VoiceOver reads touches from the host (iOS 27+); false on iOS 26 (`PhysicalDeviceVoiceOver`).
    public let voiceOverReadsHostTouch: Bool
    /// The one teardown of this generation; later callers wait for it before reporting absence.
    let teardown = Mutex<Task<SessionTeardownReport, Never>?>(nil)
    /// The mirror's live contact and the screen edge it began on: a contact that begins on an edge goes, whole,
    /// through Indigo's digitizer marked with that edge (system edge gesture); any other through the touchscreen.
    let pointerContact = Mutex<(gestureID: String, edge: IOSDeviceScreenEdge, point: IOSDevicePanelPoint)?>(nil)
    /// The mirror's live multi-finger gesture (2...5 fingers through the multi-contact report) and the contacts
    /// last sent, so a mismatched phase is refused and teardown lifts every finger still down.
    let multiFingerContact = Mutex<(gestureID: String, contacts: [IOSDeviceTouchContact])?>(nil)
    /// Each live finger's report 0x09 contact identifier, new for every landing (`DigitizerContactIdentifiers`).
    let contactIdentifiers = Mutex(DigitizerContactIdentifiers())
    /// Whether the interface draws sideways, as last read for how the device is held and the selected app: the
    /// screen geometry turns with it, and point input converts by it synchronously (`panelPoint(fromScreen:)`).
    let interfaceTurn = Mutex<IOSDeviceInterfaceTurn?>(nil)
    /// Whether a VoiceOver multi-touch gesture has a finger down: its first frame re-reads `interfaceTurn`, once.
    let voiceOverGestureDown = Mutex(false)
    /// The interface's point grid as the last tree read found it (`IOSDeviceUIGrid`): with iPad Display Zoom it is
    /// larger than lockdown's panel, and `screenViewportInPoints()` divides by it without reading the tree again.
    let uiGrid = Mutex<IOSDeviceUIGrid?>(nil)

    init(
        deviceID: DeviceID,
        udid: String,
        generation: any IOSDeviceGeneration,
        lockSignals: IOSSignalBroadcast,
        screenStream: IOSDeviceScreenStreamHub,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        onShutdown: @escaping @Sendable () -> Void,
        deviceFrameResolver: (any IOSDeviceFrameResolving)? = nil,
        applicationPolicy: IOSDeviceApplicationPolicy? = nil,
        slowLink: IOSDeviceSlowLinkTracker? = nil,
        remoteAXTimeouts: (request: Duration, probe: Duration)? = nil,
        supportsCommandRotation: Bool = true,
        voiceOverReadsHostTouch: Bool = true,
        hostInstaller: (any IOSDeviceHostInstalling)? = nil
    ) {
        self.clock = clock
        self.deviceID = deviceID
        self.udid = udid
        self.info = generation.info
        self.generation = generation
        self.lockSignals = lockSignals
        self.screenStream = screenStream
        self.onShutdown = onShutdown
        self.deviceFrameResolver = deviceFrameResolver
        self.supportsCommandRotation = supportsCommandRotation
        self.voiceOverReadsHostTouch = voiceOverReadsHostTouch
        let binding = IOSDeviceSessionBinding()
        let exits = IOSDeviceExpectedExits()
        sessionBinding = binding
        expectedExits = exits
        // Without an injected policy (tests) the Session's own answers apply, failing closed until bound.
        let policy = applicationPolicy ?? binding.policy(expectedExits: exits)
        let reads = (generation as? any IOSDeviceServices).map { IOSDeviceSharedReads(base: $0, udid: udid) }
        sharedReads = reads
        applications = reads.map {
            IOSDeviceApplicationProvider(
                services: $0,
                deviceID: deviceID,
                udid: udid,
                policy: policy,
                slowLink: slowLink,
                generationAlive: { generation.isAlive },
                hostInstaller: hostInstaller
            )
        }
        let activity = IOSDeviceActivitySignal()
        self.activity = activity
        applicationContext = reads.map {
            IOSDeviceApplicationContextProvider(
                services: $0,
                deviceID: deviceID,
                udid: udid,
                clock: clock,
                generationAlive: { generation.isAlive },
                wakeUps: { [activity.subscribe(), lockSignals.subscribe()] }
            )
        }
        remoteAX = generation.remoteAXOpener.map {
            IOSDeviceRemoteAXSession(
                opener: $0, deviceID: deviceID, generationAlive: { generation.isAlive },
                requestTimeout: remoteAXTimeouts?.request ?? IOSDeviceRemoteAXSession.defaultRequestTimeout,
                probeTimeout: remoteAXTimeouts?.probe ?? IOSDeviceRemoteAXSession.defaultProbeTimeout)
        }
        processLookup = reads.map { IOSDeviceApplicationProcessLookup(services: $0) }
        orientationWatch = IOSDeviceOrientationWatch(deviceID: udid, clock: clock) {
            try await generation.orientation(.read)
        }
    }

    public var transport: DeviceTransport { info.transport }

    public func ping() async throws {
        guard teardown.withLock({ $0 == nil }) else {
            throw notReady("The physical device session is closed.", reason: "session_closed")
        }
        do {
            try await generation.ping()
        } catch {
            Self.logger.debug(
                "physical device tunnel round trip failed",
                [
                    "device": .id(udid),
                    "transport": .public(info.transport),
                    "error.type": .type(of: error),
                    "error": .error(error),
                ]
            )
            throw notReady(
                "The connection to the physical device was lost.",
                reason: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue
            )
        }
    }

    public func deviceLockState() async -> DeviceLockState {
        // Unknown (the lock read failed; the generation retries it shortly) never passes for
        // unlocked: lock-gated capabilities answer "still preparing" and the caller retries.
        generation.lockState() ?? .unlocking
    }

    public func deviceLockChanges() async throws -> AsyncStream<Void> {
        lockSignals.subscribe()
    }

    public func screenGeometry() async throws -> ScreenGeometry {
        guard teardown.withLock({ $0 == nil }) else {
            throw notReady("The physical device session is closed.", reason: "session_closed")
        }
        let screen = try await IOSDeviceDisplayGeometry.resolve(generation: generation, deviceID: deviceID)
        guard let held = await orientationWatch.current() else {
            interfaceTurn.withLock { $0 = nil }
            return screen
        }
        let panel = try ScreenGeometry(
            viewportInScreenPoints: screen.viewportInScreenPoints,
            pixelSize: screen.pixelSize,
            scale: screen.scale,
            devicePhysicalOrientation: held,
            display: screen.display,
            cornerRadii: screen.cornerRadii
        )
        // The phone reports how it is held, never the interface's rotation: held sideways, the selected app's root
        // frame says whether the interface turned. Turned, the geometry is the simulator's: landscape
        // viewport over the portrait panel's native buffer with its `contentRotation` (`IOSSingleDisplayTurn`).
        guard held == .landscapeLeft || held == .landscapeRight else {
            interfaceTurn.withLock {
                $0 = IOSDeviceInterfaceTurn(held: held, applicationID: nil, uiIsLandscape: false, readAt: clock.now())
            }
            return panel
        }
        let applicationID = await sessionBinding.selectedApplicationID()
        let known = interfaceTurn.withLock { $0 }
        let now = clock.now()
        let uiIsLandscape: Bool
        if screenStream.framesAreUpright, let visible = screenStream.currentVisiblePixels {
            // An upright CMIO stream already reflects the live UI orientation (including SpringBoard and App
            // Switcher, whose AX root frame stays portrait on iPad even when drawn in landscape).
            uiIsLandscape = visible.width > visible.height
            interfaceTurn.withLock {
                $0 = IOSDeviceInterfaceTurn(
                    held: held, applicationID: applicationID, uiIsLandscape: uiIsLandscape, readAt: now)
            }
        } else if let known, known.isCurrent(held: held, applicationID: applicationID, now: now) {
            uiIsLandscape = known.uiIsLandscape
        } else if let root = await interfaceRootFrame(applicationID: applicationID, panel: panel.viewportInScreenPoints) {
            uiIsLandscape = root.width > root.height
            interfaceTurn.withLock {
                $0 = IOSDeviceInterfaceTurn(
                    held: held, applicationID: applicationID, uiIsLandscape: uiIsLandscape, readAt: now)
            }
        } else {
            // Unreadable now (no app selected, locked, service busy): the panel, read again next time.
            interfaceTurn.withLock { $0 = nil }
            return panel
        }
        return uiIsLandscape ? try Self.turned(panel) : panel
    }

    /// The root frame that tells the interface's turn: the selected app's; with none selected (a CLI call opens
    /// its own Session), the app that draws on screen, found by one hit test at a point inside both the portrait
    /// and the landscape UI (`min(width, height) / 2` on both axes). That process is on screen, so reading its root
    /// is safe. nil when nothing can be read now (logged).
    private func interfaceRootFrame(applicationID: String?, panel: ScreenRect) async -> CGRect? {
        do {
            if let applicationID { return try await applicationRootFrame(applicationID: applicationID) }
            let (remoteAX, _) = try await requireReadableAccessibility()
            let side = min(panel.width, panel.height) / 2
            return try await remoteAX.withReader { reader in
                guard let hit = try await reader.hitTest(at: CGPoint(x: side, y: side)) else { return nil }
                let root = try await reader.applicationRoot(pid: hit.object.pid)
                return try await reader.node(root, parentIndex: nil, depth: 0)?.node.frame
            }
        } catch {
            Self.logger.debug(
                "interface turn unreadable; geometry stays the panel",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)])
            return nil
        }
    }

    /// `panel` turned for a sideways interface: the viewport and pixels swap, the native buffer is kept as the
    /// display's with the quarter turns that bring it upright (landscape-right 1, landscape-left 3, measured on
    /// the simulator).
    static func turned(_ panel: ScreenGeometry) throws -> ScreenGeometry {
        let turns = panel.devicePhysicalOrientation == .landscapeRight ? 1 : 3
        guard let native = panel.pixelSize else { return panel }
        let viewport = panel.viewportInScreenPoints
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: viewport.height, height: viewport.width),
            pixelSize: ScreenPixelSize(width: native.height, height: native.width),
            scale: panel.scale,
            devicePhysicalOrientation: panel.devicePhysicalOrientation,
            display: ScreenDisplay(
                identifier: 1, panelCount: 1, posture: nil, nativePixelSize: native, contentRotation: turns),
            cornerRadii: panel.cornerRadii)
    }

    /// A point normalized in the screen geometry's space (the interface's, turned when it draws sideways) to the
    /// portrait panel the HID digitizer wants. Synchronous, for the mirror's live pointer.
    func panelPoint(fromScreen point: NormalizedPoint) -> NormalizedPoint {
        guard let turn = interfaceTurn.withLock({ $0 }), turn.uiIsLandscape else { return point }
        let panel = IOSDeviceAXCoordinates.panelPoint(fromUI: point.x, point.y, held: turn.held, uiIsLandscape: true)
        return (try? NormalizedPoint(x: panel.x, y: panel.y)) ?? point
    }

    public func captureScreenshot() async throws -> PlatformScreenshot {
        // The geometry read (cached in portrait, an AX hit test when sideways) runs beside the capture, not before it.
        async let geometryRead = screenGeometry()
        let png: Data
        do {
            png = try await generation.captureScreenshotPNG()
        } catch {
            Self.logger.debug(
                "physical device screenshot failed",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            if let failure = error as? IOSDeviceMediaFailure {
                // Only a lost tunnel retires the Session; any other failure leaves the device and the Session fine.
                throw IOSDeviceFailureContainment.mediaError(failure, call: .screenshot, deviceID: deviceID)
            }
            throw IOSDeviceFailureContainment.mediaError(
                .other(String(describing: type(of: error))), call: .screenshot, deviceID: deviceID
            )
        }
        let geometry = try await geometryRead
        let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        let screenshotGeometry = try Self.reconciledScreenshotGeometry(geometry, forPNG: png)
        return try PlatformScreenshot(png: png, geometry: screenshotGeometry, sha256: digest)
    }

    /// Reconciles `geometry` with the actual PNG dimensions returned by the device's screen-capture service
    /// (for example iPad Display Zoom "More Space", which renders at 2778×1940 while lockdown reports the
    /// native 2388×1668 panel, or when orientation changed between geometry read and capture).
    private static func reconciledScreenshotGeometry(_ geometry: ScreenGeometry, forPNG png: Data) throws -> ScreenGeometry {
        let parsedSize = try PNGHeader.pixelSize(in: png)
        guard geometry.pixelSize != parsedSize else { return geometry }
        let scale = geometry.scale
        let display: ScreenDisplay? = try geometry.display.map { existing in
            let native = parsedSize.width > parsedSize.height
                ? try ScreenPixelSize(width: parsedSize.height, height: parsedSize.width)
                : parsedSize
            return try ScreenDisplay(
                identifier: existing.identifier,
                panelCount: existing.panelCount,
                posture: existing.posture,
                nativePixelSize: native,
                contentRotation: existing.contentRotation
            )
        }
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(parsedSize.width) / scale,
                height: Double(parsedSize.height) / scale
            ),
            pixelSize: parsedSize,
            scale: scale,
            devicePhysicalOrientation: geometry.devicePhysicalOrientation,
            display: display,
            cornerRadii: geometry.cornerRadii
        )
    }

    public func openScreenStream() async throws -> any PlatformScreenStreamSubscription {
        guard teardown.withLock({ $0 == nil }) else {
            throw notReady("The physical device session is closed.", reason: "session_closed")
        }
        return try await screenStream.openScreenStream()
    }

    public func shutdown() async -> SessionTeardownReport {
        let generation = generation
        let lockSignals = lockSignals
        let screenStream = screenStream
        let onShutdown = onShutdown
        let task = teardown.withLock { teardown -> Task<SessionTeardownReport, Never> in
            if let teardown { return teardown }
            let task = Task<SessionTeardownReport, Never> {
                // The device's media session first: stopping it needs the tunnel.
                let mirror = await screenStream.shutdown()
                orientationWatch.finish()
                // The accessibility connection says goodbye while the tunnel is still up.
                await remoteAX?.shutdown()
                await self.liftLiveMultiFingerContacts()
                await attachments.existing(IOSDeviceVoiceOverObservation.self)?.close()
                await attachments.existing(IOSDeviceVoiceOverSpeech.self)?.close()
                await generation.close()
                lockSignals.finish()
                activity.finish()
                processStarts.finish()
                sharedReads?.finish()
                onShutdown()
                // The tunnel closes with the generation; what can stay on the device is a media session whose
                // stop was not confirmed (it dies by its timeout, and the next open stops it as our orphan).
                return mirror
            }
            teardown = task
            return task
        }
        return await task.value
    }

    func notReady(_ message: String, reason: String) -> TrailError {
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
}

/// A turn by hand is read by the orientation watch while somebody observes the geometry.
extension IOSDeviceSessionConnection: ScreenGeometryChangeObserving {
    public func screenGeometryChanges() async throws -> AsyncStream<Void> {
        guard teardown.withLock({ $0 == nil }) else {
            throw notReady("The physical device session is closed.", reason: "session_closed")
        }
        guard screenStream.framesAreUpright else {
            return orientationWatch.changes()
        }
        let orientation = orientationWatch.changes()
        let picture = screenStream.pictureOrientationChanges()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let forwarder = Task {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for await _ in orientation { continuation.yield() }
                    }
                    group.addTask {
                        for await _ in picture { continuation.yield() }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                forwarder.cancel()
            }
        }
    }
}

/// The interface's point grid as a tree read found it: the app root's frame when it differs from lockdown's viewport
/// (iPad Display Zoom "More Space": 1389×970 over a 1194×834 panel). It holds while the device is held the same way and
/// lockdown reports the same viewport; a turn, or a new tree read after Display Zoom changed, replaces it.
struct IOSDeviceUIGrid: Sendable, Equatable {
    let lockdownViewport: ScreenRect
    let held: DevicePhysicalOrientation?
    let viewport: ScreenRect

    func viewport(for geometry: ScreenGeometry) -> ScreenRect? {
        guard geometry.viewportInScreenPoints == lockdownViewport,
              geometry.devicePhysicalOrientation == held
        else { return nil }
        return viewport
    }
}

/// The interface's turn as last read (`IOSDeviceSessionConnection.screenGeometry()`).
struct IOSDeviceInterfaceTurn: Sendable, Equatable {
    let held: DevicePhysicalOrientation
    let applicationID: String?
    let uiIsLandscape: Bool
    let readAt: UInt64

    /// How long a turn read from whatever app is on screen holds (any app may come to the front meanwhile); a
    /// selected app's holds until the device turns or another app is selected.
    static let onScreenLifetimeNanoseconds: UInt64 = 1_000_000_000

    func isCurrent(held: DevicePhysicalOrientation, applicationID: String?, now: UInt64) -> Bool {
        guard self.held == held, self.applicationID == applicationID else { return false }
        return applicationID != nil || now &- readAt < Self.onScreenLifetimeNanoseconds
    }
}

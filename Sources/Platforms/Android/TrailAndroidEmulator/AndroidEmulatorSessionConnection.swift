import Foundation
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime
import TrailScreenRecording
/// Where the Session's Runner is. A device with a screen lock keeps its user's storage locked
/// after boot, and Android does not start the Runner (not direct-boot aware) until its user
/// unlocks it: the Session then comes up `locked`, turns `unlocking` when the unlock is seen and
/// the Runner starts, and `ready` once it answers. A Runner that cannot start after the unlock
/// leaves the Session `failed`; its ping then fails and the Runtime retires it. A restart from
/// Trail reboots the device inside the Session (`rebooting`): the Runner is gone until the new
/// boot, which comes up `locked` or `unlocking` like a new Session would.
enum AndroidSessionRunnerPhase: Sendable {
    case locked
    case unlocking
    case rebooting
    case ready(any AndroidRunnerSessionCapabilityConnection)
    case failed(TrailError)
}

/// The provider's half of a restart inside the Session: the reboot itself, and bringing a Runner
/// back on the new boot (or the unlock watcher on a locked one). `resumeRunner` returns whether
/// the new boot is locked.
struct AndroidSessionRestarter: Sendable {
    let reboot: @Sendable () async throws -> DeviceRestartResult
    let resumeRunner: @Sendable (AndroidEmulatorSessionConnection, String?) async -> Bool
}

/// Public Runtime connection whose shutdown includes both channel and Instrumentation resources.
///
/// The warm Runner owns Geometry, Perception and Input. Screenshot remains a bounded host-side
/// ADB operation so that no PNG ever crosses the Runner control protocol. A pixel-size mismatch
/// may be the one transient read-only rotation race; it receives exactly one fresh geometry plus
/// screenshot attempt. All operations share one Session admission lifetime, and all other errors
/// deliberately escape unchanged for `TrailRuntime` retirement policy.
///
/// Before the Runner is ready (a locked device) the screen stays fully usable: geometry is read
/// over ADB, the stream and screenshots work, and touch and keyboard input go through the
/// Emulator's gRPC so the user can unlock the device through the mirror. What only the Runner
/// can do fails with `device_not_ready` / `device_locked` until it is ready.
actor AndroidEmulatorSessionConnection:
    ApplicationConnection,
    ApplicationContextConnection,
    ScreenOutputConnection,
    PerceptionOutputConnection,
    InputConnection,
    ScreenStreamOutputConnection,
    VisualOutputConnection,
    AndroidRunnerAccessibilityToolsConnection,
    AndroidRunnerClipboardToolsConnection,
    AndroidRunnerRegionalToolsConnection,
    DeviceFrameOutputConnection,
    DeviceOrientationConnection,
    DeviceFoldConnection,
    DeviceLockConnection,
    ProtectedScreenConnection,
    DeviceRestartInSessionConnection
{
    private var runnerPhase: AndroidSessionRunnerPhase {
        didSet {
            guard case .ready = runnerPhase, !runnerReadyWaiters.isEmpty else { return }
            let waiters = runnerReadyWaiters
            runnerReadyWaiters.removeAll()
            for waiter in waiters {
                waiter.yield()
                waiter.finish()
            }
        }
    }
    /// Signals opened without the Runner (locked, rebooting) that end once it is ready, so their
    /// observer opens them again with the Runner's pushes (`runnerReadySignal`).
    private var runnerReadyWaiters: [AsyncStream<Void>.Continuation] = []
    /// How this Session reboots its device and brings a Runner back (the provider's); nil makes
    /// the restart fail `capability_unavailable`.
    private var restarter: AndroidSessionRestarter?
    /// Where this device's TalkBack restore record lives; set once after publication.
    private var talkBackRestore: (deviceID: DeviceID, files: AndroidTalkBackRestoreFiles)?
    private let cleanup: AndroidRunnerSessionCleanup
    private let screenshotCapturer: AndroidScreenshotCapturer
    private let adbPath: String
    private let serial: String
    private let screenshotDeadlineNanoseconds: UInt64
    private let deviceFrameResolver: any AndroidDeviceFrameResolving
    private let avdName: String
    private let clock: any RuntimeClock
    private let streamHub: (any AndroidScreenStreamHubbing)?
    private let synchronizationGate: AndroidSynchronizationObservationGate
    private let applicationProvider: AndroidApplicationProvider
    private let applicationContextProvider: AndroidApplicationContextProvider
    private let commandExecutor: any AndroidCommandExecuting
    /// The fold authority of a real two-panel foldable (Pixel Fold family); nil for every other
    /// device, whose fold calls fail `capability_unavailable`. Owned by this generation: its
    /// Emulator connection closes with the Session.
    private let fold: AndroidHostFoldController?
    /// The generation's gRPC connection to the Emulator (owned and closed by cleanup), as the
    /// input it injects before the Runner is ready. Nil only in tests that never touch that input.
    private let emulatorInput: (@Sendable () throws -> any AndroidEmulatorInputting)?
    /// The same connection as the sensors, GPS and status it reads and overrides (shake, held orientation).
    private let emulatorControl: (@Sendable () throws -> any AndroidEmulatorControlling)?
    /// The Emulator's host frame over that same connection, the first screenshot source.
    private let hostFrame: (any AndroidHostFrameCapturing)?
    /// The native panel and interface rotation for that input, read over ADB at most once per
    /// `inputLayoutLifetimeNanoseconds`: an interactive drag sends a touch per frame.
    private var inputLayout: (layout: AndroidEmulatorInputLayout, readAt: UInt64)?
    private static let inputLayoutLifetimeNanoseconds: UInt64 = 1_000_000_000
    /// TalkBack as the guest reports it, read at most once per `screenReaderStateLifetimeNanoseconds`
    /// (it runs before every input). Dropped on every change Trail makes.
    var talkBackObservation: (observation: AndroidTalkBackObservation, readAt: UInt64)?
    /// TalkBack `versionName` per package, read once per Session (it picks the keymap).
    var talkBackVersions: [String: String] = [:]
    private static let screenReaderStateLifetimeNanoseconds: UInt64 = 1_000_000_000
    /// Past TalkBack's double-tap window (ViewConfiguration's 300 ms) plus its focus speech start.
    private static let screenReaderFocusSettleNanoseconds: UInt64 = 450_000_000

    // Actor reentrancy lets an operation suspend while `adb exec-out` is alive. This admission
    // count makes that whole operation part of the Session lifetime, so teardown cannot prove
    // absence and return while a host-side screenshot subprocess still owns resources.
    private var isClosing = false
    /// The live pointer gesture in flight and the fingers still down (as of the last frame). It always
    /// runs on the Emulator's gRPC `sendTouch`.
    private var pointerGesture: (gestureID: String, contacts: [InteractivePointerContact])?

    private var activeOperationCount = 0
    private var operationDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var shutdownTask: Task<SessionTeardownReport, Never>?

    init(
        connection: (any AndroidRunnerSessionCapabilityConnection)?,
        cleanup: AndroidRunnerSessionCleanup,
        screenshotCapturer: AndroidScreenshotCapturer,
        adbPath: String,
        serial: String,
        screenshotDeadlineNanoseconds: UInt64,
        deviceFrameResolver: any AndroidDeviceFrameResolving = AndroidAVDDeviceFrameResolver(),
        avdName: String = "unknown",
        streamHub: (any AndroidScreenStreamHubbing)? = nil,
        synchronizationGate: AndroidSynchronizationObservationGate =
            AndroidSynchronizationObservationGate(),
        applicationProvider: AndroidApplicationProvider? = nil,
        applicationContextProvider: AndroidApplicationContextProvider? = nil,
        commandExecutor: any AndroidCommandExecuting = AndroidSubprocessCommandExecutor(),
        fold: AndroidHostFoldController? = nil,
        emulatorInput: (@Sendable () throws -> any AndroidEmulatorInputting)? = nil,
        emulatorControl: (@Sendable () throws -> any AndroidEmulatorControlling)? = nil,
        hostFrame: (any AndroidHostFrameCapturing)? = nil,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
    ) {
        self.hostFrame = hostFrame
        runnerPhase = connection.map { .ready($0) } ?? .locked
        self.fold = fold
        self.emulatorInput = emulatorInput
        self.emulatorControl = emulatorControl
        self.cleanup = cleanup
        self.screenshotCapturer = screenshotCapturer
        self.adbPath = adbPath
        self.serial = serial
        self.screenshotDeadlineNanoseconds = screenshotDeadlineNanoseconds
        self.deviceFrameResolver = deviceFrameResolver
        self.avdName = avdName
        self.streamHub = streamHub
        self.synchronizationGate = synchronizationGate
        self.commandExecutor = commandExecutor
        self.applicationProvider = applicationProvider
            ?? AndroidApplicationProvider(
                adbPath: adbPath,
                serial: serial,
                commandExecutor: commandExecutor,
            )
        self.applicationContextProvider = applicationContextProvider
            ?? AndroidApplicationContextProvider(
                serial: serial,
                adbPath: adbPath,
                commandExecutor: commandExecutor,
                clock: clock,
                generation: 1,
            )
        self.clock = clock
    }

    /// The Runner's round trip once it is ready; before that, an ADB round trip proves the host
    /// substrate the locked Session runs on (the stream, screenshots and input).
    func ping() async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        switch runnerPhase {
        case let .ready(connection):
            try await connection.ping()
        case .locked, .unlocking:
            try await pingHost()
        case .rebooting:
            // ADB drops out while the guest reboots; the restart itself bounds the boot.
            return
        case let .failed(error):
            throw error
        }
    }

    /// Lease fence: a locked Session's stream and input need no Runner.
    func confirmLeaseReadiness() async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        switch runnerPhase {
        case let .ready(connection):
            try await connection.ping()
        case .locked, .unlocking, .rebooting:
            return
        case let .failed(error):
            throw error
        }
    }

    func deviceLockState() -> DeviceLockState {
        switch runnerPhase {
        case .locked: .locked
        case .unlocking: .unlocking
        // Not a lock: the restart says itself (`device_restarting` and the device's transition).
        case .ready, .failed, .rebooting: .unlocked
        }
    }

    /// The Emulator's own host composition (gRPC `streamScreenshot`, `getScreenshot`) draws
    /// `FLAG_SECURE` windows: the mirror shows the lock screen, so nothing stands in for it. An
    /// Android device (scrcpy, `screencap`) captures them black and answers false.
    nonisolated var captureShowsProtectedScreens: Bool { true }

    /// The top-most window the guest keeps out of capture (`FLAG_SECURE`), read over ADB in one
    /// shell round trip, so it answers while the device is locked (no Runner) too.
    func protectedScreen() async throws -> ProtectedScreen? {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", AndroidProtectedScreenReader.shellScript],
                outputLimitBytes: 256 * 1_024
            ),
            timeoutNanoseconds: min(screenshotDeadlineNanoseconds, 5_000_000_000)
        )
        guard result.termination.succeeded else {
            Self.debugLog(
                "android_protected_screen_read_failed serial=\(serial) "
                    + "termination=\(result.termination) stderr=\(result.standardError.prefix(240))"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator did not answer the protected screen read over ADB.",
                retryable: true,
                details: [.init(key: "operation", value: "android-protected-screen")]
            )
        }
        return AndroidProtectedScreenReader.protectedScreen(from: result.standardOutput)
    }

    /// Set once by the provider after publication.
    func attachRestarter(_ restarter: AndroidSessionRestarter) {
        self.restarter = restarter
    }

    var talkBackRestoreTarget: (deviceID: DeviceID, files: AndroidTalkBackRestoreFiles)? { talkBackRestore }

    /// Set once by the provider after publication; puts back TalkBack a dead daemon left on.
    func attachTalkBackRestore(deviceID: DeviceID, files: AndroidTalkBackRestoreFiles) async {
        talkBackRestore = (deviceID, files)
        await restoreTalkBack(.acquisition, deviceID: deviceID, files: files)
    }

    /// Reboots the device with the Session alive: the Runner goes first (absence proven), the
    /// stream, its Emulator connection and every lease stay, so the mirror shows the boot. Once the
    /// new boot is ready the Session comes back like a new one would: `unlocking` while its Runner
    /// starts, or `locked` until its user unlocks it.
    func restartInSession() async throws -> DeviceRestartResult {
        try Task.checkCancellation()
        guard !isClosing else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "The Android Emulator Session is shutting down.",
                retryable: true
            )
        }
        guard let restarter else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Android Session cannot restart its device in place.",
                details: [.init(key: "capability", value: "restartInSession")]
            )
        }
        if case .rebooting = runnerPhase {
            throw TrailError(
                code: .deviceNotReady,
                message: "The device is already restarting.",
                retryable: true,
                details: [.init(key: "reason", value: TrailError.deviceRestartingReason)]
            )
        }
        if case let .failed(error) = runnerPhase { throw error }
        runnerPhase = .rebooting
        Self.debugLog("android_session_restart_begin serial=\(serial)")
        let released = await cleanup.releaseRunner()
        guard released.resourceAbsenceProven else {
            let error = TrailError(
                code: .runnerUnavailable,
                message: "The Android Runner could not be stopped before the restart.",
                retryable: true,
                details: released.failures.prefix(4).map { .init(key: "cleanupResource", value: $0.resource) }
            )
            runnerPhase = .failed(error)
            throw error
        }
        let result: DeviceRestartResult
        do {
            result = try await restarter.reboot()
        } catch {
            let mapped = (error as? TrailError) ?? TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator restart failed.",
                retryable: true
            )
            Self.debugLog("android_session_restart_failed serial=\(serial) code=\(mapped.code.rawValue)")
            runnerPhase = .failed(mapped)
            throw mapped
        }
        guard !isClosing else { return result }
        await applicationContextProvider.deviceRebooted()
        let locked = await restarter.resumeRunner(self, result.device.bootIdentity)
        Self.debugLog("android_session_restart_booted serial=\(serial) locked=\(locked)")
        return result
    }

    /// The new boot is up: `locked` waits for its user, `unlocking` while the Runner starts.
    func finishReboot(locked: Bool) {
        guard case .rebooting = runnerPhase else { return }
        runnerPhase = locked ? .locked : .unlocking
    }

    /// The device was unlocked and the Runner is starting.
    func beginUnlocking() {
        guard case .locked = runnerPhase else { return }
        runnerPhase = .unlocking
    }

    /// The Runner started after the unlock. The stream keeps running across the switch; input
    /// moves to the Runner from here on.
    func activateRunner(_ connection: any AndroidRunnerSessionCapabilityConnection) {
        switch runnerPhase {
        case .locked, .unlocking:
            runnerPhase = .ready(connection)
        case .ready, .failed, .rebooting:
            Self.debugLog("android_runner_activation_ignored serial=\(serial)")
        }
    }

    /// The Runner could not start after the unlock: the Session fails its next ping.
    func failRunner(_ error: TrailError) {
        switch runnerPhase {
        case .locked, .unlocking:
            runnerPhase = .failed(error)
        case .ready, .failed, .rebooting:
            return
        }
    }

    func screenGeometry() async throws -> ScreenGeometry {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await currentGeometry()
    }

    func captureScreenshot() async throws -> PlatformScreenshot {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        let deadline = Self.addingClamped(
            screenshotDeadlineNanoseconds,
            to: clock.now(),
        )
        let initialGeometry = try await screenshotGeometry(before: deadline)
        do {
            return try await captureScreenshot(using: initialGeometry, before: deadline)
        } catch let error as TrailError where Self.isRotationGeometryMismatch(error) {
            // A device can rotate between the authenticated screen read and `adb screencap`.
            // This is read-only, so one fresh pair is safe. Do not retry PNG validity, ADB,
            // timeout, cancellation, Runner, or semantic errors.
            try Task.checkCancellation()
            let rotatedGeometry = try await screenshotGeometry(before: deadline)
            guard rotatedGeometry != initialGeometry else { throw error }
            return try await captureScreenshot(using: rotatedGeometry, before: deadline)
        }
    }

    /// Resolve frame art from the AVD skin independently of the media pipeline. The geometry is
    /// read from the same authenticated Runner connection as the stream, so the frame response
    /// cannot claim a stale orientation/epoch after a device rotation.
    func resolveDeviceFrame() async throws -> PlatformDeviceFrame? {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        // The shell is drawn with the interface unturned; the client turns the picture into it.
        let geometry = try AndroidSingleDisplay.natural(try await currentGeometry())
        try Task.checkCancellation()
        return await deviceFrameResolver.resolveDeviceFrame(
            forAVDName: avdName,
            screenGeometry: geometry
        )
    }

    func capturePerception(
        _ request: PerceptionRequest,
    ) async throws -> PlatformPerceptionObservation {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        let connection = try runner(for: "perception")
        let observation = try await synchronizationGate.withObservation {
            try await connection.capturePerception(request)
        }
        guard fold != nil else { return observation }
        return PlatformPerceptionObservation(
            applicationID: observation.applicationID,
            geometry: try Self.withoutRunnerDisplay(observation.geometry),
            nodes: observation.nodes,
            truncated: observation.truncated,
            truncationReason: observation.truncationReason,
            keyboardVisible: observation.keyboardVisible
        )
    }

    /// A foldable's display is the lit panel's (`AndroidHostFoldController.decorate`), never the
    /// Runner's single-panel one: an observation the fold does not decorate goes without one.
    private static func withoutRunnerDisplay(_ geometry: ScreenGeometry) throws -> ScreenGeometry {
        try geometry.withoutDisplay()
    }

    func supportsAccessibilityTools() async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let connection = try runnerIfReady(),
              let toolsConnection = connection as? any AndroidRunnerAccessibilityToolsConnection
        else {
            return false
        }
        return try await toolsConnection.supportsAccessibilityTools()
    }

    func captureAccessibilityTree(
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) async throws -> AndroidRunnerAccessibilitySnapshot {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let toolsConnection = try runner(for: "accessibility")
            as? any AndroidRunnerAccessibilityToolsConnection
        else {
            throw runnerToolCapabilityUnavailable("accessibility")
        }
        let snapshot = try await synchronizationGate.withObservation {
            try await toolsConnection.captureAccessibilityTree(
                maximumNodeCount: maximumNodeCount,
                maximumDepth: maximumDepth,
            )
        }
        guard fold != nil else { return snapshot }
        return AndroidRunnerAccessibilitySnapshot(
            geometry: try Self.withoutRunnerDisplay(snapshot.geometry),
            nodes: snapshot.nodes,
            applicationID: snapshot.applicationID,
            truncationReason: snapshot.truncationReason
        )
    }

    func hitTestAccessibility(
        at point: NormalizedPoint,
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) async throws -> AndroidRunnerAccessibilityHitTest {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let toolsConnection = try runner(for: "accessibility")
            as? any AndroidRunnerAccessibilityToolsConnection
        else {
            throw runnerToolCapabilityUnavailable("accessibility")
        }
        let hit = try await synchronizationGate.withObservation {
            try await toolsConnection.hitTestAccessibility(
                at: point,
                maximumNodeCount: maximumNodeCount,
                maximumDepth: maximumDepth,
            )
        }
        guard fold != nil else { return hit }
        return AndroidRunnerAccessibilityHitTest(
            geometry: try Self.withoutRunnerDisplay(hit.geometry),
            node: hit.node
        )
    }

    func supportsClipboardTools() async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let connection = try runnerIfReady(),
              let toolsConnection = connection as? any AndroidRunnerClipboardToolsConnection
        else {
            return false
        }
        return try await toolsConnection.supportsClipboardTools()
    }

    func supportsClipboardWrite() async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let connection = try runnerIfReady(),
              let toolsConnection = connection as? any AndroidRunnerClipboardToolsConnection
        else {
            return false
        }
        return try await toolsConnection.supportsClipboardWrite()
    }

    func screenReaderEvents(since: UInt64?) async throws -> AndroidRunnerScreenReaderEvents {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let connection = try runner(for: "screenReader") as? any AndroidRunnerScreenReaderConnection else {
            throw runnerToolCapabilityUnavailable("screenReader")
        }
        return try await connection.screenReaderEvents(since: since)
    }

    func focusScreenReader(at point: NormalizedPoint) async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let connection = try runner(for: "screenReader") as? any AndroidRunnerScreenReaderConnection else {
            throw runnerToolCapabilityUnavailable("screenReader")
        }
        return try await connection.focusScreenReader(at: point)
    }

    func readClipboard() async throws -> String {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let toolsConnection = try runner(for: "clipboard")
            as? any AndroidRunnerClipboardToolsConnection
        else {
            throw runnerToolCapabilityUnavailable("clipboard")
        }
        return try await toolsConnection.readClipboard()
    }

    @discardableResult
    func writeClipboard(_ text: String) async throws -> Int {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let toolsConnection = try runner(for: "clipboard")
            as? any AndroidRunnerClipboardToolsConnection
        else {
            throw runnerToolCapabilityUnavailable("clipboard")
        }
        return try await toolsConnection.writeClipboard(text)
    }

    func supportsRegionalTools() async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let connection = try runnerIfReady(),
              let toolsConnection = connection as? any AndroidRunnerRegionalToolsConnection
        else {
            return false
        }
        return try await toolsConnection.supportsRegionalTools()
    }

    func readLocales() async throws -> [String] {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let toolsConnection = try runner(for: "regional")
            as? any AndroidRunnerRegionalToolsConnection
        else {
            throw runnerToolCapabilityUnavailable("regional")
        }
        return try await toolsConnection.readLocales()
    }

    func readSupportedRegional() async throws -> AndroidRunnerRegionalSupported {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let toolsConnection = try runner(for: "regional")
            as? any AndroidRunnerRegionalToolsConnection
        else {
            throw runnerToolCapabilityUnavailable("regional")
        }
        return try await toolsConnection.readSupportedRegional()
    }

    func writeLocales(_ languages: [String]) async throws -> [String] {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let toolsConnection = try runner(for: "regional")
            as? any AndroidRunnerRegionalToolsConnection
        else {
            throw runnerToolCapabilityUnavailable("regional")
        }
        return try await toolsConnection.writeLocales(languages)
    }

    func openScreenStream() async throws -> any PlatformScreenStreamSubscription {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let streamHub else { throw streamCapabilityUnavailable() }
        let geometry = try await currentGeometry()
        try Task.checkCancellation()
        return try streamHub.openScreenStream(geometry: geometry)
    }

    func openVisualObservation() async throws -> any PlatformVisualObservationSubscription {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let streamHub else { throw streamCapabilityUnavailable() }
        let geometry = try await currentGeometry()
        try Task.checkCancellation()
        return try AndroidSynchronizationVisualSubscription(
            upstream: streamHub.openVisualObservation(geometry: geometry),
            gate: synchronizationGate,
        )
    }

    /// The Runtime grounds an element query on the Perception snapshot the caller reads (the
    /// Runner's own tree), with the one rule every platform shares: free text names an
    /// identifier first, then the visible text, whole or as the agent projection cut it. The
    /// Runner then resolves the grounded identifier, label or text with its role and ordinal.
    nonisolated var elementGrounding: ElementGrounding { .runtime }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        if request.action == .physical(.shake) {
            return try await performShake(actionID: request.actionID)
        }
        // Hardware keys exist below the guest: the Emulator injects them whatever the Runner's
        // phase, as the device's own buttons would be pressed.
        if case let .physical(action) = request.action, case .pressButton = action {
            return try await performLockedInput(request)
        }
        // A key with modifiers goes in below the guest too, whatever the Runner's phase: the
        // Emulator holds each modifier down around the key (`chord`), as a hardware keyboard does;
        // the Runner's key injection carries no meta state.
        if case let .physical(.pressKey(_, modifiers)) = request.action, !modifiers.isEmpty {
            if case .rebooting = runnerPhase { throw TrailError.deviceRestarting(capability: "input") }
            return try await performLockedInput(request)
        }
        // Several fingers go in below the guest too, whatever the Runner's phase: the Emulator's
        // `sendTouch` takes them all at once (MT0), and TalkBack sees them as fingers on the glass.
        if case let .physical(.multiTouch(gesture)) = request.action {
            if case .rebooting = runnerPhase { throw TrailError.deviceRestarting(capability: "input") }
            let started = clock.now()
            let touches = try await lockedInputDriver().multiTouch(gesture)
            return PlatformActionResult(
                resolution: nil,
                resolutionNanoseconds: 0,
                dispatchNanoseconds: clock.now() &- started,
                touches: touches
            )
        }
        switch runnerPhase {
        case let .ready(connection):
            // With TalkBack on, touch goes in as a finger on the glass, below the guest, so the
            // screen reader sees it exactly as on a device: a tap moves its focus, a double tap
            // activates. The Runner injects past the accessibility filter.
            if let reader = try await screenReaderTouchRequest(for: request) {
                if let focus = reader.focusFirst {
                    // TalkBack activates (double tap) or long-presses (double tap and hold) the
                    // item that has its focus, wherever the finger lands: a person touches the
                    // element first. Wait out the double-tap window so that touch stays a tap.
                    try await lockedInputDriver().perform(.tap(point: focus))
                    try await clock.sleep(
                        untilMonotonicNanoseconds: Self.addingClamped(
                            Self.screenReaderFocusSettleNanoseconds, to: clock.now()
                        )
                    )
                }
                if reader.twoFingers, case let .physical(.swipe(from, to, duration)) = reader.request.action {
                    let started = clock.now()
                    try await screenReaderInputDriver().twoFingerSwipe(
                        from: from,
                        to: to,
                        nanoseconds: duration.milliseconds &* 1_000_000
                    )
                    return PlatformActionResult(
                        resolution: nil,
                        resolutionNanoseconds: 0,
                        dispatchNanoseconds: clock.now() &- started
                    )
                }
                return try await performLockedInput(reader.request)
            }
            do {
                return try await connection.performInput(request)
            } catch let error as TrailError where error.code == .targetNotActionable {
                // The keyguard's PIN/password entry is no editable field to accessibility, so the
                // Runner types nothing there ("no focused editable field"). Keys reach it, as on
                // the locked phase: retry through the Emulator, only for keyboard input refused before
                // anything was typed, and only while the lock screen's entry is up.
                guard case let .physical(action) = request.action,
                      Self.isKeyboardInput(action),
                      try await protectedScreen()?.kind.asksForCredential == true
                else { throw error }
                Self.debugLog("android_lock_screen_keyboard_via_emulator serial=\(serial)")
                return try await performLockedInput(request)
            }
        case .locked, .unlocking:
            return try await performLockedInput(request)
        case .rebooting:
            throw TrailError.deviceRestarting(capability: "input")
        case let .failed(error):
            throw error
        }
    }

    static func isKeyboardInput(_ action: PhysicalInputAction) -> Bool {
        switch action {
        case .typeFocused, .pressKey: true
        default: false
        }
    }

    /// A hardware button a person holds live, injected by the Emulator below the guest whatever
    /// the Runner's phase.
    func performHardwareButton(_ button: HardwareButton, phase: HardwareButtonPhase) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        if case .rebooting = runnerPhase {
            throw TrailError.deviceRestarting(capability: "hardwareButton")
        }
        try await lockedInputDriver().perform(button, phase: phase)
    }

    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        if case .rebooting = runnerPhase {
            throw TrailError.deviceRestarting(capability: "interactivePointer")
        }
        if case let .failed(error) = runnerPhase {
            throw error
        }
        if let active = pointerGesture, active.gestureID == event.gestureID {
            try await sendPointer(event)
        } else {
            guard pointerGesture == nil else {
                throw TrailError(
                    code: .claimConflict,
                    message: "An interactive pointer gesture is already active."
                )
            }
            try await beginPointerGesture(event)
        }
    }

    /// Every live pointer gesture, one finger or several, goes through the Emulator's gRPC `sendTouch`:
    /// panel touch, below the guest; ~13 ms per frame vs ~75 ms through the Runner. The Runner takes no
    /// part in it (no engine fallback).
    private func beginPointerGesture(_ event: InteractivePointerEvent) async throws {
        guard event.contacts.allSatisfy({ $0.phase == .began }) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The interactive pointer phase is stale or out of order."
            )
        }
        try await sendPointer(event)
    }

    /// Sends one frame and keeps the gesture's fingers; the final frame ends it, also
    /// when it fails (keeping it would refuse every next touch).
    private func sendPointer(_ event: InteractivePointerEvent) async throws {
        // How long each live frame takes through the Emulator: the mirror's finger lags by this much.
        let started = ContinuousClock.now
        defer {
            let elapsed = ContinuousClock.now - started
            let milliseconds = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
            Self.debugLog(
                "android_pointer_frame gesture=\(event.gestureID) phases=\(event.contacts.map { "\($0.phase)" }.joined(separator: ",")) ms=\(String(format: "%.1f", milliseconds))"
            )
        }
        do {
            try await logEmulatorPointer(event)
            try await lockedInputDriver().perform(event)
        } catch {
            if event.isFinal { pointerGesture = nil }
            throw error
        }
        pointerGesture = event.isFinal
            ? nil
            : (event.gestureID, event.contacts.filter { $0.phase != .ended && $0.phase != .cancelled })
    }

    /// Where the fingers were asked and where they go in the Emulator's touch space: the trail of a
    /// multi-finger report, end to end with the mirror's own log. Only the frames that change the
    /// finger set (a finger down or up) and only when more than one finger is involved.
    /// Diagnostic only: a failed layout read must never keep any frame from being sent.
    private func logEmulatorPointer(_ event: InteractivePointerEvent) async throws {
        guard event.fingerCount > 1, event.contacts.contains(where: { $0.phase != .moved }) else { return }
        do {
            let layout = try await currentInputLayout()
            let asked = event.contacts.map { "\($0.id):(\(String(format: "%.3f", $0.point.x)),\(String(format: "%.3f", $0.point.y)))\($0.phase)" }
            let sent = event.points.map { point -> String in
                let touch = layout.touchCoordinate(of: point)
                return "(\(touch.x),\(touch.y))"
            }
            Self.debugLog(
                "android_multi_finger_pointer gesture=\(event.gestureID) fingers=\(event.fingerCount) asked=\(asked.joined(separator: " ")) sent=\(sent.joined(separator: " ")) touchSpace=\(layout.touchWidth)x\(layout.touchHeight) native=\(layout.nativeWidth)x\(layout.nativeHeight) rotation=\(layout.surfaceRotation)"
            )
        } catch {
            Self.debugLog(
                "android_multi_finger_pointer gesture=\(event.gestureID) layout_unreadable error=\(error)"
            )
        }
    }

    /// Lifts the fingers of a live pointer gesture still down; best-effort, logged.
    private func liftPointerGesture() async {
        guard let active = pointerGesture else { return }
        pointerGesture = nil
        do {
            let lift = try InteractivePointerEvent(
                gestureID: active.gestureID,
                sequence: UInt64.max,
                contacts: active.contacts.map { try InteractivePointerContact(id: $0.id, phase: .ended, point: $0.point) }
            )
            try await lockedInputDriver().perform(lift)
        } catch {
            AndroidLog.runner.debug("android_pointer_gesture_release_failed gesture=\(active.gestureID, privacy: .private) error=\(error: error)")
        }
    }

    /// Physical input before the Runner is ready is injected by the Emulator; element input needs
    /// the Runner's view of the screen.
    private func performLockedInput(
        _ request: PlatformInputActionRequest
    ) async throws -> PlatformActionResult {
        guard case let .physical(action) = request.action else {
            throw lockedError(capability: "elementInput")
        }
        let started = clock.now()
        try await lockedInputDriver().perform(action)
        return PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: 0,
            dispatchNanoseconds: clock.now() &- started
        )
    }

    private func lockedInputDriver() throws -> AndroidEmulatorInputDriver {
        guard let emulatorInput else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Input before the Android Runner is ready needs the Emulator's control connection.",
                details: [.init(key: "capability", value: "lockedInput")],
            )
        }
        return AndroidEmulatorInputDriver(
            input: emulatorInput,
            layout: { [self] in try await self.currentInputLayout() },
            clock: clock
        )
    }

    private func currentInputLayout() async throws -> AndroidEmulatorInputLayout {
        if let inputLayout,
           clock.now() &- inputLayout.readAt < Self.inputLayoutLifetimeNanoseconds
        {
            return inputLayout.layout
        }
        let read = try await displayGeometryReader.readWithRotation()
        let touchPanel: AndroidEmulatorTouchPanel?
        do {
            touchPanel = try emulatorInput?().touchPanel
        } catch {
            // The touch that follows fails on the same connection; the layout falls back to the panel.
            Self.debugLog("android_emulator_touch_panel_read_failed serial=\(serial) error=\(error)")
            touchPanel = nil
        }
        let layout = try AndroidEmulatorInputLayout(
            uprightGeometry: read.geometry,
            surfaceRotation: read.surfaceRotation,
            touchPanel: touchPanel
        )
        inputLayout = (layout, clock.now())
        return layout
    }

    /// The touch a person would make for `request` while TalkBack explores by touch (see
    /// `AndroidScreenReaderTouchRouting`).
    private func screenReaderTouchRequest(
        for request: PlatformInputActionRequest
    ) async throws -> AndroidScreenReaderTouchRouting.Plan? {
        try await AndroidScreenReaderTouchRouting.plan(
            for: request,
            exploresTouch: { await self.screenReaderExploresTouch() },
            viewport: { try await self.currentGeometry().viewportInScreenPoints }
        )
    }

    /// Whether TalkBack (or any service) explores by touch: `touch_exploration_enabled`, read over
    /// ADB and kept briefly, since an interactive drag asks once per frame and TalkBack itself
    /// takes ~2.5 s to bind. A failed read counts as off, logged: input then keeps its usual path.
    private func screenReaderExploresTouch() async -> Bool {
        do {
            return try await observeTalkBack().exploresTouch
        } catch {
            Self.debugLog("android_screen_reader_state_read_failed serial=\(serial) error=\(error)")
            return false
        }
    }

    /// One ADB round trip for TalkBack's install, enablement and touch exploration, cached for
    /// `screenReaderStateLifetimeNanoseconds`.
    func observeTalkBack() async throws -> AndroidTalkBackObservation {
        if let talkBackObservation,
           clock.now() &- talkBackObservation.readAt < Self.screenReaderStateLifetimeNanoseconds
        {
            return talkBackObservation.observation
        }
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", AndroidTalkBackObservation.shellScript],
                outputLimitBytes: 8 * 1_024
            ),
            timeoutNanoseconds: 3_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator did not answer the screen reader read over ADB.",
                retryable: true,
                details: [.init(key: "operation", value: "android-talkback-state")]
            )
        }
        let observation = AndroidTalkBackObservation(shellOutput: result.standardOutput)
        talkBackObservation = (observation, clock.now())
        return observation
    }

    func forgetTalkBackObservation() {
        talkBackObservation = nil
    }

    /// One `adb shell` script for the screen reader, inside the Session's lifetime.
    func shell(_ script: String, operation: String) async throws -> String {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", script],
                outputLimitBytes: 64 * 1_024
            ),
            timeoutNanoseconds: 10_000_000_000
        )
        guard result.termination.succeeded else {
            Self.debugLog(
                "android_screen_reader_shell_failed serial=\(serial) operation=\(operation) "
                    + "termination=\(result.termination) stderr=\(result.standardError.prefix(240))"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator did not answer over ADB.",
                retryable: true,
                details: [.init(key: "operation", value: operation)]
            )
        }
        return result.standardOutput
    }

    /// The Emulator's own input, which TalkBack's input filter sees (the Runner's injection
    /// bypasses it).
    func screenReaderInputDriver() throws -> AndroidEmulatorInputDriver {
        try lockedInputDriver()
    }

    private func performShake(actionID: String) async throws -> PlatformActionResult {
        let resolutionStarted = clock.now()
        if case let .ready(connection) = runnerPhase {
            try await connection.ping()
        } else {
            try await pingHost()
        }
        try Task.checkCancellation()
        let resolutionFinished = clock.now()
        let dispatchStarted = resolutionFinished
        let serial = serial
        let control = try sensorControl()
        // Shake around the way the device is held, and put it back that way: a shake must not
        // turn a device held in landscape upright.
        let held = await heldGravity()
        let swings = held.shakeSamples

        let primary: Result<Void, any Error>
        do {
            for value in swings {
                try await control.setSensor(.acceleration, values: value)
                try await clock.sleep(
                    untilMonotonicNanoseconds: Self.addingClamped(60_000_000, to: clock.now())
                )
            }
            primary = .success(())
        } catch {
            primary = .failure(error)
        }

        // Cleanup must outlive caller cancellation once a sensor mutation may have been sent.
        let restore = Task {
            try await control.setSensor(.acceleration, values: held.acceleration)
        }
        do {
            try await restore.value
        } catch {
            Self.debugLog(
                "android_shake_restore_failed serial=\(serial) action_id=\(actionID) "
                    + "error.type=\(String(reflecting: type(of: error)))"
            )
        }

        do {
            try primary.get()
        } catch {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "Android Shake may have executed, but its sensor sequence did not complete.",
                details: [
                    .init(key: "actionId", value: actionID),
                    .init(key: "cause", value: String(reflecting: type(of: error))),
                ]
            )
        }
        return PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: resolutionFinished - resolutionStarted,
            dispatchNanoseconds: clock.now() - dispatchStarted
        )
    }

    /// Holds the device in `orientation` by setting the emulator's accelerometer, the sensor the
    /// guest turns its interface by (an app or the home screen that keeps portrait does not turn,
    /// as on a phone). The Runner reads the same sensor back into the screen geometry.
    ///
    /// A foldable turns through its Emulator model rotation instead (the fold controller), the one
    /// its poses hold: the accelerometer follows it and the orientation reads back from the host.
    func setDeviceOrientation(_ orientation: DevicePhysicalOrientation) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        if let fold, await fold.canDriveModel {
            try await fold.setOrientation(orientation)
            return
        }
        let gravity = try AndroidHeldGravity(orientation.validatedHeld())
        try await sensorControl().setSensor(.acceleration, values: gravity.acceleration)
    }

    // MARK: Fold

    /// The fold is read and moved on the host (the Emulator's model) with the lit panel read from
    /// the guest; no Runner is involved, so a locked device folds too.
    func foldState() async throws -> DeviceFoldState {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await requireFold().state()
    }

    func changeFold(_ request: DeviceFoldChangeRequest) async throws -> DeviceFoldState {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await requireFold().change(request)
    }

    func driveFold(_ drive: DeviceFoldDrive) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try await requireFold().drive(drive)
    }

    private func requireFold() throws -> AndroidHostFoldController {
        guard let fold else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Android device has a single built-in display and no fold to read or "
                    + "move (generic foldable profiles only crop one display on the host).",
                details: [
                    .init(key: "capability", value: "fold"),
                    .init(key: "reason", value: "single_built_in_display"),
                ]
            )
        }
        return fold
    }

    /// The way the device is held now, as the Runner reads its accelerometer; upright when the
    /// reading is unavailable or flat (a shake then swings around upright).
    private func heldGravity() async -> AndroidHeldGravity {
        // Only the Runner reads the accelerometer back; before it is ready, upright.
        guard case let .ready(connection) = runnerPhase else { return .upright }
        do {
            let reported = try await connection.screenGeometry().devicePhysicalOrientation
            return AndroidHeldGravity(reported: reported)
        } catch {
            Self.debugLog(
                "android_held_orientation_unavailable serial=\(serial) "
                    + "error.type=\(String(reflecting: type(of: error)))"
            )
            return .upright
        }
    }

    /// The Emulator's gRPC control for the sensors; there is no console fallback.
    private func sensorControl() throws -> any AndroidEmulatorControlling {
        guard let emulatorControl else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Android Emulator's control endpoint is not available. Restart the device from Trail.",
                details: [.init(key: "reason", value: "emulator_control_endpoint_unavailable")]
            )
        }
        return try emulatorControl()
    }

    private static func debugLog(_ message: String) {
        AndroidLog.runner.debug("\(message, privacy: .private)")
    }

    func listInstalledApplications() async throws -> [InstalledApplication] {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await applicationProvider.listInstalledApplications()
    }

    func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await applicationProvider.applicationIcon(applicationID)
    }

    func installApplication(at bundleURL: URL) async throws -> String? {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await applicationProvider.installApplication(at: bundleURL)
    }

    func uninstallApplication(_ applicationID: String) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try await applicationProvider.uninstallApplication(applicationID)
    }

    func launchApplication(
        _ applicationID: String,
        options: ApplicationLaunchOptions,
    ) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try requireUnlocked(capability: "launchApplication")
        try await applicationProvider.launchApplication(applicationID, options: options)
    }

    func activateApplication(_ applicationID: String) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try requireUnlocked(capability: "activateApplication")
        try await applicationProvider.activateApplication(applicationID)
    }

    func terminateApplication(_ applicationID: String) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try await applicationProvider.terminateApplication(applicationID)
    }

    func resetApplication(_ applicationID: String) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try requireUnlocked(capability: "resetApplication")
        try await applicationProvider.resetApplication(applicationID)
    }

    func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await applicationProvider.applicationDetails(applicationID, includeDataSize: includeDataSize)
    }

    func clearApplicationData(_ applicationID: String) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try await applicationProvider.clearApplicationData(applicationID)
    }

    func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await applicationProvider.exportApplication(applicationID, to: directory)
    }

    func openApplicationURL(_ url: URL) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try requireUnlocked(capability: "openURL")
        try await applicationProvider.openURL(url)
    }

    func observeApplicationContext() async throws -> ApplicationContextObservationStream {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await applicationContextProvider.observe()
    }

    func reconcileApplicationContext() async throws -> ApplicationContextObservation {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await applicationContextProvider.reconcile()
    }

    func shutdown() async -> SessionTeardownReport {
        if let shutdownTask {
            return await shutdownTask.value
        }

        // This state change is actor-isolated and therefore races neither an incoming admission
        // nor a currently admitted operation. From this point every new public operation fails
        // fast, while already-admitted reads are allowed to finish before Runner teardown.
        isClosing = true
        await synchronizationGate.close()
        let cleanup = cleanup
        let applicationContextProvider = applicationContextProvider
        let fold = fold
        let task = Task { [self, cleanup] in
            await applicationContextProvider.stop()
            await waitForOperationsToDrain()
            await liftPointerGesture()
            await fold?.close()
            // The Metro `adb reverse` rules Trail made for this Session go with it.
            await applicationProvider.releaseDevServerReverses()
            return await cleanup.run()
        }
        shutdownTask = task
        return await task.value
    }

    /// Internal observation seam for deterministic lifecycle tests. It never exposes a device
    /// capability and is deliberately unavailable outside this module.
    func hasBegunShutdownForTesting() -> Bool {
        isClosing
    }

    private func captureScreenshot(
        using geometry: ScreenGeometry,
        before deadline: UInt64,
    ) async throws -> PlatformScreenshot {
        try await screenshotCapturer.capture(
            adbPath: adbPath,
            serial: serial,
            runnerGeometry: geometry,
            timeoutNanoseconds: remainingNanoseconds(until: deadline),
            hostCaptureTrusted: await fold?.isHostCaptureTrusted ?? true,
            hostFrame: hostFrame,
        )
    }

    private func screenshotGeometry(before deadline: UInt64) async throws -> ScreenGeometry {
        let remaining = try remainingNanoseconds(until: deadline)
        let fold = fold
        switch runnerPhase {
        case let .ready(connection):
            return try await withAndroidRunnerTimeout(
                nanoseconds: remaining,
                operation: "android-screenshot-geometry",
                clock: clock,
            ) {
                try await Self.decorated(try await connection.screenGeometry(), fold: fold)
            }
        case .locked, .unlocking:
            let reader = displayGeometryReader
            return try await withAndroidRunnerTimeout(
                nanoseconds: remaining,
                operation: "android-screenshot-geometry",
                clock: clock,
            ) {
                try await Self.decorated(try await reader.read(), fold: fold)
            }
        case .rebooting:
            throw TrailError.deviceRestarting(capability: "screenGeometry")
        case let .failed(error):
            throw error
        }
    }

    /// A foldable's geometry carries the lit panel's display and the model's physical orientation.
    private static func decorated(
        _ geometry: ScreenGeometry,
        fold: AndroidHostFoldController?
    ) async throws -> ScreenGeometry {
        guard let fold else { return geometry }
        return try await fold.decorate(geometry)
    }

    /// The Runner's geometry once it is ready; before that, the same geometry read over ADB.
    private func currentGeometry() async throws -> ScreenGeometry {
        let measured: ScreenGeometry
        switch runnerPhase {
        case let .ready(connection):
            measured = try await connection.screenGeometry()
        case .locked, .unlocking:
            measured = try await displayGeometryReader.read()
        case .rebooting:
            throw TrailError.deviceRestarting(capability: "screenGeometry")
        case let .failed(error):
            throw error
        }
        return try await Self.decorated(measured, fold: fold)
    }

    private var displayGeometryReader: AndroidDisplayGeometryReader {
        AndroidDisplayGeometryReader(
            adbPath: adbPath,
            serial: serial,
            commandExecutor: commandExecutor,
            timeoutNanoseconds: min(screenshotDeadlineNanoseconds, 10_000_000_000)
        )
    }

    /// The ready Runner, or the error that says why there is none.
    private func runner(for capability: String) throws -> any AndroidRunnerSessionCapabilityConnection {
        switch runnerPhase {
        case let .ready(connection): return connection
        case .locked, .unlocking: throw lockedError(capability: capability)
        case .rebooting: throw TrailError.deviceRestarting(capability: capability)
        case let .failed(error): throw error
        }
    }

    /// The ready Runner, nil while the device is locked or unlocking.
    private func runnerIfReady() throws -> (any AndroidRunnerSessionCapabilityConnection)? {
        switch runnerPhase {
        case let .ready(connection): return connection
        case .locked, .unlocking: return nil
        case .rebooting: throw TrailError.deviceRestarting(capability: "screen")
        case let .failed(error): throw error
        }
    }

    private func requireUnlocked(capability: String) throws {
        switch runnerPhase {
        case .ready: return
        case .locked, .unlocking: throw lockedError(capability: capability)
        case .rebooting: throw TrailError.deviceRestarting(capability: capability)
        case let .failed(error): throw error
        }
    }

    private func lockedError(capability: String) -> TrailError {
        if case .unlocking = runnerPhase {
            return .deviceUnlocking(capability: capability)
        }
        return .deviceLocked(capability: capability)
    }

    /// A bounded ADB round trip: the transport the locked Session's stream and input ride on.
    private func pingHost() async throws {
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", "getprop", "sys.boot_completed"],
                outputLimitBytes: 4 * 1_024
            ),
            timeoutNanoseconds: min(screenshotDeadlineNanoseconds, 5_000_000_000)
        )
        guard result.termination.succeeded,
              result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator did not answer over ADB.",
                retryable: true,
                details: [.init(key: "operation", value: "android-host-ping")]
            )
        }
    }

    private func remainingNanoseconds(until deadline: UInt64) throws -> UInt64 {
        let now = clock.now()
        guard now < deadline else {
            throw TrailError(
                code: .timeout,
                message: "Android screenshot capture exhausted its total deadline.",
                retryable: true,
                details: [.init(key: "operation", value: "android-screenshot")],
            )
        }
        return deadline - now
    }

    private static func isRotationGeometryMismatch(_ error: TrailError) -> Bool {
        error.code == .protocolMismatch
            && error.details.contains(
                .init(key: "reason", value: "screenshot_pixel_size_mismatch"),
            )
    }

    private func streamCapabilityUnavailable() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "Android screen streaming is unavailable for this Session.",
        )
    }

    private func runnerToolCapabilityUnavailable(_ capability: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The Android Runner does not implement the requested Session tool capability.",
            details: [.init(key: "capability", value: capability)],
        )
    }

    private func admitOperation() throws {
        guard !isClosing else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "The Android Emulator Session is shutting down.",
                retryable: true,
            )
        }
        activeOperationCount += 1
    }

    private func finishOperation() {
        precondition(activeOperationCount > 0, "Android Session operation accounting underflow.")
        activeOperationCount -= 1
        guard activeOperationCount == 0 else { return }
        let waiters = operationDrainWaiters
        operationDrainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForOperationsToDrain() async {
        guard activeOperationCount > 0 else { return }
        await withCheckedContinuation { continuation in
            operationDrainWaiters.append(continuation)
        }
    }

    private static func addingClamped(_ value: UInt64, to base: UInt64) -> UInt64 {
        let (result, overflow) = base.addingReportingOverflow(value)
        return overflow ? UInt64.max : result
    }
}

/// The accelerometer reading of a device held upright or on a side, as the Emulator's
/// `acceleration` sensor takes it (m/s², device axes: x right, y up). Upright reads +y; top turned left, +x.
struct AndroidHeldGravity: Equatable {
    static let upright = AndroidHeldGravity(x: 0, y: 9.81)

    let x: Double
    let y: Double

    private init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    /// Throws for a flat or unknown orientation: a device is held only upright or on a side.
    init(_ orientation: DevicePhysicalOrientation) throws {
        self.init(reported: try orientation.validatedHeld())
    }

    /// The held reading for a reported orientation; flat or unknown reads as upright.
    init(reported orientation: DevicePhysicalOrientation?) {
        switch orientation {
        case .portraitUpsideDown: self.init(x: 0, y: -9.81)
        case .landscapeLeft: self.init(x: 9.81, y: 0)
        case .landscapeRight: self.init(x: -9.81, y: 0)
        case .portrait, .faceUp, .faceDown, .unknown, nil: self = .upright
        }
    }

    var acceleration: [Float] { Self.vector(x, y) }

    /// Four swings across the held axis (the screen's horizontal as the device is held).
    var shakeSamples: [[Float]] {
        let swing = 12.0
        let across: (Double) -> [Float] = y != 0
            ? { Self.vector($0, self.y) }
            : { Self.vector(self.x, $0) }
        return [across(swing), across(-swing), across(swing), across(-swing)]
    }

    private static func vector(_ x: Double, _ y: Double) -> [Float] {
        [Float(x), Float(y), 0]
    }
}

extension AndroidEmulatorSessionConnection {
    /// The ready Runner's `push` (see `AndroidRunnerConnection.pushes`). Long-lived, so it is not
    /// an admitted operation; it ends with this Runner generation (a reboot, or a lock that
    /// replaces the Runner), and the observer opens it again.
    func runnerPushes(_ push: AndroidRunnerPush, capability: String) async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        guard let connection = try runner(for: capability) as? any AndroidRunnerPushConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Android Runner does not signal \(capability)."
            )
        }
        return try await connection.pushes(push)
    }

    /// `runnerPushes`, except that a Runner that is down for a while (locked, unlocking,
    /// rebooting) answers `runnerReadySignal`: one signal and the end once it is back, so the
    /// observer reads and opens the push again at once instead of on its retry backoff. Only for
    /// signals whose topic has no faster cadence while the Runner is down (the screen signal of
    /// the lock topics keeps failing, so they read every second: `android_locked_runner`).
    func runnerPushesOrReady(_ push: AndroidRunnerPush, capability: String) async throws -> AsyncStream<Void> {
        switch runnerPhase {
        case .locked, .unlocking, .rebooting:
            return runnerReadySignal()
        case .ready, .failed:
            return try await runnerPushes(push, capability: capability)
        }
    }
}

extension AndroidEmulatorSessionConnection: ScreenContentChangeObserving {
    /// The Runner's accessibility-event push (`runner.ui.changed`). Long-lived, so it is not an
    /// admitted operation; it ends with this Runner generation (a reboot, or a lock that
    /// replaces the Runner), and the observer opens it again.
    func screenContentChanges() async throws -> AsyncStream<Void> {
        try await runnerPushes(.uiChanged, capability: "screen changes")
    }
}

extension AndroidEmulatorSessionConnection: ScreenGeometryChangeObserving {
    /// The Runner's screen change push (a turn, from Trail, the Emulator's window or the guest's
    /// auto-rotate, relayouts every window, which raises the accessibility events it forwards)
    /// and, on a foldable, the fold controller's posture signal (the inner or outer panel). Ends
    /// with the Runner's push (this Runner generation), so the observer opens it again.
    func screenGeometryChanges() async throws -> AsyncStream<Void> {
        let screen = try await screenContentChanges()
        guard let fold else { return screen }
        let posture: AsyncStream<Void>
        do {
            posture = try await fold.changes()
        } catch {
            // The Runner push still signals the turn; only a posture change waits for the safety read.
            AndroidLog.display.debug("android_screen_geometry_fold_signal_unavailable error=\(error: error)")
            return screen
        }
        return AndroidChangeSignals.merged([screen, posture])
    }
}

extension AndroidEmulatorSessionConnection: RuntimePermissionChangeObserving {
    /// The Runner's `PackageManager` permission listener push (`runner.permissions.changed`); it
    /// ends with this Runner generation and the observer opens it again.
    func runtimePermissionChanges() async throws -> AsyncStream<Void> {
        try await runnerPushes(.permissionsChanged, capability: "permission changes")
    }
}

extension AndroidEmulatorSessionConnection: ApplicationInventoryChangeObserving {
    /// The Runner's package broadcast push (`runner.packages.changed`); it ends with this Runner
    /// generation and the observer opens it again.
    func applicationInventoryChanges() async throws -> AsyncStream<Void> {
        try await runnerPushes(.packagesChanged, capability: "application changes")
    }
}

extension AndroidEmulatorSessionConnection: RegionalSettingsChangeObserving {
    /// The Runner's locale, time zone and time broadcast push (`runner.regional.changed`); it ends
    /// with this Runner generation and the observer opens it again.
    func regionalSettingsChanges() async throws -> AsyncStream<Void> {
        try await runnerPushes(.regionalChanged, capability: "regional changes")
    }
}

extension AndroidEmulatorSessionConnection: SystemSettingsChangeObserving {
    /// The Runner's accessibility, display and screen reader settings push
    /// (`runner.settings.changed`); it ends with this Runner generation and the
    /// observer opens it again. A Runner without it fails the subscribe: the topics keep their
    /// safety read.
    func systemSettingsChanges() async throws -> AsyncStream<Void> {
        try await runnerPushes(.settingsChanged, capability: "settings changes")
    }
}

extension AndroidEmulatorSessionConnection: DeviceLocationChangeObserving {
    /// The Runner's GPS fix push (`runner.location.changed`): Extended Controls,
    /// `adb emu geo fix` or a route moved the fix. The Emulator's gRPC has no GPS stream.
    func deviceLocationChanges() async throws -> AsyncStream<Void> {
        try await runnerPushesOrReady(.locationChanged, capability: "location changes")
    }
}

extension AndroidEmulatorSessionConnection: DeviceScreenReaderSpeechChangeObserving {
    /// The Runner's speech journal push (`runner.screen-reader.changed`): TalkBack
    /// spoke, an app announced, a live region or the reader's focus moved. Ends with the Runner
    /// generation; while the Runner is down, ends when it is back.
    func screenReaderSpeechChanges() async throws -> AsyncStream<Void> {
        try await runnerPushesOrReady(.screenReaderChanged, capability: "screen reader speech")
    }
}

extension AndroidEmulatorSessionConnection: DeviceFoldChangeObserving {
    /// The fold controller's change signal (Emulator posture notifications and this Session's own
    /// changes). Long-lived, so it is not an admitted operation; it ends when the controller
    /// closes with the Session.
    ///
    /// On top of it, the Runner's hinge sensor push (`runner.hinge.changed`: an
    /// angle moved inside one posture, from Extended Controls or `adb emu`) and its screen change
    /// push (a turn from the Emulator's window relayouts every window). The Emulator's gRPC has no
    /// stream for either (`streamPhysicalModel`/`streamSensor` are not implemented). The merged
    /// signal ends with the Runner generation, so the observer opens it again on the next one;
    /// without a ready Runner (locked, rebooting) only the posture signals until it is reopened.
    func foldChanges() async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        let posture = try await requireFold().changes()
        let runner: [AsyncStream<Void>]
        do {
            runner = [
                try await runnerPushes(.hingeChanged, capability: "hinge changes"),
                try await runnerPushes(.uiChanged, capability: "screen changes"),
            ]
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Posture only for now; the signal ends when the Runner is ready, and its observer
            // opens it again with the hinge and screen pushes.
            AndroidLog.display.debug("android_fold_runner_signal_unavailable error=\(error: error)")
            return AndroidChangeSignals.merged([posture, runnerReadySignal()])
        }
        return AndroidChangeSignals.merged([posture] + runner)
    }
}

extension AndroidEmulatorSessionConnection {
    /// One signal, then the end, when the Runner becomes ready (after an unlock or a reboot); at
    /// once when it already is. A local state change, never a device round trip.
    func runnerReadySignal() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        if case .ready = runnerPhase {
            continuation.yield()
            continuation.finish()
        } else {
            runnerReadyWaiters.append(continuation)
        }
        return stream
    }
}

/// Signal streams merged into one "read again" signal.
enum AndroidChangeSignals {
    /// Yields on any of `streams`; ends when any of them ends (its source went away: the observer
    /// opens the merged signal again) or when the consumer stops.
    static func merged(_ streams: [AsyncStream<Void>]) -> AsyncStream<Void> {
        let (merged, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relays = streams.map { stream in
            Task {
                for await _ in stream { continuation.yield() }
                continuation.finish()
            }
        }
        continuation.onTermination = { @Sendable _ in
            for relay in relays { relay.cancel() }
        }
        return merged
    }
}

extension AndroidEmulatorSessionConnection: ScreenVideoConnection {
    /// Records the picture from the hub the mirror already feeds (the Emulator's gRPC frames, encoded once, upright)
    /// and, when asked, the sound from the Emulator's own gRPC `streamAudio`. No second capture, no Android version
    /// limit, and the device keeps playing.
    func startScreenVideo(_ request: ScreenVideoRequest) async throws -> any PlatformScreenVideoRecording {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let streamHub else { throw streamCapabilityUnavailable() }
        let geometry = try await currentGeometry()
        try Task.checkCancellation()
        let subscription = try AndroidScreenVideoRecording.openSubscription(hub: streamHub, geometry: geometry)
        // A host without an audio writer opens no audio stream; the sink reports the sound unavailable.
        let source = request.sound && ScreenAudioWriter.recordsSound ? makeAudioSource() : nil
        source?.begin()
        let recorder: EncodedScreenVideoRecorder
        do {
            recorder = try await AndroidScreenVideoRecording.startRecorder(
                directory: request.directory,
                subscription: subscription,
                clock: clock,
                sound: request.sound,
                // Normal stop, unexpected end or failed start: the audio stream goes with the video.
                onDetach: { await source?.stop() }
            )
        } catch {
            // The recorder's own detach runs on a failed start; this covers a failure before it got that far.
            await source?.stop()
            throw error
        }
        if let sink = recorder.audioSink {
            if let source {
                source.attach(sink)
            } else {
                // Asked for, and the Session has no Emulator endpoint to take it from.
                sink.abandon(reason: .captureFailed)
            }
        }
        return recorder
    }

    private func makeAudioSource() -> AndroidEmulatorAudioSource? {
        guard let emulatorControl else {
            AndroidLog.stream.debug(
                "android_emulator_audio_unavailable serial=\(serial, privacy: .private) reason=no_control_endpoint"
            )
            return nil
        }
        return AndroidEmulatorAudioSource(serial: serial) { try emulatorControl().audioPackets() }
    }
}

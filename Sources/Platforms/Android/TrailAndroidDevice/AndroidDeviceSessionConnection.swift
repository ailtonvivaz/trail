import Foundation
import Synchronization
import TrailAndroidADB
import TrailAndroidShared
import TrailRuntime
#if canImport(AVFoundation)
import TrailMedia
import TrailScreenRecording
#endif

/// Where a physical device's Session has its Runner. Android does not start the Runner (not
/// direct-boot aware) before the user's first unlock after a boot: the Session then comes up
/// `locked`, turns `unlocking` when the unlock is seen, and `ready` once the Runner answers. A
/// Runner that cannot start after the unlock leaves the Session `failed`; its ping then fails
/// and the Runtime retires it.
enum AndroidDeviceRunnerPhase: Sendable {
    case locked
    case unlocking
    case ready(any AndroidRunnerSessionCapabilityConnection)
    case failed(TrailError)
}

/// The Session connection of a physical Android device: everything rides the warm
/// Runner, which works over adb on any device with USB debugging, and adb shell reads.
///
/// The lock screen is the device's own (`AndroidKeyguardObservation`): unlike the emulator,
/// credential storage stays open after the first unlock, so the keyguard is read on the Runner's
/// screen change push, never on a timer. While it is up the Session reports `locked`, the
/// application context reports the system window instead of the app underneath, and what needs
/// the app (its tree, element input, launching) fails `device_locked`. Physical touch and typing
/// still go through, so the user's PIN can be entered; Trail never unlocks on its own.
///
/// The mirror is the pinned scrcpy server (`AndroidScrcpyScreenStreamSource`), started on the
/// first viewer or the first input before the Runner; screenshots are the guest's `screencap`.
/// Both capture `FLAG_SECURE` windows (the PIN/pattern bouncer) black, so the Session says
/// `captureShowsProtectedScreens == false` and the clients show the protected screen card. Before
/// the Runner (the first unlock after a boot) the screen stays usable: geometry is read over adb,
/// touches go through scrcpy's control socket and keys through adb.
actor AndroidDeviceSessionConnection:
    ApplicationConnection,
    ApplicationContextConnection,
    ScreenOutputConnection,
    PerceptionOutputConnection,
    InputConnection,
    DeviceOrientationConnection,
    DeviceRotationLockChangeObserving,
    ScreenStreamOutputConnection,
    ScreenVideoConnection,
    VisualOutputConnection,
    ProtectedScreenConnection,
    DeviceLockChangeObserving,
    ScreenContentChangeObserving,
    ScreenGeometryChangeObserving,
    SessionContextBindingConnection
{
    /// One keyguard read (three dumpsys filtered on the device).
    static let keyguardReadTimeoutNanoseconds: UInt64 = 5_000_000_000
    /// The Runner pushes screen changes all through a scroll or an animation; the keyguard is
    /// read at most this often (pushes in between collapse into the next read).
    static let keyguardReadSpacingNanoseconds: UInt64 = 300_000_000

    /// Runs one shell command through the adb server's socket: what the lock screen keys use, so
    /// the user's PIN never sits in a host process's arguments.
    typealias SocketShell = @Sendable (_ serial: String, _ command: String) async throws -> Void
    /// True when the generation's adb route is gone (the adapter's presence decides; it may wait
    /// a moment for adb's push, which can come after the Runner's socket closed).
    typealias RouteLossCheck = @Sendable () async -> Bool

    private var runnerPhase: AndroidDeviceRunnerPhase {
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
    /// Signals opened before the Runner is ready (locked after boot) that end once it is ready,
    /// so their observer opens them again with the Runner's pushes.
    private var runnerReadyWaiters: [AsyncStream<Void>.Continuation] = []
    private var keyguard: AndroidKeyguardObservation?
    private let cleanup: AndroidRunnerSessionCleanup
    private let rotation: AndroidInterfaceRotation?
    let adbPath: String
    let serial: String
    /// What the Session shows this generation: the person's confirmation for erasing app data. Nil
    /// until the Runtime binds it; an erase then refuses.
    private nonisolated let sessionContext = Mutex<SessionConnectionContext?>(nil)
    let bootIdentity: String
    let commandExecutor: any AndroidCommandExecuting
    private let applicationProvider: AndroidApplicationProvider
    private let applicationContextProvider: AndroidApplicationContextProvider
    let synchronizationGate = AndroidSynchronizationObservationGate()
    let operationTimeoutNanoseconds: UInt64
    private let socketShell: SocketShell
    let clock: any RuntimeClock
    let deviceID: DeviceID
    let routeLost: RouteLossCheck
    private let streamHub: (any AndroidScreenStreamHubbing)?
    /// Materializes the pinned scrcpy server jar; the sound capture launches a second server from it.
    private let scrcpyArtifactProvider: AndroidScrcpyArtifactProvider?
    private let screenshotCapturer: AndroidScreenshotCapturer
    var talkBackRestore: (deviceID: DeviceID, files: AndroidTalkBackRestoreFiles)?
    /// Runs the mock location scripts (`AndroidDeviceSessionConnection+MockLocation`).
    let shellRunner: any AndroidDeviceShellRunning
    /// Set while this Session simulates the location: the feeder that keeps the fix fresh and what
    /// the device had before.
    var mockLocation: (feeder: AndroidMockLocationFeeder, original: AndroidMockLocationRestore)?
    /// What `mockLocationOriginal()` read before the first simulation, kept for `simulateLocation`.
    var mockLocationRead: AndroidMockLocationRestore?
    var talkBackObservation: (observation: AndroidTalkBackObservation, readAt: UInt64)?
    /// True while the Runner's `settingsChanged` push is actively invalidating `talkBackObservation`
    /// on every accessibility setting change, avoiding redundant 400 ms `adb shell` polls.
    var talkBackSettingsWatchActive = false
    /// Trail's UHID keyboard for the reader's shortcuts, plugged once per scrcpy control connection.
    let scrcpyKeyboards = AndroidScrcpyUHIDChannels()
    /// Trail's UHID touch screen for the touches TalkBack reads, plugged the same way.
    let scrcpyTouchScreens = AndroidScrcpyUHIDChannels()
    /// TalkBack `versionName` per package, read once per Session (it picks the keymap).
    var talkBackVersions: [String: String] = [:]
    static let screenReaderStateLifetimeNanoseconds: UInt64 = 1_000_000_000

    private var lockSubscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var keyguardWatcher: Task<Void, Never>?
    private var rotationSubscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var rotationWatcher: Task<Void, Never>?
    /// Hardware buttons currently held through live `.down`/`.up` edges, with their press time.
    private var heldButtons: [HardwareButton: UInt64] = [:]

    // Admission: an operation in flight is part of the Session's lifetime, so teardown waits
    // for it before the Runner goes away.
    private var isClosing = false
    /// The live multi-finger pointer gesture on scrcpy's control socket, if one is down.
    /// The live pointer gesture in flight: where it runs and the fingers still down (as of the last
    /// frame). The Runner takes one finger; a gesture on it that gains a second finger moves to scrcpy.
    private var pointerGesture: (gestureID: String, route: PointerGestureRoute, contacts: [InteractivePointerContact])?

    private enum PointerGestureRoute: Sendable {
        case runner
        case scrcpy
        /// Trail's touch screen over scrcpy, on the display the gesture began on.
        case touchScreen(ScreenDisplay?)
    }
    private var activeOperationCount = 0
    private var operationDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var shutdownTask: Task<SessionTeardownReport, Never>?

    init(
        connection: (any AndroidRunnerSessionCapabilityConnection)?,
        cleanup: AndroidRunnerSessionCleanup,
        rotation: AndroidInterfaceRotation? = nil,
        adbPath: String,
        serial: String,
        bootIdentity: String = "",
        commandExecutor: any AndroidCommandExecuting,
        applicationProvider: AndroidApplicationProvider,
        applicationContextProvider: AndroidApplicationContextProvider,
        operationTimeoutNanoseconds: UInt64,
        deviceID: DeviceID,
        routeLost: @escaping RouteLossCheck = { false },
        streamHub: (any AndroidScreenStreamHubbing)? = nil,
        scrcpyArtifactProvider: AndroidScrcpyArtifactProvider? = nil,
        screenshotCapturer: AndroidScreenshotCapturer = AndroidScreenshotCapturer(
            guestExecutor: AndroidSubprocessScreenshotCommandExecutor()
        ),
        socketShell: @escaping SocketShell = { serial, command in
            _ = try await ADBServerClient().shell(serial: serial, command: command, maximumOutputBytes: 4 * 1_024)
        },
        shellRunner: any AndroidDeviceShellRunning = ADBServerClient(),
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        runnerPhase = connection.map { .ready($0) } ?? .locked
        self.cleanup = cleanup
        self.rotation = rotation
        self.adbPath = adbPath
        self.serial = serial
        self.bootIdentity = bootIdentity
        self.commandExecutor = commandExecutor
        self.applicationProvider = applicationProvider
        self.applicationContextProvider = applicationContextProvider
        self.operationTimeoutNanoseconds = operationTimeoutNanoseconds
        self.socketShell = socketShell
        self.shellRunner = shellRunner
        self.clock = clock
        self.deviceID = deviceID
        self.routeLost = routeLost
        self.streamHub = streamHub
        self.scrcpyArtifactProvider = scrcpyArtifactProvider
        self.screenshotCapturer = screenshotCapturer
    }

    // MARK: Lifecycle

    func ping() async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try await reportingDisconnection {
            switch runnerPhase {
            case let .ready(connection): try await connection.ping()
            case .locked, .unlocking: try await pingHost()
            case let .failed(error): throw error
            }
        }
    }

    func confirmLeaseReadiness() async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try await reportingDisconnection {
            switch runnerPhase {
            case let .ready(connection): try await connection.ping()
            case .locked, .unlocking: return
            case let .failed(error): throw error
            }
        }
    }

    /// The device was unlocked after its boot and the Runner is starting.
    func beginUnlocking() {
        guard !isClosing, case .locked = runnerPhase else { return }
        runnerPhase = .unlocking
        notifyLockSubscribers()
    }

    /// The Runner answered: from here on the lock state is the keyguard's.
    func activateRunner(_ connection: any AndroidRunnerSessionCapabilityConnection) async {
        guard !isClosing else {
            AndroidLog.runner.debug("android_device_runner_activation_after_close serial=\(serial, privacy: .private)")
            return
        }
        switch runnerPhase {
        case .locked, .unlocking:
            runnerPhase = .ready(connection)
            await startKeyguardWatch(connection)
            startRotationWatch(connection)
            // The phase changed: subscribers read again, whatever the first keyguard read said.
            notifyLockSubscribers()
        case .ready, .failed:
            AndroidLog.runner.debug("android_device_runner_activation_ignored serial=\(serial, privacy: .private)")
        }
    }

    /// The Runner could not start after the unlock: the Session fails its next ping.
    func failRunner(_ error: TrailError) {
        guard !isClosing else { return }
        switch runnerPhase {
        case .locked, .unlocking:
            runnerPhase = .failed(error)
            notifyLockSubscribers()
        case .ready, .failed:
            return
        }
    }

    func shutdown() async -> SessionTeardownReport {
        if let shutdownTask { return await shutdownTask.value }
        isClosing = true
        heldButtons.removeAll()
        for waiter in runnerReadyWaiters { waiter.finish() }
        runnerReadyWaiters.removeAll()
        keyguardWatcher?.cancel()
        keyguardWatcher = nil
        rotationWatcher?.cancel()
        rotationWatcher = nil
        talkBackSettingsWatchActive = false
        for continuation in rotationSubscribers.values { continuation.finish() }
        rotationSubscribers.removeAll()
        // The Session's lock is no longer the device's to say (unplugged, retired): observers read
        // once more, through whatever the device is now, before the signal ends.
        for continuation in lockSubscribers.values {
            continuation.yield()
            continuation.finish()
        }
        lockSubscribers.removeAll()
        await synchronizationGate.close()
        let cleanup = cleanup
        let applicationContextProvider = applicationContextProvider
        let task = Task { [self, cleanup] in
            await applicationContextProvider.stop()
            await waitForOperationsToDrain()
            await liftPointerGesture()
            // The feeder is a host task: it ends with the Session. The device is put back by the
            // restore ledger, not here.
            await mockLocation?.feeder.stop()
            // The Metro `adb reverse` rules Trail made for this Session go with it.
            await applicationProvider.releaseDevServerReverses()
            var rotationFailure: CleanupFailure?
            do {
                try await rotation?.restore()
            } catch {
                AndroidLog.runner.debug("android_rotation_restore_pending error=\(error: error)")
                rotationFailure = CleanupFailure(
                    resource: "android-interface-rotation",
                    code: .hostTransportUnavailable,
                    message: "Android rotation restoration is pending until the next Session."
                )
            }
            let report = await cleanup.run()
            // A Runner the unlock watcher finished starting during teardown left no watch behind.
            await cancelKeyguardWatch()
            guard let rotationFailure else { return report }
            return SessionTeardownReport(
                resourceAbsenceProven: report.resourceAbsenceProven,
                failures: report.failures + [rotationFailure]
            )
        }
        shutdownTask = task
        return await task.value
    }

    private func cancelKeyguardWatch() {
        keyguardWatcher?.cancel()
        keyguardWatcher = nil
    }

    func setDeviceOrientation(_ orientation: DevicePhysicalOrientation) async throws {
        try await admitted(requiringUnlocked: "setDeviceOrientation") {
            guard let rotation = self.rotation else {
                throw TrailError(code: .capabilityUnavailable, message: "Android rotation requires a restoration journal.")
            }
            try await rotation.set(orientation)
        }
        // A turn locks the rotation: its observers read at once, without waiting for the
        // Runner's settings push (a device already locked at that turn sends none).
        notifyRotationSubscribers()
    }

    // MARK: Rotation lock

    func rotationLock() async throws -> DeviceRotationLock {
        try await admitted {
            guard let rotation = self.rotation else { throw self.rotationJournalUnavailable() }
            return try await rotation.state()
        }
    }

    func setRotationAutomatic(_ automatic: Bool) async throws {
        try await admitted {
            guard let rotation = self.rotation else { throw self.rotationJournalUnavailable() }
            try await rotation.setAutomatic(automatic)
        }
        notifyRotationSubscribers()
    }

    /// The Runner's settings push (`Settings.System.ACCELEROMETER_ROTATION` and `USER_ROTATION`)
    /// plus this Session's own changes. The push needs the Runner, so before it
    /// (a device locked since its boot) the signal does not exist and the observer reads on the
    /// locked-Runner poll exception (`ObservationPollExceptions.androidLockedRunner`).
    func rotationLockChanges() async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        guard !isClosing else { throw sessionClosing() }
        guard case .ready = runnerPhase else { throw lockedError(capability: "rotation lock changes") }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        rotationSubscribers[id] = continuation
        continuation.onTermination = { @Sendable _ in
            Task { await self.removeRotationSubscriber(id) }
        }
        return stream
    }

    private func removeRotationSubscriber(_ id: UUID) {
        rotationSubscribers[id] = nil
    }

    private func finishRotationSubscribers() {
        for continuation in rotationSubscribers.values { continuation.finish() }
        rotationSubscribers.removeAll()
    }

    private func notifyRotationSubscribers() {
        for continuation in rotationSubscribers.values { continuation.yield() }
    }

    private func setTalkBackSettingsWatchActive(_ active: Bool) {
        talkBackSettingsWatchActive = active
    }

    /// Forwards the Runner's settings push to the rotation subscribers and invalidates the cached
    /// TalkBack state whenever a watched accessibility setting changes. A Runner without the push
    /// leaves rotation on this Session's own changes and TalkBack on its short TTL fallback.
    private func startRotationWatch(_ connection: any AndroidRunnerSessionCapabilityConnection) {
        rotationWatcher?.cancel()
        talkBackSettingsWatchActive = false
        guard let changing = connection as? any AndroidRunnerPushConnection else {
            AndroidLog.runner.debug("android_device_rotation_watch_unavailable serial=\(serial, privacy: .private)")
            return
        }
        rotationWatcher = Task { [weak self] in
            do {
                let stream = try await changing.pushes(.settingsChanged)
                await self?.setTalkBackSettingsWatchActive(true)
                for await _ in stream {
                    guard let self else { return }
                    await self.forgetTalkBackObservation()
                    await self.notifyRotationSubscribers()
                }
                await self?.setTalkBackSettingsWatchActive(false)
                // The push ended with the Runner's channel: observers open the signal again.
                await self?.finishRotationSubscribers()
            } catch is CancellationError {
                await self?.setTalkBackSettingsWatchActive(false)
                AndroidLog.runner.debug("android_device_rotation_watch_cancelled")
            } catch {
                await self?.setTalkBackSettingsWatchActive(false)
                AndroidLog.runner.debug("android_device_rotation_watch_ended error=\(error: error)")
                await self?.finishRotationSubscribers()
            }
        }
    }

    private nonisolated func rotationJournalUnavailable() -> TrailError {
        TrailError(code: .capabilityUnavailable, message: "Android rotation requires a restoration journal.")
    }

    // MARK: Lock

    func deviceLockState() -> DeviceLockState {
        switch runnerPhase {
        case .locked: .locked
        case .unlocking: .unlocking
        case .ready: keyguard?.lockState ?? .unlocked
        // Nothing reads the lock without the Runner: the last keyguard read, else locked.
        case .failed: keyguard?.lockState ?? .locked
        }
    }

    func deviceLockChanges() async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        guard !isClosing else { throw sessionClosing() }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lockSubscribers[id] = continuation
        continuation.onTermination = { @Sendable _ in
            Task { await self.removeLockSubscriber(id) }
        }
        return stream
    }

    private func removeLockSubscriber(_ id: UUID) {
        lockSubscribers[id] = nil
    }

    private func notifyLockSubscribers() {
        for continuation in lockSubscribers.values { continuation.yield() }
    }

    /// Reads the keyguard now, then again on every screen change the Runner pushes (the lock
    /// screen is a window: it raises the same accessibility events). One read in flight at a
    /// time; pushes that arrive during a read collapse into the next one.
    private func startKeyguardWatch(_ connection: any AndroidRunnerSessionCapabilityConnection) async {
        keyguardWatcher?.cancel()
        await refreshKeyguard()
        guard let changing = connection as? any AndroidRunnerPushConnection else {
            AndroidLog.runner.debug("android_device_keyguard_watch_unavailable serial=\(serial, privacy: .private)")
            return
        }
        let clock = clock
        keyguardWatcher = Task { [weak self] in
            do {
                let changes = try await changing.pushes(.uiChanged)
                for await _ in changes {
                    guard let self else { return }
                    await self.refreshKeyguard()
                    let (next, overflow) = clock.now().addingReportingOverflow(Self.keyguardReadSpacingNanoseconds)
                    try await clock.sleep(untilMonotonicNanoseconds: overflow ? UInt64.max : next)
                }
            } catch is CancellationError {
                AndroidLog.runner.debug("android_device_keyguard_watch_cancelled")
            } catch {
                AndroidLog.runner.debug("android_device_keyguard_watch_ended error=\(error: error)")
            }
        }
    }

    /// One keyguard read; a change of lock state or of the window over the app is published.
    func refreshKeyguard() async {
        let observation: AndroidKeyguardObservation?
        do {
            let result = try await commandExecutor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "shell", AndroidKeyguardObservation.shellScript],
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: Self.keyguardReadTimeoutNanoseconds
            )
            observation = result.termination.succeeded
                ? AndroidKeyguardObservation.parse(result.standardOutput)
                : nil
            if observation == nil {
                AndroidLog.runner.debug(
                    "android_device_keyguard_unreadable serial=\(serial, privacy: .private) termination=\(String(describing: result.termination), privacy: .private)"
                )
            }
        } catch {
            AndroidLog.runner.debug("android_device_keyguard_read_failed serial=\(serial, privacy: .private) error=\(error: error)")
            return
        }
        guard let observation else { return }
        await applyKeyguard(observation)
    }

    func applyKeyguard(_ observation: AndroidKeyguardObservation) async {
        let before = deviceLockState()
        let showingBefore = keyguard?.keyguardShowing
        keyguard = observation
        await applicationContextProvider.setSystemOverlay(
            owner: observation.keyguardShowing ? AndroidKeyguardObservation.keyguardOwner : nil
        )
        // The keyguard coming up or going away over an unlocked device (a swipe lock) is no lock
        // change, but the protected screen topic rides this signal too.
        if deviceLockState() != before || showingBefore != observation.keyguardShowing { notifyLockSubscribers() }
    }

    // MARK: Screen

    func screenGeometry() async throws -> ScreenGeometry {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await reportingDisconnection { try await currentGeometry() }
    }

    /// The guest's `screencap`, checked against the geometry read just before. A turn between
    /// the two reads gets one fresh pair; nothing else is retried.
    func captureScreenshot() async throws -> PlatformScreenshot {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await reportingDisconnection {
            let geometry = try await currentGeometry()
            do {
                return try await screenshot(using: geometry)
            } catch let error as TrailError where Self.isRotationGeometryMismatch(error) {
                try Task.checkCancellation()
                let turned = try await currentGeometry()
                guard turned != geometry else { throw error }
                return try await screenshot(using: turned)
            }
        }
    }

    func openScreenStream() async throws -> any PlatformScreenStreamSubscription {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let streamHub else { throw streamCapabilityUnavailable() }
        let geometry = try await reportingDisconnection { try await currentGeometry() }
        try Task.checkCancellation()
        return try streamHub.openScreenStream(geometry: geometry)
    }

    func startScreenVideo(_ request: ScreenVideoRequest) async throws -> any PlatformScreenVideoRecording {
        #if canImport(AVFoundation)
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let streamHub else { throw streamCapabilityUnavailable() }
        let geometry = try await reportingDisconnection { try await currentGeometry() }
        try Task.checkCancellation()
        let subscription = try AndroidScreenVideoRecording.openSubscription(hub: streamHub, geometry: geometry)
        let clock = self.clock
        // Sound: only Android 13+ (`audio_dup` keeps the device playing). Decided before the recorder
        // starts, so the second server's setup overlaps the video's wait for its first keyframe.
        var audioSource: AndroidScrcpyAudioSource?
        var soundUnavailable: ScreenVideoSoundUnavailableReason?
        if request.sound {
            let level = await AndroidScrcpyAudioSource.sdkLevel(
                adbPath: adbPath, serial: serial, executor: commandExecutor
            )
            if let level, level < AndroidScrcpyAudioSource.minimumSDKLevel {
                soundUnavailable = .android12OrEarlier
            } else if level != nil, let scrcpyArtifactProvider {
                audioSource = AndroidScrcpyAudioSource(
                    adbPath: adbPath, serial: serial, artifactProvider: scrcpyArtifactProvider
                )
            } else {
                AndroidLog.stream.debug(
                    "android_audio_unavailable serial=\(serial, privacy: .private) sdkLevelKnown=\(level != nil, privacy: .public) artifactProvider=\(scrcpyArtifactProvider != nil, privacy: .public)"
                )
                soundUnavailable = .captureFailed
            }
        }
        let source = audioSource
        source?.begin()
        let recorder: EncodedScreenVideoRecorder
        do {
            recorder = try await reportingDisconnection {
                try await AndroidScreenVideoRecording.startRecorder(
                    directory: request.directory,
                    subscription: subscription,
                    clock: clock,
                    sound: request.sound,
                    continuing: request.continuing,
                    // Normal stop, unexpected end or failed start: the second server goes with the video.
                    onDetach: { await source?.stop() }
                )
            }
        } catch {
            // The recorder's own detach runs on a failed start; this covers a failure before it got that far.
            await source?.stop()
            throw error
        }
        if let sink = recorder.audioSink {
            if let soundUnavailable {
                // A video that continues keeps the sound it already has.
                if request.continuing == nil { sink.abandon(reason: soundUnavailable) } else { sink.markInterrupted() }
            } else {
                source?.attach(sink)
            }
        }
        return recorder
        #else
        throw TrailError(
            code: .capabilityUnavailable,
            message: "Recording screen video needs AVFoundation, available on macOS only.",
            details: [.init(key: "capability", value: "screenVideo")]
        )
        #endif
    }

    func openVisualObservation() async throws -> any PlatformVisualObservationSubscription {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let streamHub else { throw streamCapabilityUnavailable() }
        let geometry = try await reportingDisconnection { try await currentGeometry() }
        try Task.checkCancellation()
        return AndroidSynchronizationVisualSubscription(
            upstream: try streamHub.openVisualObservation(geometry: geometry),
            gate: synchronizationGate
        )
    }

    /// scrcpy and `screencap` both draw `FLAG_SECURE` windows black on a real device.
    nonisolated var captureShowsProtectedScreens: Bool { false }

    /// The top-most window the device keeps out of capture (`FLAG_SECURE`), read over adb in one
    /// shell round trip, so it answers before the Runner too.
    func protectedScreen() async throws -> ProtectedScreen? {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await reportingDisconnection {
            let result = try await commandExecutor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "shell", AndroidProtectedScreenReader.shellScript],
                    outputLimitBytes: 256 * 1_024
                ),
                timeoutNanoseconds: min(operationTimeoutNanoseconds, 5_000_000_000)
            )
            guard result.termination.succeeded else {
                AndroidLog.device.debug(
                    "android_device_protected_screen_read_failed serial=\(serial, privacy: .private) termination=\(String(describing: result.termination), privacy: .private)"
                )
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android device did not answer the protected screen read over adb.",
                    retryable: true,
                    details: [.init(key: "operation", value: "android-protected-screen")]
                )
            }
            return AndroidProtectedScreenReader.protectedScreen(
                from: result.standardOutput,
                lockedKeyguardOutOfCapture: true
            )
        }
    }

    /// A turn relayouts every window, which the Runner's screen change push carries.
    func screenGeometryChanges() async throws -> AsyncStream<Void> {
        try await screenContentChanges()
    }

    private func screenshot(using geometry: ScreenGeometry) async throws -> PlatformScreenshot {
        try await screenshotCapturer.capture(
            adbPath: adbPath,
            serial: serial,
            runnerGeometry: geometry,
            timeoutNanoseconds: operationTimeoutNanoseconds
        )
    }

    private var displayGeometryReader: AndroidDisplayGeometryReader {
        AndroidDisplayGeometryReader(
            adbPath: adbPath,
            serial: serial,
            commandExecutor: commandExecutor,
            timeoutNanoseconds: min(operationTimeoutNanoseconds, 10_000_000_000)
        )
    }

    private static func isRotationGeometryMismatch(_ error: TrailError) -> Bool {
        error.code == .protocolMismatch
            && error.details.contains(.init(key: "reason", value: "screenshot_pixel_size_mismatch"))
    }

    private func streamCapabilityUnavailable() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "Android screen streaming is unavailable for this Session.",
            details: [.init(key: "capability", value: "screenStream")]
        )
    }

    // MARK: Perception and input

    nonisolated var elementGrounding: ElementGrounding { .runtime }

    func capturePerception(_ request: PerceptionRequest) async throws -> PlatformPerceptionObservation {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        let connection = try unlockedRunner(for: "perception")
        return try await reportingDisconnection {
            try await synchronizationGate.withObservation {
                try await connection.capturePerception(request)
            }
        }
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await reportingDisconnection { try await dispatchInput(request) }
    }

    private func dispatchInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        switch request.action {
        case .physical(.shake):
            // A real device has no sensor Trail can drive.
            throw physicalUnsupported(capability: "shake")
        case let .physical(.pressKey(key, modifiers)) where !modifiers.isEmpty:
            // A key with modifiers always goes through scrcpy, whatever the Runner's phase: its
            // control socket carries the meta state and the modifier key edges (`adb shell input
            // keyevent` and the Runner's key injection carry neither).
            return try await performOverScrcpy(.pressKey(key, modifiers: modifiers))
        case let .physical(.multiTouch(gesture)):
            // Several fingers always go through scrcpy, whatever the Runner's phase: its control
            // socket takes one pointer per finger.
            if case let .failed(error) = runnerPhase { throw error }
            let started = clock.now()
            let touches = try await readerTouchDriver().multiTouch(gesture)
            return PlatformActionResult(
                resolution: nil,
                resolutionNanoseconds: 0,
                dispatchNanoseconds: clock.now() &- started,
                touches: touches
            )
        case let .physical(.pressButton(button, hold)):
            return try await pressHardwareButton(button, holdMilliseconds: hold.milliseconds)
        case let .physical(action):
            // Touch and keys reach the lock screen too, so the user's PIN can be entered.
            if !runnerIsReady {
                // No Runner before the first unlock after a boot: keys go through adb (the PIN
                // never rides a process argument), touches through scrcpy's control socket.
                if let command = AndroidLockScreenKeys.shellCommand(for: action) {
                    return try await typeOnLockScreen(command)
                }
                switch action {
                case .tap, .doubleTap, .longPress, .swipe, .drag:
                    return try await performOverScrcpy(action, driver: readerTouchDriver())
                default:
                    return try await performOverScrcpy(action)
                }
            }
            // With TalkBack exploring by touch, finger gestures go through Trail's touch screen so
            // TalkBack sees them, just as on a real finger.
            if let reader = try await screenReaderTouchRequest(for: request) {
                if reader.twoFingers, case let .physical(.swipe(from, to, duration)) = reader.request.action {
                    let started = clock.now()
                    try await scrcpyInputDriver().twoFingerSwipe(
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
                if case let .physical(routed) = reader.request.action {
                    return try await performOverScrcpy(routed, driver: readerTouchDriver())
                }
            }
            do {
                return try await runner(for: "input").performInput(request)
            } catch let error as TrailError where error.code == .targetNotActionable {
                // The keyguard's PIN/password entry is no editable field to accessibility, so the
                // Runner types nothing there ("no focused editable field"). adb's key injection
                // reaches it: only for keys and typing, only while the lock screen is up.
                guard deviceLockState() == .locked,
                      let command = AndroidLockScreenKeys.shellCommand(for: action)
                else { throw error }
                return try await typeOnLockScreen(command)
            }
        case .element:
            if let reader = try await screenReaderTouchRequest(for: request) {
                if case let .physical(routed) = reader.request.action {
                    return try await performOverScrcpy(routed, driver: readerTouchDriver())
                }
            }
            return try await unlockedRunner(for: "input").performInput(request)
        }
    }

    private func typeOnLockScreen(_ command: String) async throws -> PlatformActionResult {
        let started = clock.now()
        do {
            try await socketShell(serial, command)
        } catch {
            // What was typed is the user's credential: the error (which names the command) is
            // neither logged nor passed on.
            AndroidLog.input.debug("android_device_lock_screen_keys_failed serial=\(serial, privacy: .private)")
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android device did not take the keys on its lock screen.",
                retryable: true,
                details: [.init(key: "operation", value: "android-lock-screen-keys")]
            )
        }
        return PlatformActionResult(resolution: nil, resolutionNanoseconds: 0, dispatchNanoseconds: clock.now() &- started)
    }

    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        try await reportingDisconnection {
            if let active = pointerGesture, active.gestureID == event.gestureID {
                try await continuePointerGesture(active, with: event)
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
    }

    /// With TalkBack exploring by touch a gesture goes through Trail's touch screen. Otherwise it
    /// starts on the Runner when it is one finger and the Runner is ready, on scrcpy's control
    /// socket when not.
    private func beginPointerGesture(_ event: InteractivePointerEvent) async throws {
        guard event.contacts.allSatisfy({ $0.phase == .began }) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The interactive pointer phase is stale or out of order."
            )
        }
        let route: PointerGestureRoute
        if await screenReaderExploresTouch() {
            route = .touchScreen(try await currentGeometry().display)
        } else if event.fingerCount == 1, runnerIsReady {
            route = .runner
        } else {
            route = .scrcpy
        }
        try await sendPointer(event, route: route)
    }

    private func continuePointerGesture(
        _ active: (gestureID: String, route: PointerGestureRoute, contacts: [InteractivePointerContact]),
        with event: InteractivePointerEvent
    ) async throws {
        if case .runner = active.route, event.fingerCount > 1 {
            try await migratePointerGestureToScrcpy(active, with: event)
        } else {
            try await sendPointer(event, route: active.route)
        }
    }

    /// Sends one frame on `route` and keeps the gesture's fingers; the final frame ends it, also
    /// when it fails (keeping it would refuse every next touch).
    private func sendPointer(_ event: InteractivePointerEvent, route: PointerGestureRoute) async throws {
        do {
            switch route {
            case .runner:
                try await runner(for: "interactivePointer").performInteractivePointer(event)
            case .scrcpy:
                try await scrcpyInputDriver().perform(event)
            case let .touchScreen(display):
                try await scrcpyInputDriver(touchScreenOn: display).perform(event)
            }
        } catch {
            if event.isFinal { pointerGesture = nil }
            throw error
        }
        pointerGesture = event.isFinal
            ? nil
            : (event.gestureID, route, event.contacts.filter { $0.phase != .ended && $0.phase != .cancelled })
    }

    /// A new finger came down on a gesture the Runner holds with one: cancel the Runner's finger at
    /// its last point and continue the gesture on scrcpy with every finger still down beginning in
    /// this frame. The gesture stays on scrcpy until its end.
    private func migratePointerGestureToScrcpy(
        _ active: (gestureID: String, route: PointerGestureRoute, contacts: [InteractivePointerContact]),
        with event: InteractivePointerEvent
    ) async throws {
        pointerGesture = nil
        if let held = active.contacts.first {
            do {
                let cancel = try InteractivePointerEvent(
                    gestureID: event.gestureID,
                    sequence: event.sequence,
                    contacts: [try InteractivePointerContact(id: held.id, phase: .cancelled, point: held.point)]
                )
                try await runner(for: "interactivePointer").performInteractivePointer(cancel)
            } catch {
                // Best effort: the gesture goes on over scrcpy either way.
                AndroidLog.runner.debug(
                    "android_pointer_migration_runner_cancel_failed gesture=\(event.gestureID, privacy: .private) error=\(error: error)"
                )
            }
        }
        let down = try event.contacts
            .filter { $0.phase != .ended && $0.phase != .cancelled }
            .map { try InteractivePointerContact(id: $0.id, phase: .began, point: $0.point) }
        guard !down.isEmpty else { return }
        let migrated = try InteractivePointerEvent(gestureID: event.gestureID, sequence: event.sequence, contacts: down)
        // Recorded before the send: if it fails after a finger went down, the daemon's cancel frame and
        // the teardown still find the gesture and lift its fingers.
        pointerGesture = (event.gestureID, .scrcpy, down)
        try await sendPointer(migrated, route: .scrcpy)
    }

    /// Lifts the fingers of a live pointer gesture still down; best-effort, logged.
    private func liftPointerGesture() async {
        guard let active = pointerGesture else { return }
        pointerGesture = nil
        do {
            switch active.route {
            case .scrcpy, .touchScreen:
                let lift = try InteractivePointerEvent(
                    gestureID: active.gestureID,
                    sequence: UInt64.max,
                    contacts: active.contacts.map { try InteractivePointerContact(id: $0.id, phase: .ended, point: $0.point) }
                )
                if case let .touchScreen(display) = active.route {
                    try await scrcpyInputDriver(touchScreenOn: display).perform(lift)
                } else {
                    try await scrcpyInputDriver().perform(lift)
                }
            case .runner:
                guard let held = active.contacts.first else { return }
                let cancel = try InteractivePointerEvent(
                    gestureID: active.gestureID,
                    sequence: UInt64(Int64.max),
                    contacts: [try InteractivePointerContact(id: held.id, phase: .cancelled, point: held.point)]
                )
                try await runner(for: "interactivePointer").performInteractivePointer(cancel)
            }
        } catch {
            AndroidLog.runner.debug("android_pointer_gesture_release_failed error=\(error: error)")
        }
    }

    /// Touches and system keys through scrcpy (`AndroidScrcpyInputDriver`), before the Runner or
    /// for the screen reader: the mirror's own control socket, started here when no viewer
    /// started it.
    private func performOverScrcpy(
        _ action: PhysicalInputAction,
        driver: AndroidScrcpyInputDriver? = nil
    ) async throws -> PlatformActionResult {
        if case let .failed(error) = runnerPhase { throw error }
        let started = clock.now()
        try await (driver ?? scrcpyInputDriver()).perform(action)
        // The touch it made, for an element action routed here (the screen reader's finger): the
        // Runtime shows and records it.
        return PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: 0,
            dispatchNanoseconds: clock.now() &- started,
            touches: PerformedTouch(action).map { [$0] } ?? []
        )
    }

    /// The driver whose fingers TalkBack reads while it explores by touch.
    private func readerTouchDriver() async throws -> AndroidScrcpyInputDriver {
        guard await screenReaderExploresTouch() else { return try scrcpyInputDriver() }
        return try scrcpyInputDriver(touchScreenOn: try await currentGeometry().display)
    }

    private func scrcpyInputDriver(touchScreenOn display: ScreenDisplay?) throws -> AndroidScrcpyInputDriver {
        var driver = try scrcpyInputDriver()
        driver.touchScreen = .init(channels: scrcpyTouchScreens, display: display)
        return driver
    }

    func scrcpyInputDriver() throws -> AndroidScrcpyInputDriver {
        guard let streamHub else { throw streamCapabilityUnavailable() }
        let reader = displayGeometryReader
        return AndroidScrcpyInputDriver(
            streamHub: streamHub,
            geometry: { try await reader.read() },
            clock: clock
        )
    }

    /// The Runner's geometry once it is ready; before that, the same geometry read over adb.
    func currentGeometry() async throws -> ScreenGeometry {
        switch runnerPhase {
        case let .ready(connection): try await connection.screenGeometry()
        case .locked, .unlocking: try await displayGeometryReader.read()
        case let .failed(error): throw error
        }
    }

    func performHardwareButton(_ button: HardwareButton, phase: HardwareButtonPhase) async throws {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        // Validate the button on both edges so an unsupported button fails fast on press.
        let keyCode = try AndroidDeviceHardwareButtons.keyCode(for: button)
        switch phase {
        case .down:
            heldButtons[button] = clock.now()
        case .up:
            guard let pressedAt = heldButtons.removeValue(forKey: button) else { return }
            let elapsedNanoseconds = clock.now() &- pressedAt
            let longPress = elapsedNanoseconds >= AndroidDeviceHardwareButtons.longPressThresholdNanoseconds
            try await reportingDisconnection {
                try await self.sendHardwareKeyEvent(keyCode: keyCode, longPress: longPress, button: button)
            }
        }
    }

    private func pressHardwareButton(
        _ button: HardwareButton,
        holdMilliseconds: UInt64
    ) async throws -> PlatformActionResult {
        let keyCode = try AndroidDeviceHardwareButtons.keyCode(for: button)
        let longPress = holdMilliseconds >= AndroidDeviceHardwareButtons.longPressThresholdMilliseconds
        let started = clock.now()
        try await sendHardwareKeyEvent(keyCode: keyCode, longPress: longPress, button: button)
        return PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: 0,
            dispatchNanoseconds: clock.now() &- started
        )
    }

    private func sendHardwareKeyEvent(
        keyCode: Int,
        longPress: Bool,
        button: HardwareButton
    ) async throws {
        let command = AndroidDeviceHardwareButtons.shellCommand(keyCode: keyCode, longPress: longPress)
        do {
            try await socketShell(serial, command)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AndroidLog.input.debug(
                "android_device_hardware_button_failed serial=\(serial, privacy: .private) button=\(button.rawValue, privacy: .private) longPress=\(longPress, privacy: .public) error=\(error: error)"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android device did not take the hardware button press over adb.",
                retryable: true,
                details: [
                    .init(key: "operation", value: "android-hardware-button"),
                    .init(key: "button", value: button.rawValue),
                ]
            )
        }
    }

    func screenContentChanges() async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        guard let connection = try runner(for: "screen changes") as? any AndroidRunnerPushConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Android Runner does not signal screen changes."
            )
        }
        return try await connection.pushes(.uiChanged)
    }

    // MARK: Applications

    func listInstalledApplications() async throws -> [InstalledApplication] {
        try await admitted { try await self.applicationProvider.listInstalledApplications() }
    }

    func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        try await admitted { try await self.applicationProvider.applicationIcon(applicationID) }
    }

    func installApplication(at bundleURL: URL) async throws -> String? {
        try await admitted { try await self.applicationProvider.installApplication(at: bundleURL) }
    }

    nonisolated func bindSession(_ context: SessionConnectionContext) {
        sessionContext.withLock { $0 = context }
    }

    /// The person's data on a physical device is real: erasing it needs their yes, once per application
    /// and Session.
    private func confirmErasure(_ effect: ConfirmableEffect, of applicationID: String, _ summary: String) async throws {
        let request = ConfirmationRequest(effect: effect, subject: applicationID, summary: summary)
        guard let context = sessionContext.withLock({ $0 }) else { throw TrailError.confirmationRequired(request) }
        try await context.requireConfirmation(request)
    }

    func uninstallApplication(_ applicationID: String) async throws {
        try await confirmErasure(
            .applicationUninstall,
            of: applicationID,
            "Uninstalls \(applicationID) from this Android device, with its data."
        )
        try await admitted { try await self.applicationProvider.uninstallApplication(applicationID) }
    }

    func launchApplication(_ applicationID: String, options: ApplicationLaunchOptions) async throws {
        try await admitted(requiringUnlocked: "launchApplication") {
            try await self.applicationProvider.launchApplication(applicationID, options: options)
        }
    }

    func activateApplication(_ applicationID: String) async throws {
        try await admitted(requiringUnlocked: "activateApplication") {
            try await self.applicationProvider.activateApplication(applicationID)
        }
    }

    func terminateApplication(_ applicationID: String) async throws {
        try await admitted { try await self.applicationProvider.terminateApplication(applicationID) }
    }

    func resetApplication(_ applicationID: String) async throws {
        try await confirmErasure(
            .applicationReset,
            of: applicationID,
            "Erases the data of \(applicationID) on this Android device."
        )
        try await admitted(requiringUnlocked: "resetApplication") {
            try await self.applicationProvider.resetApplication(applicationID)
        }
    }

    func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails {
        try await admitted {
            try await self.applicationProvider.applicationDetails(applicationID, includeDataSize: includeDataSize)
        }
    }

    func clearApplicationData(_ applicationID: String) async throws {
        try await confirmErasure(
            .applicationReset,
            of: applicationID,
            "Erases the data of \(applicationID) on this Android device."
        )
        try await admitted { try await self.applicationProvider.clearApplicationData(applicationID) }
    }

    func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] {
        try await admitted { try await self.applicationProvider.exportApplication(applicationID, to: directory) }
    }

    func openApplicationURL(_ url: URL) async throws {
        try await admitted(requiringUnlocked: "openURL") { try await self.applicationProvider.openURL(url) }
    }

    func observeApplicationContext() async throws -> ApplicationContextObservationStream {
        try await admitted { try await self.applicationContextProvider.observe() }
    }

    func reconcileApplicationContext() async throws -> ApplicationContextObservation {
        try await admitted { try await self.applicationContextProvider.reconcile() }
    }

    // MARK: Helpers

    func admitted<Value: Sendable>(
        requiringUnlocked capability: String? = nil,
        _ operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        if let capability, deviceLockState() != .unlocked { throw lockedError(capability: capability) }
        return try await reportingDisconnection(operation)
    }

    /// What failed because the generation's route went away (the Runner's socket closes with the
    /// cable) is said as such: `device_disconnected`, never the Runner's own error. An action whose
    /// outcome is unknown keeps that code (it may have reached the device). Only a failure that can
    /// be the transport going away asks about the route: an ordinary failure (target not
    /// actionable, locked) is answered at once, without waiting for adb.
    func reportingDisconnection<Value: Sendable>(
        _ operation: () async throws -> Value
    ) async throws -> Value {
        do {
            return try await operation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard Self.mayBeTransportLoss(error), await routeLost() else { throw error }
            AndroidLog.runner.debug("android_device_route_lost serial=\(serial, privacy: .private) error=\(error: error)")
            throw (error as? TrailError)?.disconnecting(deviceID: deviceID)
                ?? TrailError.deviceDisconnected(deviceID: deviceID)
        }
    }

    /// The failures a lost transport surfaces as: the Runner unreachable or timing out, an action
    /// without outcome, or an I/O error that is not a Trail error at all.
    static func mayBeTransportLoss(_ error: any Error) -> Bool {
        guard let error = error as? TrailError else { return true }
        switch error.code {
        case .runnerUnavailable, .timeout, .actionOutcomeUnknown: return true
        default: return false
        }
    }

    var runnerIsReady: Bool {
        if case .ready = runnerPhase { true } else { false }
    }

    func runner(for capability: String) throws -> any AndroidRunnerSessionCapabilityConnection {
        switch runnerPhase {
        case let .ready(connection): return connection
        case .locked, .unlocking: throw lockedError(capability: capability)
        case let .failed(error): throw error
        }
    }

    func runnerIfReady() throws -> (any AndroidRunnerSessionCapabilityConnection)? {
        switch runnerPhase {
        case let .ready(connection): return connection
        case .locked, .unlocking: return nil
        case let .failed(error): throw error
        }
    }

    func runnerReadySignal() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        if case .ready = runnerPhase {
            continuation.yield()
            continuation.finish()
        } else if isClosing {
            continuation.finish()
        } else {
            runnerReadyWaiters.append(continuation)
        }
        return stream
    }

    var isSessionClosing: Bool { isClosing }

    func admitOperation() throws {
        guard !isClosing else { throw sessionClosing() }
        activeOperationCount += 1
    }

    func finishOperation() {
        activeOperationCount -= 1
        guard activeOperationCount == 0 else { return }
        let waiters = operationDrainWaiters
        operationDrainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// The Runner, for what needs the app on screen: refused while the lock screen is up.
    private func unlockedRunner(for capability: String) throws -> any AndroidRunnerSessionCapabilityConnection {
        let connection = try runner(for: capability)
        if deviceLockState() != .unlocked { throw lockedError(capability: capability) }
        return connection
    }

    func lockedError(capability: String) -> TrailError {
        if case .unlocking = runnerPhase { return .deviceUnlocking(capability: capability) }
        return .deviceLocked(capability: capability)
    }

    private func physicalUnsupported(capability: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "A physical Android device offers no channel for this capability.",
            details: [
                .init(key: "reason", value: PhysicalDeviceDiagnostic.physicalUnsupported.rawValue),
                .init(key: "capability", value: capability),
            ]
        )
    }

    private func sessionClosing() -> TrailError {
        TrailError(
            code: .sessionStale,
            message: "The Android device Session is shutting down.",
            retryable: true
        )
    }

    /// A bounded adb round trip: what a Session without its Runner yet stands on.
    private func pingHost() async throws {
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", "getprop", "sys.boot_completed"],
                outputLimitBytes: 4 * 1_024
            ),
            timeoutNanoseconds: min(operationTimeoutNanoseconds, 5_000_000_000)
        )
        guard result.termination.succeeded,
              result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android device did not answer over adb.",
                retryable: true,
                details: [.init(key: "operation", value: "android-host-ping")]
            )
        }
    }

    private func waitForOperationsToDrain() async {
        guard activeOperationCount > 0 else { return }
        await withCheckedContinuation { operationDrainWaiters.append($0) }
    }
}

/// Keys for the lock screen's credential entry through `adb shell input`, which the keyguard
/// takes where accessibility input does not.
enum AndroidLockScreenKeys {
    /// Nil for anything else, and for text `input text` cannot carry exactly: it reads `%s` as a
    /// space, so a `%` would type something else than the user's credential.
    static func shellCommand(for action: PhysicalInputAction) -> String? {
        switch action {
        case let .typeFocused(text):
            // Printable ASCII only (what a PIN or password pad types), and no `%`.
            guard !text.isEmpty, !text.contains("%"),
                  text.allSatisfy({ $0.asciiValue.map { (0x20 ..< 0x7F).contains($0) } ?? false })
            else { return nil }
            return "input text " + AndroidShell.quote(text.replacingOccurrences(of: " ", with: "%s"))
        case let .pressKey(key, modifiers):
            // `input keyevent` carries no meta state: a chord goes through scrcpy instead.
            guard modifiers.isEmpty else { return nil }
            return "input keyevent \(keyCode(key))"
        default:
            return nil
        }
    }

    /// `android.view.KeyEvent` codes.
    static func keyCode(_ key: InputKey) -> Int {
        switch key {
        case .return: 66
        case .deleteBackward: 67
        case .tab: 61
        case .escape: 111
        case .space: 62
        case .arrowUp: 19
        case .arrowDown: 20
        case .arrowLeft: 21
        case .arrowRight: 22
        }
    }
}

/// Hardware buttons injected through `adb shell input keyevent` on physical Android devices.
///
/// Android's `input keyevent` is atomic (short press or `--longpress`), so live `.down`/`.up`
/// presses measure the hold duration and dispatch `--longpress` once it crosses Android's standard
/// 500 ms long-press threshold (`ViewConfiguration.getLongPressTimeout`).
enum AndroidDeviceHardwareButtons {
    static let longPressThresholdMilliseconds: UInt64 = 500
    static let longPressThresholdNanoseconds: UInt64 = longPressThresholdMilliseconds * 1_000_000

    /// `android.view.KeyEvent` codes: `VOLUME_UP` 24, `VOLUME_DOWN` 25, `POWER` 26, `CAMERA` 27.
    /// Android has no Action button.
    static func keyCode(for button: HardwareButton) throws -> Int {
        switch button {
        case .volumeUp: 24
        case .volumeDown: 25
        case .power: 26
        case .cameraControl: 27
        case .action:
            throw TrailError(
                code: .inputUnsupported,
                message: "This device has no such hardware button.",
                details: [.init(key: "button", value: button.rawValue)]
            )
        }
    }

    static func shellCommand(keyCode: Int, longPress: Bool) -> String {
        longPress ? "input keyevent --longpress \(keyCode)" : "input keyevent \(keyCode)"
    }
}

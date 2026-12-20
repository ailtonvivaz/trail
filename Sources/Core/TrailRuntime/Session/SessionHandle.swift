import Foundation
import Synchronization

/// People share the device view. Each agent has a separate app of interest.
enum ApplicationSelectionKey: Sendable, Hashable {
    case shared
    case agent(SessionClientKind, String)

    init(_ owner: SessionOwnerSnapshot) {
        self.init(kind: owner.clientKind, instanceID: owner.clientInstanceID)
    }

    init(kind: SessionClientKind, instanceID: String) {
        self = kind.isAgentControlClient ? .agent(kind, instanceID) : .shared
    }
}

struct LeaseIdentity: Sendable, Hashable {
    let selection: ApplicationSelectionKey
    let token: GenerationToken
    let leaseID: String
}

struct LeaseGrant: Sendable {
    let identity: LeaseIdentity
    let access: DeviceSessionAccess
}

public struct DeviceSessionAccess: Sendable {
    private let slot: SessionSlot
    private let lease: LeaseIdentity

    init(slot: SessionSlot, lease: LeaseIdentity) {
        self.slot = slot
        self.lease = lease
    }

    public var deviceID: DeviceID { lease.token.deviceID }
    public var sessionID: String { lease.token.sessionID }
    public var generation: UInt64 { lease.token.ordinal }
    /// The boot this generation runs on now (a restart inside the Session changes it).
    package var bootIdentity: String { slot.currentBootIdentity(for: lease.token) }

    /// Throws `confirmationRequired` unless `confirmed` is true or (scope `.session`) the effect was
    /// confirmed earlier in this Session; a call with `confirmed == true` records it (`.session`
    /// scope only: an `.everyCall` effect is asked again next time).
    public func requireConfirmation(_ request: ConfirmationRequest, confirmed: Bool) async throws {
        try await slot.requireConfirmation(request, confirmed: confirmed, lease: lease)
    }

    /// Effects confirmed in this Session (diagnostic, `session probe`).
    public func confirmedEffects() async -> Set<ConfirmableEffect> {
        await slot.confirmedEffects(lease: lease)
    }

    /// Writes what the device has now, BEFORE Trail changes it. The first original of a key
    /// is kept. A write error aborts the change: no ledger entry, no change. The connection must
    /// conform to `DeviceRestoring`, or the entry could never be undone.
    public func recordRestore<Value: Encodable & Sendable>(
        _ key: DeviceRestoreKey,
        original: Value,
        lifetime: DeviceRestoreLifetime = .session
    ) async throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(original)
        } catch {
            throw TrailError(
                code: .internal,
                message: "The value to restore could not be encoded; nothing was changed."
            )
        }
        try await slot.recordRestore(key, original: data, lifetime: lifetime, lease: lease)
    }

    /// The provider undid the change itself (the person asked to stop the simulation): the entry goes.
    public func forgetRestore(_ key: DeviceRestoreKey) async throws {
        try await slot.forgetRestore(key, lease: lease)
    }

    package func invalidateSession(_ reason: TrailError) async {
        await slot.invalidate(reason: reason, lease: lease)
    }

    public func ping() async throws -> SessionPingReceipt {
        try await slot.ping(lease: lease)
    }

    /// Liveness for long holds such as the screen stream: never starts an on-demand Runner.
    public func confirmLeaseReadiness() async throws -> SessionPingReceipt {
        try await slot.ping(lease: lease, scope: .lease)
    }

    public func screenGeometry() async throws -> ScreenInfo {
        try await slot.screenGeometry(lease: lease)
    }

    public func captureScreenshot() async throws -> ScreenCapture {
        try await slot.captureScreenshot(lease: lease)
    }

    public func resolveDeviceFrame() async throws -> DeviceFrameSnapshot? {
        try await slot.resolveDeviceFrame(lease: lease)
    }

    func operationFocus(_ requested: String?, reading: Bool = false) async throws -> ApplicationFocus {
        try await slot.operationFocus(requested, reading: reading, lease: lease)
    }

    public func capturePerceptionSnapshot(
        _ requested: PerceptionRequest? = nil,
    ) async throws -> PerceptionSnapshot {
        let focus: ApplicationFocus?
        let request: PerceptionRequest
        if let requested {
            focus = nil
            request = requested
        } else {
            let current = try await operationFocus(nil, reading: true)
            focus = current
            request = try PerceptionRequest(applicationID: current.identifier)
        }
        let presence = try await slot.requireReadableApplication(request.applicationID, lease: lease)
        let snapshot = try await slot.capturePerceptionSnapshot(request, lease: lease)
        let reader = try await screenReaderForAction(expecting: nil)
        try await focus?.check()
        return snapshot.reading(presence: presence, screenReader: reader)
    }

    public func captureVisualObservation() async throws -> VisualObservation {
        try await slot.captureVisualObservation(lease: lease)
    }

    func performScrollSwipe(_ request: InputActionRequest, focus: ApplicationFocus) async throws -> ActionReceipt {
        try await slot.performInput(request, focus: focus, lease: lease)
    }

    public func performInput(_ request: InputActionRequest) async throws -> ActionReceipt {
        try await slot.trackingVideoInput(request) { try await preparedInput(request) }
    }

    private func preparedInput(_ request: InputActionRequest) async throws -> ActionReceipt {
        let reader = try await screenReaderForAction(expecting: request.expectScreenReader)
        let focus: ApplicationFocus?
        if case let .element(action) = request.action {
            let requested: String? = switch action.application {
            case .foreground: request.completion.applicationID
            case let .identifier(id): id
            }
            focus = try await operationFocus(requested)
            if let focus { try validateReference(action.query, applicationID: focus.identifier) }
        } else {
            focus = nil
        }
        let scrolled = try await scrollIntoView(for: request, focus: focus)
        var receipt = try await slot.performInput(request, focus: focus, lease: lease)
        receipt.scroll = scrolled
        receipt.screenReader = reader
        return receipt
    }

    /// The device's screen reader (nil: the platform has none).
    public func screenReaderState() async throws -> ScreenReaderState? {
        try await slot.screenReaderState(lease: lease)
    }

    /// Reads the reader before an action: checks the action's expectation and returns the
    /// state for the receipt. Without an expectation a failed read only drops the field.
    func screenReaderForAction(
        expecting expectation: ScreenReaderExpectation?
    ) async throws -> ScreenReaderState? {
        guard let expectation else {
            do {
                return try await slot.screenReaderState(lease: lease)
            } catch let error as TrailError where error.code != .sessionStale {
                RuntimeLog.debug(
                    category: "session",
                    "screen_reader_state_read_failed error=\(error: error)"
                )
                return nil
            }
        }
        let state = try await slot.screenReaderState(lease: lease)
        try expectation.check(state)
        return state
    }

    public func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        try await slot.performInteractivePointer(event, lease: lease)
    }

    public func performHardwareButton(_ button: HardwareButton, phase: HardwareButtonPhase) async throws {
        try await slot.performHardwareButton(button, phase: phase, lease: lease)
    }

    /// The device's lock state; nil when the platform reports none (the device never keeps a
    /// Session from its capabilities behind a lock screen).
    public func deviceLockState() async throws -> DeviceLockState? {
        try await slot.deviceLockState(lease: lease)
    }

    /// The protected screen (Android `FLAG_SECURE`) the guest shows now; its capture is black.
    /// `protectedScreen` is nil when nothing is protected or the platform has no such screens.
    public func protectedScreen() async throws -> ProtectedScreenObservation {
        try await slot.protectedScreen(lease: lease)
    }

    /// The fold of a multi-panel device; `capability_unavailable` on a single-panel device.
    public func foldState() async throws -> DeviceFoldObservation {
        try await slot.foldState(lease: lease)
    }

    /// "The fold may have changed" while the stream is consumed; borrows this lease, so the
    /// caller keeps it open meanwhile. `capability_unavailable` without a fold or a signal.
    public func observeFoldChanges() async throws -> AsyncStream<Void> {
        try await slot.observeFoldChanges(lease: lease)
    }

    /// "What is on screen may have changed" while the stream is consumed; borrows this lease,
    /// so the caller keeps it open meanwhile. `capability_unavailable` without such a signal.
    public func observeScreenContentChanges() async throws -> AsyncStream<Void> {
        try await slot.observeScreenContentChanges(lease: lease)
    }

    /// "The device's lock state may have changed" while the stream is consumed; borrows this
    /// lease. `capability_unavailable` without such a signal.
    public func observeDeviceLockChanges() async throws -> AsyncStream<Void> {
        try await slot.observeDeviceLockChanges(lease: lease)
    }

    /// "The screen geometry may have changed" (a turn, a fold, a resize) while the stream is
    /// consumed; borrows this lease. `capability_unavailable` without such a signal.
    public func observeScreenGeometryChanges() async throws -> AsyncStream<Void> {
        try await slot.observeScreenGeometryChanges(lease: lease)
    }

    /// "A runtime permission may have changed" while the stream is consumed; borrows this lease.
    /// `capability_unavailable` without such a signal.
    public func observeRuntimePermissionChanges() async throws -> AsyncStream<Void> {
        try await slot.observeRuntimePermissionChanges(lease: lease)
    }

    /// "An application may have been installed, updated or removed" while the stream is consumed;
    /// borrows this lease. `capability_unavailable` without such a signal.
    public func observeApplicationInventoryChanges() async throws -> AsyncStream<Void> {
        try await slot.observeApplicationInventoryChanges(lease: lease)
    }

    /// "Language, region, time zone or time may have changed" while the stream is consumed;
    /// borrows this lease. `capability_unavailable` without such a signal.
    public func observeRegionalSettingsChanges() async throws -> AsyncStream<Void> {
        try await slot.observeRegionalSettingsChanges(lease: lease)
    }

    /// "An accessibility, display or screen reader setting may have changed" while the stream is
    /// consumed; borrows this lease. `capability_unavailable` without such a signal.
    public func observeSystemSettingsChanges() async throws -> AsyncStream<Void> {
        try await slot.observeSystemSettingsChanges(lease: lease)
    }

    /// "The screen reader said something" while the stream is consumed; borrows this lease.
    /// `capability_unavailable` without such a signal.
    public func observeScreenReaderSpeechChanges() async throws -> AsyncStream<Void> {
        try await slot.observeScreenReaderSpeechChanges(lease: lease)
    }

    /// "The device's location fix may have moved" while the stream is consumed; borrows this
    /// lease. `capability_unavailable` without such a signal.
    public func observeDeviceLocationChanges() async throws -> AsyncStream<Void> {
        try await slot.observeDeviceLocationChanges(lease: lease)
    }

    /// Explicit fold change (posture, pose or hinge angle). Never performed implicitly.
    public func changeFold(_ request: DeviceFoldChangeRequest) async throws -> DeviceFoldReceipt {
        try await slot.changeFold(request, lease: lease)
    }

    /// Holds the device in `orientation` (any device, foldable or not); returns once applied.
    @discardableResult
    public func setDeviceOrientation(_ orientation: DevicePhysicalOrientation) async throws -> SessionMutationReceipt {
        try await slot.setDeviceOrientation(orientation, lease: lease)
    }

    /// The device's own rotation lock ("rotate automatically"); `capability_unavailable` on a
    /// device without one (simulators, emulators and iOS devices turn through
    /// `setDeviceOrientation`).
    public func rotationLock() async throws -> DeviceRotationLockObservation {
        try await slot.rotationLock(lease: lease)
    }

    /// Turns the device's rotation automatic or locks it at its current turn, ordered with every
    /// other mutation; returns once the device took it. `capability_unavailable` without a lock.
    @discardableResult
    public func setRotationAutomatic(_ automatic: Bool) async throws -> SessionMutationReceipt {
        try await slot.setRotationAutomatic(automatic, lease: lease)
    }

    /// "The rotation lock may have changed" while the stream is consumed; borrows this lease.
    /// `capability_unavailable` without such a signal.
    public func observeRotationLockChanges() async throws -> AsyncStream<Void> {
        try await slot.observeRotationLockChanges(lease: lease)
    }

    /// Continuous hinge drive for live controls; returns once applied.
    @discardableResult
    public func driveFold(_ drive: DeviceFoldDrive) async throws -> SessionMutationReceipt {
        try await slot.driveFold(drive, lease: lease)
    }

    public func waitForSynchronization(
        _ request: SynchronizationWaitRequest,
    ) async throws -> SynchronizationResult {
        try await preservingVideoTime {
            if let condition = request.element {
                let focus = try await operationFocus(request.applicationID)
                try validateReference(condition.query, applicationID: focus.identifier)
                return try await waitForElement(request, condition: condition, focus: focus)
            }
            return try await slot.waitForSynchronization(request, lease: lease)
        }
    }

    func preservingVideoTime<Value: Sendable>(
        _ operation: @Sendable () async throws -> Value
    ) async rethrows -> Value {
        try await slot.preservingVideoTime(operation)
    }

    /// The Session's clock (see `ElementWaitOperation`).
    var runtimeClock: any RuntimeClock { slot.runtimeClock }

    public func openScreenStream() async throws -> ScreenStream {
        try await slot.openScreenStream(lease: lease)
    }

    /// Records the screen into `directory`, an empty folder the video owns, until stopped.
    /// `sound`: the effective request (setting and per-recording override already resolved).
    /// `continuing`: the video to go on with, from the termination of a recording on an earlier Session.
    public func startScreenVideo(
        directory: URL,
        sound: Bool = false,
        continuing: (any ScreenVideoContinuation)? = nil
    ) async throws -> ScreenVideo {
        try await slot.startScreenVideo(
            ScreenVideoRequest(directory: directory, sound: sound, continuing: continuing),
            lease: lease
        )
    }

    public func listApplications() async throws -> ApplicationList {
        try await slot.listApplications(lease: lease)
    }

    public func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        try await slot.applicationIcon(applicationID: applicationID, lease: lease)
    }

    public func applicationContextSnapshot() async throws -> ApplicationContextSnapshot {
        try await slot.applicationContextSnapshot(lease: lease)
    }

    /// Observes the application context reduced by this exact Session generation.
    /// This borrows the existing lease and never opens another device observer or owner.
    public func observeApplicationContext() async throws -> ApplicationContextSnapshotStream {
        try await slot.observeApplicationContext(lease: lease)
    }

    public func selectApplication(_ applicationID: String) async throws -> ApplicationOperationReceipt {
        try await slot.selectApplication(applicationID, lease: lease)
    }

    public func installApplication(at bundleURL: URL) async throws -> ApplicationOperationReceipt {
        try await slot.installApplication(at: bundleURL, lease: lease)
    }

    public func uninstallApplication(_ applicationID: String) async throws -> ApplicationOperationReceipt {
        try await slot.uninstallApplication(applicationID, lease: lease)
    }

    public func launchApplication(
        _ applicationID: String? = nil,
        options: ApplicationLaunchOptions = .init(),
    ) async throws -> ApplicationOperationReceipt {
        try await slot.launchApplication(applicationID, options: options, lease: lease)
    }

    public func activateApplication(
        _ applicationID: String? = nil,
    ) async throws -> ApplicationOperationReceipt {
        try await slot.activateApplication(applicationID, lease: lease)
    }

    public func terminateApplication(
        _ applicationID: String? = nil,
    ) async throws -> ApplicationOperationReceipt {
        try await slot.terminateApplication(applicationID, lease: lease)
    }

    public func resetApplication(
        _ applicationID: String? = nil,
    ) async throws -> ApplicationOperationReceipt {
        try await slot.resetApplication(applicationID, lease: lease)
    }

    public func clearApplicationData(
        _ applicationID: String? = nil,
    ) async throws -> ApplicationOperationReceipt {
        try await slot.clearApplicationData(applicationID, lease: lease)
    }

    public func applicationDetails(
        _ applicationID: String? = nil,
        includeDataSize: Bool = false,
    ) async throws -> ApplicationDetails {
        try await slot.applicationDetails(applicationID, includeDataSize: includeDataSize, lease: lease)
    }

    public func exportApplication(
        _ applicationID: String? = nil,
        to directory: URL,
    ) async throws -> ApplicationExport {
        try await slot.exportApplication(applicationID, to: directory, lease: lease)
    }

    public func openURL(_ url: URL) async throws -> ApplicationOperationReceipt {
        try await slot.openApplicationURL(url, lease: lease)
    }

    /// `changesDevice` false: only waits its turn behind the changes before it (a read that must
    /// see them), so it also runs while a Scenario owns the device.
    /// `videoGesture` names an action a recording keeps as a gesture (a screen reader command):
    /// it bounds a still stretch instead of ending the search for one.
    package func performOrderedMutation(
        label: String,
        changesDevice: Bool = true,
        videoGesture: String? = nil,
        operation: @Sendable @escaping () async throws -> Void,
    ) async throws -> SessionMutationReceipt {
        try await slot.performOrderedMutation(
            lease: lease,
            label: label,
            changesDevice: changesDevice,
            videoGesture: videoGesture,
            operation: operation,
        )
    }

    /// Borrows one narrow native capability from this exact Session connection.
    ///
    /// Platform adapters define nominal package-scoped protocols and use this seam instead of
    /// creating a second transport or automation session. The connection must not be retained by
    /// the operation. `SessionSlot` validates the lease and generation before and after the await.
    package func withPlatformConnection<Connection: Sendable, Value: Sendable>(
        as connectionType: Connection.Type,
        _ operation: @Sendable (Connection) async throws -> Value,
    ) async throws -> Value {
        try await slot.withPlatformConnection(
            as: connectionType,
            lease: lease,
            operation,
        )
    }
}

public final class SessionHandle: Sendable {
    private let slot: SessionSlot
    private let lease: LeaseIdentity
    private let onClose: (@Sendable () async -> Void)?
    private let isClosed = Mutex(false)

    public let access: DeviceSessionAccess

    init(slot: SessionSlot, grant: LeaseGrant, onClose: (@Sendable () async -> Void)? = nil) {
        self.slot = slot
        lease = grant.identity
        self.onClose = onClose
        access = grant.access
    }

    deinit {
        assert(
            isClosed.withLock { $0 },
            "SessionHandle leaked without an explicit close(): \(lease.leaseID)",
        )
    }

    public func close() async {
        let shouldClose = isClosed.withLock { closed in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        await slot.release(lease: lease)
        if let onClose {
            await onClose()
        }
    }

    public func withClaim<Result: Sendable>(
        _ kind: SessionClaimKind,
        operation: @Sendable (DeviceSessionAccess) async throws -> Result,
    ) async throws -> Result {
        guard !isClosed.withLock({ $0 }) else {
            throw TrailError(
                code: .sessionStale,
                message: "The Session handle is already closed.",
            )
        }

        let claimID = try await slot.acquireClaim(kind, lease: lease)
        do {
            let result = try await operation(access)
            await slot.releaseClaim(claimID, lease: lease)
            return result
        } catch {
            await slot.releaseClaim(claimID, lease: lease)
            throw error
        }
    }

    /// Whether the generation this handle leases was retired under it.
    package func generationEnded() async -> Bool {
        await !slot.generationIsLive(lease: lease)
    }

    package func markFiniteOperation() async {
        await slot.markFiniteOperation(lease: lease)
    }

    package func acquireClaim(_ kind: SessionClaimKind) async throws -> String {
        guard !isClosed.withLock({ $0 }) else {
            throw TrailError(
                code: .sessionStale,
                message: "The Session handle is already closed."
            )
        }
        return try await slot.acquireClaim(kind, lease: lease)
    }

    package func releaseClaim(_ claimID: String) async {
        await slot.releaseClaim(claimID, lease: lease)
    }
}

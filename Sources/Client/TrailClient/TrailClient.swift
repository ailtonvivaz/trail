import Foundation
import TrailInstallation

/// Stable product boundary used by the CLI and, later, by graphical and MCP surfaces.
/// Generated wire types never cross this façade.
///
/// This file is the shared core of the client: it reaches a daemon through `TrailClientCoreWire`
/// (the operations Trail Mobile and the Mac both need), the screen stream, the Session hold and the
/// observation connection. What only the Mac's own daemon offers lives in `TrailClient+Host*.swift`,
/// behind `hostServices`.
public struct TrailClient: Sendable {
    public let configuration: TrailClientConfiguration
    public let clientKind: TrailClientKind
    public let clientInstanceID: String

    private let lifecycle: any TrailClientDaemonLifecycle
    private let coreWireFactory: any TrailClientCoreWireFactory
    private let sessionHoldOpener: any TrailClientSessionHoldOpening
    private let screenStreamOpener: any TrailClientScreenStreamOpening
    /// The Mac-only capabilities (the full wire, log follow, Network events), installed by the
    /// initializers of a client of the local daemon. A client built with `init(remote:)` has none, and
    /// every operation that needs them fails `capability_unavailable`.
    package let hostServices: (any TrailHostServices)?
    /// Shared by every copy of this client: the lazily opened multiplexed observation connection.
    let liveConnections = TrailLiveConnectionStore()
    /// Shared by every copy of this client: the display name the daemon shows for it.
    private let names: TrailClientNameStore
    private let daemonNotices = TrailDaemonNoticeStore()

    init(
        configuration: TrailClientConfiguration,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        lifecycle: any TrailClientDaemonLifecycle,
        coreWireFactory: any TrailClientCoreWireFactory,
        sessionHoldOpener: any TrailClientSessionHoldOpening,
        screenStreamOpener: any TrailClientScreenStreamOpening = SystemTrailClientScreenStreamOpener(),
        hostServices: (any TrailHostServices)? = nil,
        clientName: String? = nil,
    ) {
        self.configuration = configuration
        self.clientKind = clientKind
        self.clientInstanceID = clientInstanceID
        names = TrailClientNameStore(clientName)
        self.lifecycle = lifecycle
        self.coreWireFactory = coreWireFactory
        self.sessionHoldOpener = sessionHoldOpener
        self.screenStreamOpener = screenStreamOpener
        self.hostServices = hostServices
    }

    /// Returns the first coexistence notice observed by this client, once.
    public func takeDaemonNotice() -> DaemonCoexistence.Notice? {
        daemonNotices.take()
    }

    /// The display name sent with every request (`X-Trail-Client-Name`); nil sends none and the
    /// daemon falls back to the client kind.
    public var clientName: String? { names.current }

    /// Renames the client for every later request, in every copy of it (the MCP server learns its
    /// agent's name only at `initialize`). A connection already open keeps the name it opened with.
    public func setClientName(_ name: String?) {
        names.set(name)
    }

    /// Read-only inspection. It never creates daemon state or starts `traild`.
    public func daemonStatus() async -> DaemonStatus {
        await lifecycle.status()
    }

    /// Fetches health only from the verified daemon that is already registered. It never starts
    /// `traild`; `nil` means no live registered daemon exists.
    public func daemonHealth() async throws -> DaemonHealth? {
        try await withExistingEndpoint { endpoint in
            let health = try await coreWireFactory.makeCoreClient(for: endpoint).health()
            guard health.daemonBootID == endpoint.daemonBootID else {
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "The daemon health response does not match the registered boot.",
                    retryable: true,
                    details: [.init(key: "reason", value: "daemon_boot_identity_mismatch")]
                )
            }
            return health
        }
    }

    /// Resolves or starts one daemon and returns only its public identity.
    @discardableResult
    public func ensureDaemon() async throws -> RunningDaemon {
        let state = try await ensureDaemonState()
        return runningDaemon(from: state)
    }

    /// `coldBoot` powers the device on instead of restoring its saved boot snapshot.
    public func startDevice(deviceID: String, coldBoot: Bool = false) async throws -> DeviceStartReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withDeviceProgress(
            "Starting the device",
            changing: "The device is booting",
            deviceID: deviceID
        ) {
            try await withEnsuredWire { wire in
                try await wire.startDevice(deviceID: deviceID, coldBoot: coldBoot)
            }
        }
    }

    public func stopDevice(deviceID: String) async throws -> DeviceStopReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await TrailProgress.stage("Stopping the device") {
            try await withEnsuredWire { wire in
                try await wire.stopDevice(deviceID: deviceID)
            }
        }
    }

    /// Retires the device's Session and restarts it (a stopped device is only started).
    public func restartDevice(deviceID: String) async throws -> DeviceRestartReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withDeviceProgress(
            "Restarting the device",
            changing: "The device is restarting",
            deviceID: deviceID
        ) {
            try await withEnsuredWire { wire in
                try await wire.restartDevice(deviceID: deviceID)
            }
        }
    }

    /// Takes the device over from the other Trail on this Mac that drives it. Only at the user's
    /// request: that Trail's Session ends.
    public func takeOverDevice(deviceID: String) async throws -> DeviceTakeOverReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredWire { wire in
            try await wire.takeOverDevice(deviceID: deviceID)
        }
    }

    /// The fold of a foldable device (posture of the lit panel and hinge angle). A single-panel
    /// device fails `capability_unavailable`.
    public func deviceFold(deviceID: String) async throws -> DeviceFoldResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredEndpoint { endpoint in
            try await coreWireFactory.makeCoreClient(for: endpoint).deviceFold(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Turns the rotation automatic (`true`: the sensor decides, and the restoration Trail owed the
    /// user is settled) or locks it at the rotation the device has now (`false`; Trail journals the
    /// user's own settings first and gives them back when the Session ends). Returns the setting
    /// read back. Never performed implicitly.
    public func setDeviceRotationLock(deviceID: String, automatic: Bool) async throws -> DeviceRotationLockResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredEndpoint { endpoint in
            try await coreWireFactory.makeCoreClient(for: endpoint).setDeviceRotationLock(
                deviceID: deviceID,
                automatic: automatic,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Explicitly moves the hinge of a foldable device. Never performed implicitly.
    /// `orientation` holds the device that way instead of the pose's own.
    public func changeDeviceFold(
        deviceID: String,
        target: DeviceFoldTarget,
        orientation: DevicePhysicalOrientation? = nil,
        sweepMilliseconds: Int? = nil
    ) async throws -> DeviceFoldChangeResult {
        try validateOperationIdentity(deviceID: deviceID)
        if case let .angle(degrees) = target {
            guard degrees.isFinite, (0 ... 180).contains(degrees) else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The hinge angle must be within 0...180 degrees."
                )
            }
        }
        if let sweepMilliseconds, !(0 ... 5_000).contains(sweepMilliseconds) {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The hinge sweep must be within 0...5000 milliseconds."
            )
        }
        return try await withEnsuredEndpoint { endpoint in
            try await coreWireFactory.makeCoreClient(for: endpoint).changeDeviceFold(
                deviceID: deviceID,
                target: target,
                orientation: orientation,
                sweepMilliseconds: sweepMilliseconds,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    public func screenInfo(deviceID: String) async throws -> ScreenInfo {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredEndpoint { endpoint in
            try await coreWireFactory.makeCoreClient(for: endpoint).screenInfo(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Resolves the real, provider-neutral physical frame for one device.
    ///
    /// `traild` owns source resolution and its content-addressed cache; callers receive only
    /// geometry plus validated bytes, never platform file paths or asset URLs.
    public func resolveDeviceFrame(deviceID: String) async throws -> DeviceFrame {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredWire { wire in
            try await wire.resolveDeviceFrame(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

/// Describes the device's 3D model: content-addressed, never a host path.

    /// A device without a hinge fails `capabilityUnavailable` (`reason=device_not_foldable`); a
    /// foldable whose model the Mac cannot provide fails the same code with
    /// `reason=model_unavailable`.
    public func resolveDeviceModel(deviceID: String) async throws -> DeviceModelDescriptor {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredWire { wire in
            try await wire.resolveDeviceModel(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Downloads the model `descriptor` names in bounded chunks into a new file in `directory`
    /// (the temporary directory by default) and returns it; the caller owns and moves it. Size
    /// and sha256 are checked before returning: a mismatch deletes the file and fails
    /// `protocolMismatch` with `reason=integrity`. A model that changed on the Mac since it was
    /// resolved fails `observationStale` (`reason=asset_changed`): resolve it again.
    public func downloadDeviceModel(
        _ descriptor: DeviceModelDescriptor,
        into directory: URL = FileManager.default.temporaryDirectory
    ) async throws -> URL {
        try validateOperationIdentity(deviceID: descriptor.deviceID)
        let clientKind = clientKind
        let clientInstanceID = clientInstanceID
        let downloader = DeviceModelDownloader { [self] offset, length in
            try await withEnsuredWire { wire in
                try await wire.readDeviceModelChunk(
                    descriptor,
                    offset: offset,
                    length: length,
                    clientKind: clientKind,
                    clientInstanceID: clientInstanceID
                )
            }
        }
        return try await downloader.download(descriptor, into: directory)
    }

    public func performInput(
        deviceID: String,
        action: InputAction,
        actionID: String? = nil,
        completion: InputCompletionPolicy = .dispatch,
        scrollIntoView: Bool = false,
        expectScreenReader: ScreenReaderExpectation? = nil,
    ) async throws -> ActionReceipt {
        try await performInput(
            deviceID: deviceID,
            action: action,
            actionID: actionID,
            completion: completion,
            scrollIntoView: scrollIntoView,
            expectScreenReader: expectScreenReader,
            agentEvidence: false
        )
    }

    private func performInput(
        deviceID: String,
        action: InputAction,
        actionID: String?,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool,
        expectScreenReader: ScreenReaderExpectation?,
        agentEvidence: Bool
    ) async throws -> ActionReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        try action.validated()
        if scrollIntoView {
            guard case .element = action else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "scrollIntoView only applies to an element action.",
                    details: [.init(key: "field", value: "scrollIntoView")]
                )
            }
        }
        try validateCompletion(completion, for: action)
        let actionID = actionID ?? UUID().uuidString.lowercased()
        guard let uuid = UUID(uuidString: actionID), uuid.uuidString.lowercased() == actionID else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Input action ID must be a canonical lowercase UUID.",
                details: [.init(key: "field", value: "actionId")],
            )
        }
        return try await withEnsuredEndpoint { endpoint in
            let wire = coreWireFactory.makeCoreClient(for: endpoint)
            return try await wire.performInput(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
                actionID: actionID,
                action: action,
                completion: completion,
                scrollIntoView: scrollIntoView,
                expectScreenReader: expectScreenReader,
                agentEvidence: agentEvidence
            )
        }
    }

    public func performAgentInput(
        deviceID: String,
        action: InputAction,
        actionID: String? = nil,
        completion: InputCompletionPolicy = .dispatch,
        scrollIntoView: Bool = false,
        expectScreenReader: ScreenReaderExpectation? = nil
    ) async throws -> ActionReceipt {
        try await performInput(
            deviceID: deviceID,
            action: action,
            actionID: actionID,
            completion: completion,
            scrollIntoView: scrollIntoView,
            expectScreenReader: expectScreenReader,
            agentEvidence: true
        )
    }

    public func openSessionHold(deviceID: String) async throws -> SessionHold {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredEndpoint { endpoint in
            try await sessionHoldOpener.open(
                endpoint: endpoint,
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Opens one connection-scoped screen stream and keeps its Runtime Session leased until close.
    public func openScreenStream(deviceID: String) async throws -> ScreenStream {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredEndpoint { endpoint in
            try await screenStreamOpener.open(
                endpoint: endpoint,
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Watches `deviceID` read-only through this daemon: the screen of the Session held on this
    /// Mac (by this daemon, or relayed from another Trail on this Mac that holds the device). The
    /// stream holds no lease (no presence, no agent control), takes no input and ends when that
    /// Session retires; until one exists, opening waits.
    public func watchScreenStream(deviceID: String) async throws -> ScreenStream {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredEndpoint { endpoint in
            try await screenStreamOpener.openWatching(
                endpoint: endpoint,
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Performs one operation with a ready endpoint. A 401 consumes exactly one credential
    /// refresh: `ensure()` reloads registry/token and the operation is attempted once more.
    func withEnsuredEndpoint<Result: Sendable>(
        operation: @Sendable (DaemonEndpoint) async throws -> Result,
    ) async throws -> Result {
        let timing = TrailClientTiming.shared
        let initial = try await timing.measure(TrailClientTiming.PhaseName.ensure) {
            try await ensureDaemonState()
        }
        do {
            return try await timing.measure(TrailClientTiming.PhaseName.operation) {
                try await operation(initial.endpoint.naming(clientName))
            }
        } catch let error as TrailClientError where error.code == .unauthenticated {
            let refreshed = try await timing.measure(TrailClientTiming.PhaseName.ensure) {
                try await ensureDaemonState()
            }
            return try await timing.measure(TrailClientTiming.PhaseName.operation) {
                try await operation(refreshed.endpoint.naming(clientName))
            }
        } catch let error as TrailClientError where error.code == .protocolMismatch {
            // The other Mac changed version since and no longer speaks the old one. It refuses a
            // version before it runs anything, so asking again in its own cannot repeat an action.
            guard let refreshed = try await lifecycle.renegotiated(from: initial.endpoint) else { throw error }
            return try await operation(refreshed.endpoint.naming(clientName))
        }
    }

    /// Whether the daemon that refused `endpoint`'s protocol now speaks another one this client knows.
    func speaksAnotherProtocol(than endpoint: DaemonEndpoint) async throws -> Bool {
        try await lifecycle.renegotiated(from: endpoint) != nil
    }

    func ensureDaemonState() async throws -> LoadedDaemonState {
        // A release client re-points a broken `trail` command link once per process (never creates one).
        TrailCommandLink.repairOncePerProcess()
        let state = try await lifecycle.ensure()
        if let notice = state.notice { daemonNotices.record(notice) }
        return state
    }

    /// Domain-extension seam for Client operations.
    ///
    /// Tool slices add their public methods in domain files and reuse this authenticated wire
    /// lifecycle instead of reaching into daemon discovery or duplicating retry behavior.
    func withEnsuredWire<Result: Sendable>(
        operation: @Sendable (any TrailClientCoreWire) async throws -> Result,
    ) async throws -> Result {
        try await withEnsuredEndpoint { endpoint in
            let wire = TrailClientTiming.shared.measureSynchronously(
                TrailClientTiming.PhaseName.makeClient
            ) {
                coreWireFactory.makeCoreClient(for: endpoint)
            }
            return try await operation(wire)
        }
    }

    #if canImport(Security)
    /// The remote endpoint this client was built for; nil for a local client.
    var remoteEndpoint: TrailRemoteEndpoint? { (lifecycle as? RemoteDaemonLifecycle)?.remote }
    #endif


    /// The pairing operations of a remote daemon, which answer before this device is paired.
    func withRemotePairingWire<Result: Sendable>(
        nearby: Bool = false,
        operation: @Sendable (any TrailClientCoreWire) async throws -> Result,
    ) async throws -> Result {
        #if canImport(Security)
        guard let remote = lifecycle as? RemoteDaemonLifecycle else {
            throw TrailClientError(code: .invalidArgument, message: "Pairing requires a connection to a remote computer.")
        }
        return try await remote.pairing(nearby: nearby) { endpoint in
            try await operation(coreWireFactory.makeCoreClient(for: endpoint))
        }
        #else
        throw TrailClientError(code: .hostTransportUnavailable, message: "Remote access is unavailable here.")
        #endif
    }

    /// Existing-only variant used by shutdown. Reloading after a 401 is allowed, spawning is not.
    func withExistingEndpoint<Result: Sendable>(
        operation: @Sendable (DaemonEndpoint) async throws -> Result,
    ) async throws -> Result? {
        guard let initial = try await lifecycle.existingEndpoint() else { return nil }
        do {
            return try await operation(initial.endpoint.naming(clientName))
        } catch let error as TrailClientError where error.code == .unauthenticated {
            guard let refreshed = try await lifecycle.existingEndpoint() else { return nil }
            return try await operation(refreshed.endpoint.naming(clientName))
        }
    }

    func validateOperationIdentity(deviceID: String) throws {
        guard !deviceID.isEmpty else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The device ID must not be empty.",
                details: [.init(key: "field", value: "deviceId")],
            )
        }
        guard !clientInstanceID.isEmpty else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The client instance ID must not be empty.",
                details: [.init(key: "field", value: "clientInstanceId")],
            )
        }
    }

    func validateCompletion(
        _ completion: InputCompletionPolicy,
        for action: InputAction,
    ) throws {
        guard completion.mode != .dispatch else { return }
        switch action {
        case let .element(action):
            let application: ApplicationTarget = switch action {
            case let .tap(value, _), let .doubleTap(value, _),
                 let .longPress(value, _, _), let .type(value, _, _), let .fill(value, _, _),
                 let .multiTouch(value, _, _):
                value
            }
            if case let .identifier(actionApplicationID) = application,
               let requested = completion.applicationID,
               requested != actionApplicationID
            {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Input and synchronization application identifiers must agree.",
                )
            }
        case .physical:
            guard !completion.signal.includesSemantic || completion.applicationID != nil else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Synchronized physical input requires an application identifier.",
                )
            }
        }
    }

    func runningDaemon(from state: LoadedDaemonState) -> RunningDaemon {
        RunningDaemon(
            daemonBootID: state.registry.daemonBootID,
            processID: state.registry.pid,
            baseURL: state.registry.baseURL,
            protocolVersion: state.registry.protocolVersion,
            productVersion: state.registry.productVersion,
            executable: state.registry.executable
        )
    }
}

/// Device use and the Wi-Fi and ADB helpers: the remaining shared operations.
public extension TrailClient {
    /// Asks the daemon to use a connected physical device and keep using it, reconnecting it when
    /// the cable or network drops. Returns once the use is `inUse` or `failed` (`usage.state`); at
    /// the daemon's deadline it fails `device_not_ready` (`reason=use_pending`) and the request
    /// stays. A virtual device is refused (`invalid_argument`); another Trail's device fails
    /// `device_in_use`.
    func useDevice(deviceID: String) async throws -> DeviceUseReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredWire { wire in
            try await wire.useDevice(deviceID: deviceID)
        }
    }

    /// Stops using a device: the Session the daemon holds ends, and every other lease on it ends
    /// with `device_not_ready` (`reason=use_stopped`). `released` is false when no request stood.
    /// Accepts a physical device that is not connected.
    func releaseDevice(deviceID: String) async throws -> DeviceUseReleaseReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredWire { wire in
            try await wire.releaseDevice(deviceID: deviceID)
        }
    }

    /// "Use over Wi‑Fi": for a device on a USB cable, turns wireless debugging on through the cable
    /// and waits for its network route. The setting stays on. Failures carry a `diagnostic` detail
    /// (`wireless_needs_cable`, `wireless_enable_failed`, `wireless_route_timeout`,
    /// `adb_local_network_denied`).
    func useDeviceOverWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredWire { wire in
            try await wire.useDeviceOverWifi(deviceID: deviceID)
        }
    }

    /// Restarts the adb server the Android devices connect through. Every program
    /// that talks to that server (Android Studio, React Native, Flutter, a terminal) loses its
    /// connection for about a second and reconnects by itself, so callers ask the person first.
    /// Fails `capability_unavailable` without an Android SDK and `host_transport_unavailable`
    /// (retryable) when the server did not come back.
    func restartADBServer() async throws {
        try await withEnsuredWire { wire in
            try await wire.restartADBServer()
        }
    }
}

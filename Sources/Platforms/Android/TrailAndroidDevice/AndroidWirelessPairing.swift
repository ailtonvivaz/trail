import Foundation
import TrailHost
import TrailAndroidADB
import TrailRuntime
import TrailInstallation

/// Pairing and connecting physical Android devices over Wi‑Fi, through the adb server's own
/// socket (`host:pair:`, `host:connect:`, `host:mdns:services`): no `adb` process, and the pairing
/// secret travels on a local socket, never in `argv`.
///
/// Three things live here, all host-level (no Session):
/// - **Use over Wi‑Fi** for a device already on a cable: turn wireless debugging on over the cable
///   (`settings put global adb_wifi_enabled 1`); the device announces `_adb-tls-connect` and the
///   adb server's own mDNS auto-connect connects it. Trail waits for the device's `network` route in
///   the presence, which is pushed.
/// - **Pairing without a cable**: one attempt per request, a small state machine (QR scanned or
///   code typed → pair → wait for the route). The secret exists only in the running task: never in
///   the attempts the topic shows, never in a log line, never in an error.
/// - **Reconnect**: the adb server's mDNS auto-connect, plus one `host:connect` to the last
///   `IP:port` of a device whose wireless route disappeared. Nothing scans the network.
///
/// Waiting for the phone to read the QR (or to open its pairing screen) reads `host:mdns:services`
/// on a short interval for as long as the attempt waits and no longer: the adb server has no
/// mDNS push service (W0), and this wait is an operation's own deadline, not an observation.
/// Whether the adb server can reach the local network, as far as Trail has seen.
public enum AndroidLocalNetworkEvidence: Sendable, Equatable {
    /// A network route is alive in the presence.
    case reachable
    /// adb refused a connect or pair with `No route to host`, at this time.
    case denied(Date)
    /// Nothing seen either way.
    case none
}

public actor AndroidWirelessPairing {
    public struct Timing: Sendable {
        /// How long a QR, or a code without an address, waits for the device's pairing service.
        public let scanNanoseconds: UInt64
        /// How long `pair` has once the service is known.
        public let pairNanoseconds: UInt64
        /// How long after pairing or `connect` the device's wireless route may take to appear.
        public let routeNanoseconds: UInt64
        /// How long "Use over Wi‑Fi" waits for the route after turning wireless debugging on.
        public let wirelessRouteNanoseconds: UInt64
        /// Between turning wireless debugging off and on again, for a device that had it on.
        public let toggleNanoseconds: UInt64
        /// How long a finished attempt stays listed.
        public let terminalRetentionNanoseconds: UInt64
        /// The `host:mdns:services` interval while an attempt waits for a pairing service.
        public let mdnsPollNanoseconds: UInt64
        /// How long a phone must stay announced to the daemon's own browse, with no network route and
        /// absent from adb's mDNS, before that counts as adb lacking Local Network access.
        public let mismatchGraceNanoseconds: UInt64
        /// How long a phone seen on the cable without a Wi‑Fi route waits before Trail turns its
        /// Wi‑Fi on: the presence may list the USB route before it identifies the network one, and
        /// switching a phone already on Wi‑Fi would drop that route.
        public let autoWirelessSettleNanoseconds: UInt64

        public init(
            scanNanoseconds: UInt64,
            pairNanoseconds: UInt64,
            routeNanoseconds: UInt64,
            wirelessRouteNanoseconds: UInt64,
            toggleNanoseconds: UInt64,
            terminalRetentionNanoseconds: UInt64,
            mdnsPollNanoseconds: UInt64,
            mismatchGraceNanoseconds: UInt64 = 5_000_000_000,
            autoWirelessSettleNanoseconds: UInt64 = 2_000_000_000
        ) {
            self.autoWirelessSettleNanoseconds = autoWirelessSettleNanoseconds
            self.scanNanoseconds = scanNanoseconds
            self.pairNanoseconds = pairNanoseconds
            self.routeNanoseconds = routeNanoseconds
            self.wirelessRouteNanoseconds = wirelessRouteNanoseconds
            self.toggleNanoseconds = toggleNanoseconds
            self.terminalRetentionNanoseconds = terminalRetentionNanoseconds
            self.mdnsPollNanoseconds = mdnsPollNanoseconds
            self.mismatchGraceNanoseconds = mismatchGraceNanoseconds
        }

        public static let standard = Timing(
            scanNanoseconds: 120_000_000_000,
            pairNanoseconds: 30_000_000_000,
            routeNanoseconds: 10_000_000_000,
            wirelessRouteNanoseconds: 15_000_000_000,
            toggleNanoseconds: 1_000_000_000,
            terminalRetentionNanoseconds: 60_000_000_000,
            mdnsPollNanoseconds: 500_000_000
        )
    }

    /// Attempts that may be waiting at once; a client that loops cannot pile up polling tasks.
    static let maximumActiveAttempts = 8

    private static let logger = TrailLogger(.android, "device.wireless")

    /// The adb server, for the Doctor's `adb_mdns` check as well.
    nonisolated let adb: any ADBPairingControlling
    private let presence: AndroidPhysicalDevicePresence
    private let shell: any AndroidDeviceShellRunning
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let newID: @Sendable () -> String
    private let newQRCredentials: @Sendable () -> (name: String, password: String)
    private let serviceBrowser: any AndroidWirelessServiceBrowsing

    private struct Attempt {
        var pairing: PhysicalDevicePairing
        /// Present only while the state is `waitingForScan`.
        var qrPayload: String?
        /// The instance name the device will publish after reading the QR; public by itself (the
        /// password is the secret), kept to tell this attempt's service from another's.
        var qrName: String?
        var task: Task<Void, Never>?
    }

    private enum Plan: Sendable {
        case qr(name: String, secret: ADBPairingSecret)
        case code(secret: ADBPairingSecret, address: ADBHostAddress?)
    }

    /// An attempt's end, other than success: the state it lands in and what to tell the user.
    private struct Failure: Error {
        let state: PhysicalDevicePairingState
        let diagnostic: SafeDiagnostic
    }

    private var attempts: [String: Attempt] = [:]
    private var subscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var stopped = false

    /// The last `IP:port` each device was connected at, from the route the presence showed.
    private var knownAddresses: [String: ADBHostAddress] = [:]
    private var previouslyNetworked: Set<String> = []
    /// The USB plugs (serial + adb transport id, new on every plug) whose Wi‑Fi was already turned
    /// on by `enableWirelessOnce`: once per plug, never once per presence update.
    private var autoWirelessPlugs: Set<String> = []
    /// Off by default (daemon setting `turnOnWirelessWhenPlugged`); shared with the iOS adapter.
    private let wirelessOnPlug: WirelessOnPlugPolicy
    /// The Bonjour browse asks for Local Network: it starts only after the user's Wi-Fi gesture.
    private let localNetwork: LocalNetworkIntent
    /// The last presence seen, to apply the setting to the phones already on the cable when it turns on.
    private var lastSnapshot: AndroidPhysicalPresenceSnapshot?
    private var policyWatch: Task<Void, Never>?
    private var ownershipWatch: Task<Void, Never>?
    private var reconnects: [String: Task<Void, Never>] = [:]
    private var watch: Task<Void, Never>?
    /// When adb last answered `No route to host` to a connect or pair Trail asked for; cleared when
    /// a network route is seen alive. The Doctor's `adb_local_network` reads it: no network probe.
    private(set) var localNetworkDeniedAt: Date? {
        didSet {
            if (oldValue == nil) != (localNetworkDeniedAt == nil) { notify() }
        }
    }

    /// Evidence from the daemon's own browse (`startReconnectWatch`): phones it sees announced that
    /// adb's mDNS does not show and that have no network route (`mdnsMismatch`). Distinct from
    /// `localNetworkDeniedAt` (an explicit refusal) so that the announcement going away clears only it.
    private var mismatchDeniedAt: Date? {
        didSet {
            if (oldValue == nil) != (mismatchDeniedAt == nil) { notify() }
        }
    }
    private var mismatchSerials: Set<String> = []
    private var announcedSerials: Set<String> = []
    private var mismatchChecks: [String: Task<Void, Never>] = [:]
    /// Serials whose Wi‑Fi Trail is turning on right now (`useWireless`, by hand or automatic), with
    /// how many calls are at it. Toggling wireless debugging announces the phone before adb connects
    /// to it, so the mismatch check waits: `useWireless` diagnoses its own outcome, and a phone still
    /// announced without a route once it ends is checked again.
    private var wirelessSwitches: [String: Int] = [:]
    private var browseWatch: Task<Void, Never>?

    package init(
        adb: any ADBPairingControlling,
        presence: AndroidPhysicalDevicePresence,
        shell: any AndroidDeviceShellRunning,
        timing: Timing = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        newID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
        newQRCredentials: @escaping @Sendable () -> (name: String, password: String) = AndroidWirelessPairing
            .randomQRCredentials,
        serviceBrowser: any AndroidWirelessServiceBrowsing = defaultADBServiceBrowser(),
        wirelessOnPlug: WirelessOnPlugPolicy = WirelessOnPlugPolicy(),
        localNetwork: LocalNetworkIntent = LocalNetworkIntent()
    ) {
        self.localNetwork = localNetwork
        self.wirelessOnPlug = wirelessOnPlug
        self.adb = adb
        self.presence = presence
        self.shell = shell
        self.timing = timing
        self.now = now
        self.newID = newID
        self.newQRCredentials = newQRCredentials
        self.serviceBrowser = serviceBrowser
    }

    /// `trail-<8 hex>` and 12 hex digits from the system's secure generator.
    public static func randomQRCredentials() -> (name: String, password: String) {
        var generator = SystemRandomNumberGenerator()
        func hex(_ count: Int) -> String {
            (0 ..< count).map { _ in String(Int.random(in: 0 ..< 16, using: &generator), radix: 16) }.joined()
        }
        return (name: "trail-\(hex(8))", password: hex(12))
    }

    /// The text a phone's "Pair device with QR code" camera reads.
    static func qrPayload(name: String, password: String) -> String {
        "WIFI:T:ADB;S:\(name);P:\(password);;"
    }

    // MARK: - Pairing attempts

    public func start(_ request: PhysicalDevicePairingRequest) throws -> PhysicalDevicePairingTicket {
        guard !stopped else {
            throw TrailError(code: .cancelled, message: "The adapter is shutting down.")
        }
        guard request.platform == .android else {
            throw TrailError(
                code: .invalidArgument,
                message: "This adapter pairs Android devices only.",
                details: [.init(key: "field", value: "platform")]
            )
        }
        guard attempts.values.filter({ !$0.pairing.state.isTerminal }).count < Self.maximumActiveAttempts else {
            throw TrailError(
                code: .claimConflict,
                message: "Too many pairing attempts are running; cancel one first.",
                retryable: true
            )
        }
        var address: ADBHostAddress?
        if let text = request.address {
            guard let parsed = ADBHostAddress(text) else { throw Self.invalidAddress() }
            address = parsed
        }

        let id = newID()
        let startedAt = now()
        let plan: Plan
        let state: PhysicalDevicePairingState
        var qrPayload: String?
        var qrName: String?
        switch request.method {
        case .qr:
            let credentials = newQRCredentials()
            guard let secret = ADBPairingSecret(credentials.password) else {
                throw TrailError(code: .internal, message: "The pairing credentials are not valid.")
            }
            plan = .qr(name: credentials.name, secret: secret)
            state = .waitingForScan
            qrName = credentials.name
            qrPayload = Self.qrPayload(name: credentials.name, password: credentials.password)
        case .code:
            guard let code = request.code,
                  let secret = code.withValue({ ADBPairingSecret($0) })
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A pairing code is letters and digits only.",
                    details: [.init(key: "field", value: "code")]
                )
            }
            plan = .code(secret: secret, address: address)
            state = address == nil ? .discovering : .pairing
        }
        let waitNanoseconds = state == .pairing ? timing.pairNanoseconds : timing.scanNanoseconds
        let pairing = PhysicalDevicePairing(
            id: id,
            platform: .android,
            method: request.method,
            state: state,
            startedAt: startedAt,
            expiresAt: startedAt.addingTimeInterval(TimeInterval(waitNanoseconds) / 1e9)
        )
        var attempt = Attempt(pairing: pairing, qrPayload: qrPayload, qrName: qrName)
        attempt.task = Task { [weak self] in await self?.run(id: id, plan: plan) }
        attempts[id] = attempt
        Self.logger.debug(
            "wireless pairing started",
            ["method": .public(request.method), "pairing": .id(id), "has_address": .public(address != nil)]
        )
        notify()
        return PhysicalDevicePairingTicket(pairing: pairing, qrPayload: qrPayload)
    }

    public func cancel(id: String) throws -> PhysicalDevicePairing {
        guard let attempt = attempts[id] else {
            throw TrailError(
                code: .invalidArgument,
                message: "There is no such pairing attempt; it may have ended a while ago.",
                details: [.init(key: "field", value: "id")]
            )
        }
        if !attempt.pairing.state.isTerminal {
            attempt.task?.cancel()
            transition(id, to: .cancelled, diagnostic: PhysicalDevicePairingDiagnostic.pairingCancelled.diagnostic(
                message: "The pairing was cancelled."
            ))
        }
        return attempts[id]?.pairing ?? attempt.pairing
    }

    public func ticket(id: String) -> PhysicalDevicePairingTicket? {
        attempts[id].map { PhysicalDevicePairingTicket(pairing: $0.pairing, qrPayload: $0.qrPayload) }
    }

    public func pairings() -> [PhysicalDevicePairing] {
        attempts.values.map(\.pairing).sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
    }

    /// A signal now (so a reader subscribes before it reads) and after every change.
    public func changes() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield()
        subscribers[id] = continuation
        continuation.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    private func notify() {
        for continuation in subscribers.values { continuation.yield() }
    }

    private func transition(
        _ id: String,
        to state: PhysicalDevicePairingState,
        deviceID: DeviceID? = nil,
        diagnostic: SafeDiagnostic? = nil
    ) {
        guard var attempt = attempts[id], !attempt.pairing.state.isTerminal else { return }
        let old = attempt.pairing
        attempt.pairing = PhysicalDevicePairing(
            id: old.id,
            platform: old.platform,
            method: old.method,
            state: state,
            deviceID: deviceID ?? old.deviceID,
            diagnostic: diagnostic,
            startedAt: old.startedAt,
            expiresAt: old.expiresAt
        )
        if state != .waitingForScan { attempt.qrPayload = nil }
        attempts[id] = attempt
        var fields: TrailLogFields = ["pairing": .id(id), "state": .public(state)]
        if let code = diagnostic.flatMap({ PhysicalDevicePairingDiagnostic(rawValue: $0.code) }) {
            fields.append("diagnostic", .public(code))
        }
        Self.logger.debug("wireless pairing state", fields)
        if state.isTerminal { scheduleRemoval(of: id) }
        notify()
    }

    private func scheduleRemoval(of id: String) {
        let retention = timing.terminalRetentionNanoseconds
        Task { [weak self] in
            guard await Self.sleep(retention) else { return }
            await self?.remove(id)
        }
    }

    private func remove(_ id: String) {
        guard attempts[id]?.pairing.state.isTerminal == true else { return }
        attempts[id] = nil
        notify()
    }

    // MARK: - One attempt

    private func run(id: String, plan: Plan) async {
        do {
            try await execute(id: id, plan: plan)
        } catch is CancellationError {
            // `cancel(id:)` ends the attempt first; a shutdown cancels what is left.
            transition(id, to: .cancelled, diagnostic: PhysicalDevicePairingDiagnostic.pairingCancelled.diagnostic(
                message: "The pairing was cancelled."
            ))
        } catch let failure as Failure {
            transition(id, to: failure.state, diagnostic: failure.diagnostic)
        } catch {
            Self.logger.debug(
                "wireless pairing ended with an unexpected error",
                ["pairing": .id(id), "error.type": .type(of: error), "error": .error(error)]
            )
            transition(id, to: .failed, diagnostic: PhysicalDevicePairingDiagnostic.connectFailed.diagnostic(
                message: "The pairing could not be completed."
            ))
        }
    }

    private func execute(id: String, plan: Plan) async throws {
        let address: ADBHostAddress
        let secret: ADBPairingSecret
        switch plan {
        case let .qr(name, qrSecret):
            try await requireMDNS()
            address = try await awaitPairingService(
                waitingFor: .qr(name: name)
            ).address
            secret = qrSecret
        case let .code(codeSecret, known):
            if let known {
                address = known
            } else {
                try await requireMDNS()
                address = try await awaitPairingService(waitingFor: .anyDevice).address
            }
            secret = codeSecret
        }
        await presence.start()
        transition(id, to: .pairing)
        let outcome = try await pair(address: address, secret: secret)
        let named: String?
        switch outcome {
        case let .paired(_, serialNumber): named = serialNumber
        case let .rejected(reason):
            let failure = Self.rejection(reason: reason)
            if failure.diagnostic.code == PhysicalDevicePairingDiagnostic.localNetworkDenied.rawValue {
                localNetworkDeniedAt = now()
            }
            throw failure
        }
        guard let serialNumber = named, let deviceID = try? DeviceID(
            namespace: .androidDevice,
            nativeIdentifier: serialNumber
        ) else {
            // Paired, but the answer did not name the device: nothing to wait a route for.
            Self.logger.debug("wireless pairing answer did not name the device", ["pairing": .id(id)])
            transition(id, to: .pairedNotConnected, diagnostic: Self.addressNeeded())
            return
        }
        transition(id, to: .paired, deviceID: deviceID)
        transition(id, to: .connecting, deviceID: deviceID)
        await connectPairedDevice(serialNumber: serialNumber)
        let routed = await awaitRoute(timeoutNanoseconds: timing.routeNanoseconds) {
            Self.networkRoute(of: serialNumber, in: $0)
        }
        if let routed {
            transition(id, to: .connected, deviceID: routed)
        } else {
            transition(id, to: .pairedNotConnected, deviceID: deviceID, diagnostic: Self.addressNeeded())
        }
    }

    private func requireMDNS() async throws {
        let running: Bool
        do {
            running = try await adb.isMDNSRunning()
        } catch let error as ADBServerError {
            throw Self.failure(for: error, fallback: .adbMDNSUnavailable, stage: "mdns check")
        }
        guard running else {
            throw Failure(
                state: .failed,
                diagnostic: PhysicalDevicePairingDiagnostic.adbMDNSUnavailable.diagnostic(
                    message: "The adb server's mDNS is off, so the phone's pairing service cannot be found. "
                        + "Pair with the code and the address the phone shows."
                )
            )
        }
    }

    private enum ServiceWait {
        case qr(name: String)
        case anyDevice
    }

    /// Reads `host:mdns:services` on an interval until the awaited pairing service shows up, the
    /// attempt is cancelled or `scanNanoseconds` pass.
    private func awaitPairingService(waitingFor wait: ServiceWait) async throws -> ADBMDNSService {
        let deadline = ContinuousClock.now.advanced(by: .nanoseconds(Int64(timing.scanNanoseconds)))
        while true {
            try Task.checkCancellation()
            do {
                let services = try await adb.mdnsServices()
                switch wait {
                case let .qr(name):
                    if let found = services.first(where: { $0.isPairing && $0.instance == name }) { return found }
                case .anyDevice:
                    let ownQRNames = Set(attempts.values.compactMap(\.qrName))
                    let candidates = services.filter { $0.isPairing && !ownQRNames.contains($0.instance) }
                    if candidates.count > 1 {
                        throw Failure(
                            state: .failed,
                            diagnostic: PhysicalDevicePairingDiagnostic.pairingServiceAmbiguous.diagnostic(
                                message: "More than one device offers pairing. Give the address its pairing "
                                    + "screen shows.",
                                fields: [.init(key: "services", value: String(candidates.count))]
                            )
                        )
                    }
                    if let only = candidates.first { return only }
                }
            } catch let error as ADBServerError {
                // A server that went away ends the wait; a slow answer only costs one interval.
                if case .serverUnavailable = error {
                    throw Self.failure(for: error, fallback: .adbServerUnavailable, stage: "mdns services")
                }
                Self.logger.debug(
                    "wireless pairing could not list mDNS services",
                    ["error.type": .type(of: error), "error": .error(error)]
                )
            }
            guard ContinuousClock.now < deadline else {
                switch wait {
                case .qr:
                    throw Failure(
                        state: .expired,
                        diagnostic: PhysicalDevicePairingDiagnostic.pairingExpired.diagnostic(
                            message: "The QR code was not scanned in time."
                        )
                    )
                case .anyDevice:
                    throw Failure(
                        state: .failed,
                        diagnostic: PhysicalDevicePairingDiagnostic.pairingServiceNotFound.diagnostic(
                            message: "No device is offering pairing on this network. Open the pairing code "
                                + "screen on the phone, or give its address."
                        )
                    )
                }
            }
            guard await Self.sleep(timing.mdnsPollNanoseconds) else { throw CancellationError() }
        }
    }

    private func pair(address: ADBHostAddress, secret: ADBPairingSecret) async throws -> ADBPairOutcome {
        let started = ContinuousClock.now
        do {
            let outcome = try await adb.pair(address: address, secret: secret)
            let paired: Bool
            if case .paired = outcome { paired = true } else { paired = false }
            let elapsed = ContinuousClock.now - started
            Self.logger.debug(
                "wireless pair answered",
                ["address": .private(address.description), "paired": .public(paired), "duration": .public(elapsed)]
            )
            return outcome
        } catch let error as ADBServerError {
            Self.logger.debug(
                "wireless pair failed",
                [
                    "address": .private(address.description),
                    "error.type": .type(of: error),
                    "error": .error(error),
                ]
            )
            throw Self.failure(for: error, fallback: .pairingRejected, stage: "pair")
        }
    }

    /// A device that announces `_adb-tls-connect` is connected right away instead of waiting for the
    /// server's own auto-connect; failing to is not an error (the route wait decides).
    private func connectPairedDevice(serialNumber: String) async {
        do {
            let services = try await adb.mdnsServices()
            guard let service = services.first(where: {
                $0.isConnect && ADBMDNSInstanceName.serialNumber(of: $0.instance) == serialNumber
            }) else { return }
            let outcome = try await adb.connect(address: service.address)
            recordLocalNetworkDenial(outcome)
            Self.logger.debug(
                "wireless connect after pairing",
                ["address": .private(service.address.description), "outcome": .public(Self.describe(outcome))]
            )
        } catch {
            Self.logger.debug(
                "wireless connect after pairing was not possible",
                ["device": .id(serialNumber), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    // MARK: - Connect, disconnect

    /// `host:connect` to the address the device's wireless debugging screen shows. Returns the
    /// device once its route shows up in the presence, nil when it connected but has not identified
    /// itself within `routeNanoseconds`.
    public func connect(address text: String) async throws -> DeviceID? {
        guard let address = ADBHostAddress(text) else { throw Self.invalidAddress() }
        await presence.start()
        let outcome: ADBConnectOutcome
        do {
            outcome = try await adb.connect(address: address)
        } catch let error as ADBServerError {
            Self.logger.debug(
                "wireless connect failed",
                ["address": .private(address.description), "error.type": .type(of: error), "error": .error(error)]
            )
            throw Self.connectError(for: error)
        }
        switch outcome {
        case .connected:
            let adbSerial = address.description
            return await awaitRoute(timeoutNanoseconds: timing.routeNanoseconds) { snapshot in
                snapshot.devices.first { device in
                    device.routes.contains { $0.adbSerial == adbSerial && $0.state == .device }
                }?.deviceID
            }
        case let .failed(reason):
            Self.logger.debug(
                "wireless connect refused",
                ["address": .private(address.description), "reason": .private(reason)]
            )
            recordLocalNetworkDenial(outcome)
            throw Self.connectError(for: outcome)
        }
    }

    /// Removes the wireless route; the device stays paired. A route that is not there is not an error.
    public func disconnect(address text: String) async throws {
        guard let address = ADBHostAddress(text) else { throw Self.invalidAddress() }
        // The user asked for this route to go: the reconnect watch must not bring it back.
        knownAddresses = knownAddresses.filter { $0.value != address }
        do {
            let outcome = try await adb.disconnect(address: address)
            if case let .notConnected(reason) = outcome {
                Self.logger.debug(
                    "wireless disconnect: nothing was connected",
                    ["address": .private(address.description), "reason": .private(reason)]
                )
            }
        } catch let error as ADBServerError {
            Self.logger.debug(
                "wireless disconnect failed",
                ["address": .private(address.description), "error.type": .type(of: error), "error": .error(error)]
            )
            throw Self.connectError(for: error)
        }
    }

    /// Removes every wireless route of the device (the adb server's mDNS routes included); the device
    /// stays paired and the reconnect watch does not bring the route back. A device without a
    /// wireless route is not an error, and a route that outlives the disconnect is only logged.
    public func disconnectWireless(for deviceID: DeviceID) async throws {
        await presence.start()
        let snapshot = await presence.current()
        guard let observation = snapshot.devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let serialNumber = observation.serialNumber
        let networkRoutes = observation.routes.filter { $0.transport == .network }
        // The user asked for the routes to go: the reconnect watch must not bring them back.
        knownAddresses[serialNumber] = nil
        guard !networkRoutes.isEmpty else {
            Self.logger.debug("wireless disconnect: the device has no wireless route", ["device": .id(deviceID.rawValue)])
            return
        }
        for route in networkRoutes {
            // The route's own adb serial: `ip:port` for a manual connect, the mDNS service name for
            // adb's auto-connect. adb names an auto-connected transport by the service, so its
            // `ip:port` answers `no such device` (moto g54, adb 37.0.1).
            let target = route.adbSerial
            do {
                let outcome = try await adb.disconnect(target: target)
                if case let .notConnected(reason) = outcome {
                    Self.logger.debug(
                        "wireless disconnect: nothing was connected",
                        ["address": .private(target), "reason": .private(reason)]
                    )
                }
            } catch let error as ADBServerError {
                Self.logger.debug(
                    "wireless disconnect failed",
                    ["address": .private(target), "error.type": .type(of: error), "error": .error(error)]
                )
                throw Self.connectError(for: error)
            }
        }
        // The presence is pushed: wait for the device to lose its network route.
        let gone = await awaitRoute(timeoutNanoseconds: timing.routeNanoseconds) { snapshot in
            Self.networkRoute(of: serialNumber, in: snapshot) == nil ? deviceID : nil
        }
        if gone == nil {
            Self.logger.debug(
                "wireless route still present after disconnect",
                ["device": .id(deviceID.rawValue)]
            )
        }
    }

    // MARK: - Use over Wi‑Fi

    /// Turns wireless debugging on through the cable the device is on and waits for its `network`
    /// route. A device that already has one returns at once. The setting stays on afterwards: the
    /// user asked for the device over Wi‑Fi.
    public func useWireless(for deviceID: DeviceID) async throws {
        await presence.start()
        let snapshot = await presence.current()
        guard let observation = snapshot.devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let serialNumber = observation.serialNumber
        if Self.networkRoute(of: serialNumber, in: snapshot) != nil { return }
        guard let usb = observation.routes.first(where: { $0.transport == .usb && $0.state == .device }) else {
            throw Self.failure(
                .deviceNotReady,
                .wirelessNeedsCable,
                "Use over Wi‑Fi starts from a USB cable: plug the phone in, or pair it with a QR code or a code."
            )
        }

        wirelessSwitches[serialNumber, default: 0] += 1
        defer { endWirelessSwitch(serialNumber) }
        try await enableWirelessDebugging(adbSerial: usb.adbSerial, device: deviceID)

        if await awaitRoute(
            timeoutNanoseconds: timing.wirelessRouteNanoseconds,
            { Self.networkRoute(of: serialNumber, in: $0) }
        ) != nil { return }

        // adb's auto-connect did not answer in time: if the phone announces itself, connect to it.
        if let service = await announcedConnectService(serialNumber: serialNumber) {
            let outcome: ADBConnectOutcome
            do {
                outcome = try await adb.connect(address: service.address)
            } catch let error as ADBServerError {
                throw Self.connectError(for: error)
            }
            if case .failed = outcome {
                recordLocalNetworkDenial(outcome)
                throw Self.connectError(for: outcome)
            }
            if await awaitRoute(
                timeoutNanoseconds: timing.routeNanoseconds,
                { Self.networkRoute(of: serialNumber, in: $0) }
            ) != nil { return }
        }
        // The phone announces itself (the daemon's own browse sees it) but adb's mDNS does not, or adb
        // was already refused: the adb server lacks Local Network access. Say so, not "same network".
        if case .denied = await localNetworkEvidence() {
            throw Self.failure(.deviceNotReady, .localNetworkDenied, Self.localNetworkMessage)
        }
        if announcedSerials.contains(serialNumber) {
            Self.logger.debug(
                "wireless route timed out: phone announced to the daemon but invisible to adb",
                ["device": .id(serialNumber), "origin": .public("wirelessSwitch")]
            )
            mismatchSerials.insert(serialNumber)
            mismatchDeniedAt = now()
            throw Self.failure(.deviceNotReady, .localNetworkDenied, Self.localNetworkMessage)
        }
        throw Self.failure(
            .deviceNotReady,
            .wirelessRouteTimeout,
            "Wireless debugging is on, but the device did not show up over Wi‑Fi. The phone and \(TrailHostWording.thisHost) "
                + "must be on the same network, and Trail needs Local Network access.",
            retryable: true
        )
    }

    private func endWirelessSwitch(_ serial: String) {
        let remaining = (wirelessSwitches[serial] ?? 1) - 1
        wirelessSwitches[serial] = remaining > 0 ? remaining : nil
        if remaining <= 0, announcedSerials.contains(serial) { scheduleMismatchCheck(serial) }
    }

    private func enableWirelessDebugging(adbSerial: String, device: DeviceID) async throws {
        let key = "adb_wifi_enabled"
        let current = try await shellOutput(adbSerial, "settings get global \(key)", device: device)
        if current == "1" {
            // Already on without a route (its port or network changed): off and on makes adbd
            // announce itself again.
            _ = try await shellOutput(adbSerial, "settings put global \(key) 0", device: device)
            guard await Self.sleep(timing.toggleNanoseconds) else { throw CancellationError() }
        }
        _ = try await shellOutput(adbSerial, "settings put global \(key) 1", device: device)
        let after = try await shellOutput(adbSerial, "settings get global \(key)", device: device)
        guard after == "1" else {
            Self.logger.debug(
                "wireless debugging setting was not taken",
                ["device": .id(device.rawValue), "value": .private(after)]
            )
            throw Self.failure(
                .deviceNotReady,
                .wirelessEnableFailed,
                "The phone did not turn wireless debugging on from the cable. Turn it on in Developer options."
            )
        }
        // The setting is left on (see `useWireless`): the Trail changed a device setting that outlives
        // the Session, so the previous value is on record for whoever investigates a phone that
        // keeps wireless debugging on.
        Self.logger.debug(
            "wireless debugging turned on by Trail through the cable; it stays on",
            ["device": .id(device.rawValue), "setting": .private(key), "previous": .private(current)]
        )
    }

    private func shellOutput(_ adbSerial: String, _ command: String, device: DeviceID) async throws -> String {
        do {
            return try await shell.run(
                adbSerial: adbSerial,
                command: command,
                timeoutNanoseconds: ADBServerClient.defaultTimeoutNanoseconds
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch let error as ADBServerError {
            Self.logger.debug(
                "wireless debugging shell failed",
                ["device": .id(device.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
            throw Self.failure(
                .deviceNotReady,
                .wirelessEnableFailed,
                "The phone did not answer over the cable. Check that it is unlocked and still trusts \(TrailHostWording.thisHost)."
            )
        }
    }

    private func announcedConnectService(serialNumber: String) async -> ADBMDNSService? {
        do {
            return try await adb.mdnsServices().first {
                $0.isConnect && ADBMDNSInstanceName.serialNumber(of: $0.instance) == serialNumber
            }
        } catch {
            Self.logger.debug(
                "wireless mDNS services could not be read",
                ["device": .id(serialNumber), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }

    // MARK: - Reconnect

    /// Watches the presence (which starts it): a device whose wireless route was at an `IP:port` and
    /// disappears gets one `host:connect` to that address. A device found through mDNS is left to the
    /// adb server's own auto-connect. Idempotent.
    public func startReconnectWatch() {
        guard watch == nil, !stopped else { return }
        watch = Task { [weak self] in
            guard let self else { return }
            await presence.start()
            for await snapshot in await presence.updates() { await observe(snapshot) }
        }
        startBrowseWatch()
        startPolicyWatch()
        startOwnershipWatch()
    }

    /// Turning the setting on applies it once to the phones on the cable now, as if just plugged.
    private func startPolicyWatch() {
        guard policyWatch == nil, !stopped else { return }
        let changes = wirelessOnPlug.changes()
        policyWatch = Task { [weak self] in
            for await enabled in changes {
                guard let self else { return }
                if enabled { await applyWirelessToPluggedPhones() }
            }
        }
    }

    /// A device that became owned (the user clicked Use while it was plugged) gets its plug applied
    /// once: unowned plugs were never marked handled. Handled plugs stay handled.
    private func startOwnershipWatch() {
        guard ownershipWatch == nil, !stopped else { return }
        let changes = wirelessOnPlug.ownershipChanges()
        ownershipWatch = Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                await applyWirelessToOwnedPhones()
            }
        }
    }

    private func applyWirelessToOwnedPhones() {
        guard wirelessOnPlug.isEnabled, let lastSnapshot else { return }
        enableWirelessOnce(in: lastSnapshot, networked: previouslyNetworked)
    }

    private func applyWirelessToPluggedPhones() {
        autoWirelessPlugs.removeAll()
        guard let lastSnapshot else {
            Self.logger.debug("Wi-Fi on plug turned on before any presence was seen; the next plug applies")
            return
        }
        enableWirelessOnce(in: lastSnapshot, networked: previouslyNetworked)
    }

    // MARK: - mDNS mismatch (adb server without Local Network)

    /// Browses `_adb-tls-connect._tcp` from the daemon. Nothing runs while nothing is announced: each
    /// announced serial gets one check after the grace period (a sleep, not a poll), and a serial
    /// is checked again only when announcements change or its network route is lost.
    private func startBrowseWatch() {
        guard browseWatch == nil, !stopped else { return }
        let browser = serviceBrowser
        let localNetwork = localNetwork
        browseWatch = Task { [weak self] in
            // No browse (no macOS prompt) until the user asked for Wi-Fi.
            guard await localNetwork.waitUntilGranted() != nil else { return }
            for await names in browser.announcements() {
                guard let self else { return }
                await announcementsChanged(names)
            }
            Self.logger.debug("adb service browse ended")
            await self?.announcementsChanged([])
        }
    }

    private func announcementsChanged(_ names: Set<String>) {
        let serials = Set(names.compactMap { ADBMDNSInstanceName.serialNumber(of: $0) })
        announcedSerials = serials
        for gone in mismatchSerials.subtracting(serials) { mismatchSerials.remove(gone) }
        for (serial, task) in mismatchChecks where !serials.contains(serial) {
            task.cancel()
            mismatchChecks[serial] = nil
        }
        if mismatchSerials.isEmpty { mismatchDeniedAt = nil }
        for serial in serials { scheduleMismatchCheck(serial) }
    }

    private func scheduleMismatchCheck(_ serial: String) {
        guard mismatchChecks[serial] == nil, !mismatchSerials.contains(serial), !stopped else { return }
        let grace = timing.mismatchGraceNanoseconds
        mismatchChecks[serial] = Task { [weak self] in
            guard await Self.sleep(grace) else { return }
            await self?.completeMismatchCheck(serial)
        }
    }

    private func completeMismatchCheck(_ serial: String) async {
        mismatchChecks[serial] = nil
        guard announcedSerials.contains(serial), wirelessSwitches[serial] == nil else { return }
        let snapshot = await presence.current()
        guard Self.networkRoute(of: serial, in: snapshot) == nil else { return }
        do {
            let services = try await adb.mdnsServices()
            if services.contains(where: { $0.isConnect && ADBMDNSInstanceName.serialNumber(of: $0.instance) == serial }) {
                return
            }
        } catch {
            // Not proof of anything: an adb that does not answer is a different diagnostic.
            Self.logger.debug(
                "mDNS mismatch check could not read adb's services",
                ["device": .id(serial), "error.type": .type(of: error), "error": .error(error)]
            )
            return
        }
        // The browse may have moved on while adb answered.
        guard announcedSerials.contains(serial), wirelessSwitches[serial] == nil,
              Self.networkRoute(of: serial, in: await presence.current()) == nil
        else { return }
        Self.logger.debug(
            "phone announced to the daemon but invisible to adb: adb lacks Local Network access",
            ["device": .id(serial), "origin": .public("mdnsMismatch")]
        )
        mismatchSerials.insert(serial)
        mismatchDeniedAt = now()
    }

    /// After Trail restarted the adb server: the old server's denial says nothing about the new one.
    /// Phones still announced are checked again after the grace, so a server that still cannot see
    /// them is denied again.
    public func resetLocalNetworkEvidence() {
        localNetworkDeniedAt = nil
        for task in mismatchChecks.values { task.cancel() }
        mismatchChecks = [:]
        mismatchSerials = []
        mismatchDeniedAt = nil
        for serial in announcedSerials { scheduleMismatchCheck(serial) }
    }

    /// Remembers a refusal that is macOS's Local Network gate (`No route to host`).
    private func recordLocalNetworkDenial(_ outcome: ADBConnectOutcome) {
        if outcome.isNoRouteToHost { localNetworkDeniedAt = now() }
    }

    /// What the Doctor knows about the adb server's Local Network access, from evidence alone: a
    /// live network route proves it works; the last `No route to host` says it does not; nothing
    /// otherwise.
    public func localNetworkEvidence() async -> AndroidLocalNetworkEvidence {
        let snapshot = await presence.current()
        let routed = snapshot.devices.contains { device in
            device.routes.contains { $0.transport == .network && $0.state == .device }
        }
        if routed { return .reachable }
        if let localNetworkDeniedAt { return .denied(localNetworkDeniedAt) }
        if let mismatchDeniedAt { return .denied(mismatchDeniedAt) }
        return .none
    }

    private func observe(_ snapshot: AndroidPhysicalPresenceSnapshot) {
        // An unreachable server lists no devices; that is not a route lost.
        guard snapshot.serverReachable else { return }
        var networked: Set<String> = []
        for device in snapshot.devices {
            guard let route = device.routes.first(where: { $0.transport == .network && $0.state == .device })
            else { continue }
            networked.insert(device.serialNumber)
            localNetworkDeniedAt = nil
            mismatchSerials.remove(device.serialNumber)
            if let address = ADBHostAddress(route.adbSerial) { knownAddresses[device.serialNumber] = address }
        }
        lastSnapshot = snapshot
        if wirelessOnPlug.isEnabled { enableWirelessOnce(in: snapshot, networked: networked) }
        let lost = previouslyNetworked.subtracting(networked)
        previouslyNetworked = networked
        if mismatchSerials.isEmpty { mismatchDeniedAt = nil }
        // A route that drops while the phone stays announced is checked again (the app that owned
        // adb's Local Network access may have quit).
        for serial in lost where announcedSerials.contains(serial) { scheduleMismatchCheck(serial) }
        for serial in lost where reconnects[serial] == nil {
            guard let address = knownAddresses[serial] else {
                Self.logger.debug(
                    "wireless route lost without a known address: left to adb's mDNS auto-connect",
                    ["device": .id(serial)]
                )
                continue
            }
            reconnects[serial] = Task { [weak self] in await self?.reconnect(serial: serial, address: address) }
        }
    }

    /// Once per USB plug of an authorized phone with no Wi‑Fi route: turns wireless debugging on
    /// through the cable (`useWireless`), so the phone stays reachable when the cable goes, with no
    /// QR code and no code to type. In the background: presence
    /// never waits for it; a failure is logged and waits for the next plug.
    private func enableWirelessOnce(in snapshot: AndroidPhysicalPresenceSnapshot, networked: Set<String>) {
        var plugs: Set<String> = []
        for device in snapshot.devices {
            guard let usb = device.routes.first(where: { $0.transport == .usb && $0.state == .device }) else {
                continue
            }
            let plug = "\(device.serialNumber)|\(usb.transportID ?? usb.adbSerial)"
            plugs.insert(plug)
            // A plug already on Wi-Fi needs nothing and counts as handled whoever uses the device:
            // the user turning wireless debugging off by hand with the cable in is kept.
            if networked.contains(device.serialNumber) {
                autoWirelessPlugs.insert(plug)
                continue
            }
            // A device this daemon does not use is not touched, nor is its plug marked handled: it
            // is applied once when the device comes into use here (`startOwnershipWatch`).
            guard wirelessOnPlug.mayChange(device.deviceID) else {
                Self.logger.debug("Wi-Fi on plug skipped: device not owned", ["device": .id(device.deviceID.rawValue)])
                continue
            }
            // The plug counts as handled even when the phone is already on Wi‑Fi: turning wireless
            // debugging off by hand with the cable in stays off until the next plug.
            guard autoWirelessPlugs.insert(plug).inserted, !networked.contains(device.serialNumber) else { continue }
            let deviceID = device.deviceID
            let settle = timing.autoWirelessSettleNanoseconds
            Task { [weak self] in
                guard await Self.sleep(settle), let self else { return }
                do {
                    // Returns at once when the Wi‑Fi route showed up meanwhile.
                    try await useWireless(for: deviceID)
                    Self.logger.info("physical device Wi‑Fi turned on through the cable", ["device": .id(deviceID.rawValue)])
                } catch {
                    Self.logger.debug(
                        "physical device Wi‑Fi could not be turned on through the cable",
                        ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
                    )
                }
            }
        }
        // Forget unplugged cables: the next plug of the same phone gets a new adb transport id anyway.
        autoWirelessPlugs.formIntersection(plugs)
    }

    private func reconnect(serial: String, address: ADBHostAddress) async {
        defer { reconnects[serial] = nil }
        do {
            let outcome = try await adb.connect(address: address)
            // The likeliest place to meet a missing Local Network grant: the doctor reads it.
            recordLocalNetworkDenial(outcome)
            Self.logger.debug(
                "wireless reconnect",
                [
                    "device": .id(serial),
                    "address": .private(address.description),
                    "outcome": .public(Self.describe(outcome)),
                ]
            )
        } catch {
            Self.logger.debug(
                "wireless reconnect failed",
                ["device": .id(serial), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    /// Ends every attempt and the reconnect watch. Nothing starts after it.
    public func shutdown() {
        stopped = true
        watch?.cancel()
        watch = nil
        browseWatch?.cancel()
        browseWatch = nil
        policyWatch?.cancel()
        policyWatch = nil
        ownershipWatch?.cancel()
        ownershipWatch = nil
        for task in mismatchChecks.values { task.cancel() }
        mismatchChecks.removeAll()
        for task in reconnects.values { task.cancel() }
        reconnects.removeAll()
        for attempt in attempts.values { attempt.task?.cancel() }
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    // MARK: - Presence

    private static func networkRoute(
        of serialNumber: String,
        in snapshot: AndroidPhysicalPresenceSnapshot
    ) -> DeviceID? {
        snapshot.devices.first {
            $0.serialNumber == serialNumber
                && $0.routes.contains { $0.transport == .network && $0.state == .device }
        }?.deviceID
    }

    /// The first device `matches` picks from a presence update, or nil after `timeoutNanoseconds`
    /// (or when the presence stops). The update stream starts with the current snapshot, so nothing
    /// between the caller's last look and this wait is missed.
    private func awaitRoute(
        timeoutNanoseconds: UInt64,
        _ matches: @escaping @Sendable (AndroidPhysicalPresenceSnapshot) -> DeviceID?
    ) async -> DeviceID? {
        let updates = await presence.updates()
        return await withTaskGroup(of: DeviceID?.self) { group in
            group.addTask {
                for await snapshot in updates {
                    if let deviceID = matches(snapshot) { return deviceID }
                }
                return nil
            }
            group.addTask {
                _ = await Self.sleep(timeoutNanoseconds)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// `false` when the sleep was cancelled.
    private static func sleep(_ nanoseconds: UInt64) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: nanoseconds)
            return true
        } catch {
            logger.debug("wireless wait ended early", ["error.type": .type(of: error)])
            return false
        }
    }

    // MARK: - Errors

    private static func describe(_ outcome: ADBConnectOutcome) -> StaticString {
        switch outcome {
        case .connected(alreadyConnected: true): "already_connected"
        case .connected(alreadyConnected: false): "connected"
        case .failed: "failed"
        }
    }

    private static func failure(
        _ code: TrailErrorCode,
        _ diagnostic: PhysicalDevicePairingDiagnostic,
        _ message: String,
        retryable: Bool = false
    ) -> TrailError {
        TrailError(
            code: code,
            message: message,
            retryable: retryable,
            details: [.init(key: "diagnostic", value: diagnostic.rawValue)]
        )
    }

    private static func invalidAddress() -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "An address is IPv4:port or [IPv6]:port, as the phone's wireless debugging screen shows it.",
            details: [
                .init(key: "field", value: "address"),
                .init(key: "diagnostic", value: PhysicalDevicePairingDiagnostic.invalidAddress.rawValue),
            ]
        )
    }

    static let localNetworkMessage =
        "macOS refused the connection (No route to host): the running adb server has no Local Network access, "
            + "because another program started it without that permission or because the app that started it quit "
            + "(relaunched or updated). Allow Local Network for Trail in System Settings, then run "
            + "`adb kill-server` and Trail starts it again (Trail never stops it itself; other tools use it too). "
            + "It also happens when the phone is not on this network."

    private static func connectError(for error: ADBServerError) -> TrailError {
        if case .serverUnavailable = error {
            return failure(
                .hostTransportUnavailable,
                .adbServerUnavailable,
                "The adb server is not running on port 5037."
            )
        }
        return failure(
            .deviceNotReady,
            .connectFailed,
            "The adb server did not complete the connection.",
            retryable: true
        )
    }

    private static func connectError(for outcome: ADBConnectOutcome) -> TrailError {
        if outcome.isNoRouteToHost {
            return failure(.deviceNotReady, .localNetworkDenied, localNetworkMessage)
        }
        return failure(
            .deviceNotReady,
            .connectFailed,
            "The device did not accept the connection. Check the address and that wireless debugging is on.",
            retryable: true
        )
    }

    private static func addressNeeded() -> SafeDiagnostic {
        PhysicalDevicePairingDiagnostic.connectionAddressNeeded.diagnostic(
            message: "The device is paired but did not announce itself. Give the IP address & port its "
                + "wireless debugging screen shows to connect it."
        )
    }

    private static func rejection(reason: String) -> Failure {
        logger.debug("wireless pairing rejected", ["reason": .private(reason)])
        if ADBConnectOutcome.failed(reason: reason).isNoRouteToHost {
            return Failure(
                state: .failed,
                diagnostic: PhysicalDevicePairingDiagnostic.localNetworkDenied.diagnostic(message: localNetworkMessage)
            )
        }
        return Failure(
            state: .failed,
            diagnostic: PhysicalDevicePairingDiagnostic.pairingRejected.diagnostic(
                message: "The phone refused the pairing: the code is wrong or has expired."
            )
        )
    }

    /// The `Failure` an adb error ends an attempt in. `fallback` names what it was doing.
    private static func failure(
        for error: ADBServerError,
        fallback: PhysicalDevicePairingDiagnostic,
        stage: String
    ) -> Failure {
        if case .serverUnavailable = error {
            return Failure(
                state: .failed,
                diagnostic: PhysicalDevicePairingDiagnostic.adbServerUnavailable.diagnostic(
                    message: "The adb server is not running on port 5037."
                )
            )
        }
        return Failure(
            state: .failed,
            diagnostic: fallback.diagnostic(
                message: "The adb server did not complete the step.",
                fields: [.init(key: "stage", value: stage)]
            )
        )
    }
}

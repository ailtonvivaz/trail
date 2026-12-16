import Foundation
import TrailLogging
import TrailRuntime
import TrailTools
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif

/// Accepts devices on the local network and relays what `NetworkSharingService` allows.
protocol NetworkSharingListening: Sendable {
    /// Listens on every local network address this Mac has, now and as they change. One that does not open is
    /// tried again later. Throws when there is an address and none opened, unless it `keepsTrying`.
    func start(port: Int, service: NetworkSharingService, keepsTrying: Bool) async throws
    func stop() async
    var boundAddresses: [String] { get async }
    /// This Mac has a local network address, bound or not.
    var hasLocalNetwork: Bool { get async }
    /// Closes the open relays that `shouldClose` picks, by device and server name.
    func closeRelays(where shouldClose: @escaping @Sendable (_ deviceID: String, _ host: String) -> Bool) async
}

struct NetworkSharingSnapshot: Equatable, Sendable {
    struct Device: Equatable, Sendable {
        let device: NetworkSharingDevice
        let inUse: Bool
        let addressChanged: Bool
    }

    enum Issue: Equatable, Sendable {
        case noLocalNetwork, portUnavailable
    }

    let enabled: Bool
    let port: Int
    let addresses: [String]
    /// Why devices cannot connect while sharing is on.
    let issue: Issue?
    let domains: [String]
    let devices: [Device]

    var listening: Bool { !addresses.isEmpty }
}

/// Lets physical devices on the same Wi-Fi reach the person's domains through this Mac's network and VPN.
///
/// Each device keeps, in its Wi-Fi settings, an automatic proxy address of its own (a PAC file this Mac
/// serves). The file sends only the domains here; everything else goes straight out, with or without Trail.
/// Encrypted traffic is relayed as it is: Trail never opens it.
///
/// The address is a secret: the proxy relays only for the IP that last fetched a file with a known one, and
/// only to the domains. A device gets its address from a page it opens with an invitation, which works once.
/// Devices fetch automatic proxy files over plain HTTP, so whoever can read the Wi-Fi's traffic could take a
/// device's place and reach the domains; what devices and servers say to each other stays encrypted.
actor NetworkSharingService {
    static let defaultPort = 7341
    /// Ports tried from the configured one when another process (a second Trail on this Mac) holds it.
    static let portAttempts = 20
    static let invitationLifetime: TimeInterval = 90
    /// An IP is taken for the same device this long after it last used the proxy. Wi-Fi leases move on.
    static let ipAddressLifetime: TimeInterval = 7 * 24 * 60 * 60
    /// A device that reads a QR code without the cookie of a previous one is known by its IP this long after
    /// it was last seen there. Later, the IP may be another device's.
    static let recognitionLifetime: TimeInterval = 24 * 60 * 60
    /// A device whose Wi-Fi settings never used its address leaves the list after this long.
    static let unusedDeviceLifetime: TimeInterval = 24 * 60 * 60

    private struct Invitation {
        let expiresAt: Date
        /// Set when a device opens it. The same device may open the page again (a reload).
        var usedBy: (ipAddress: String, deviceID: String)?
    }

    private static let logger = TrailLogger(.daemon, "network-sharing")

    private let store: NetworkSharingStore
    private let listener: any NetworkSharingListening
    private let initialPort: Int
    private let now: @Sendable () -> Date
    private let resolveName: @Sendable (_ ipAddress: String) async -> String?
    /// This Mac's name on the local network (`ada-mac.local`), which stays when its address changes.
    private let localHostName: @Sendable () -> String?
    private nonisolated let signal = ChangeSignal<Int>()
    private var cached: NetworkSharingSettings?
    private var invitations: [String: Invitation] = [:]
    private var openRelays: [String: Int] = [:]
    /// Devices whose last relay just closed, or that just fetched their automatic proxy file: in use until this
    /// ends, because apps open and close connections all the time.
    private var settling: [String: Task<Void, Never>] = [:]
    private let useGrace: Duration
    /// Devices that fetched their automatic proxy file since they last read a QR code.
    private var setUp: Set<String> = []
    /// Serializes turning on and off: each awaits the listener.
    private var transition: Task<Void, any Error>?

    init(
        directory: URL,
        listener: any NetworkSharingListening,
        port: Int = NetworkSharingService.defaultPort,
        useGrace: Duration = .seconds(60),
        now: @escaping @Sendable () -> Date = { Date() },
        resolveName: @escaping @Sendable (String) async -> String? = {
            await LocalNetworkDeviceName.resolve(address: $0, sentName: "")
        },
        localHostName: @escaping @Sendable () -> String? = { NetworkSharingService.systemLocalHostName() }
    ) {
        store = NetworkSharingStore(directory: directory)
        self.listener = listener
        initialPort = port
        self.useGrace = useGrace
        self.now = now
        self.resolveName = resolveName
        self.localHostName = localHostName
    }

    static func systemLocalHostName() -> String? {
        #if canImport(SystemConfiguration)
        SCDynamicStoreCopyLocalHostName(nil).map { "\($0 as String).local".lowercased() }
        #else
        nil
        #endif
    }

    /// Yields after each change (latest-only per observer).
    nonisolated func changes() -> AsyncStream<Void> { signal.changes() }

    /// The listener's addresses changed (Wi-Fi joined or left).
    nonisolated func addressesChanged() { signal.notifyAll() }

    /// Listens again at boot when sharing was left on.
    func restore() async {
        do {
            // On the same port, once it is free: the devices' Wi-Fi settings have it.
            let settings = try settings()
            if settings.enabled { try await listener.start(port: settings.port, service: self, keepsTrying: true) }
        } catch {
            Self.logger.error("Network sharing could not be restored at boot", ["error.type": .type(of: error)])
        }
        signal.notifyAll()
    }

    func stopListening() async { await listener.stop() }

    func snapshot() async throws -> NetworkSharingSnapshot {
        let settings = try settings()
        let addresses = settings.enabled ? await listener.boundAddresses : []
        let issue: NetworkSharingSnapshot.Issue? =
            if !settings.enabled || !addresses.isEmpty { nil }
            else if await listener.hasLocalNetwork { .portUnavailable }
            else { .noLocalNetwork }
        let name = localHostName()
        return NetworkSharingSnapshot(
            enabled: settings.enabled,
            port: settings.port,
            addresses: addresses,
            issue: issue,
            domains: settings.domains,
            devices: settings.devices.filter { !isAbandoned($0) }.map { device in
                .init(
                    device: device,
                    inUse: settings.enabled && (openRelays[device.id] != nil || settling[device.id] != nil),
                    // Nothing to compare with while there is no local network.
                    addressChanged: !addresses.isEmpty
                        && (!(addresses.contains(device.host) || device.host == name) || device.port != settings.port)
                )
            }
        )
    }

    // MARK: - The person's changes

    func setEnabled(_ enabled: Bool) async throws -> NetworkSharingSnapshot {
        let previous = transition
        let task = Task {
            _ = await previous?.result
            try await self.apply(enabled: enabled)
        }
        transition = task
        defer { signal.notifyAll() }
        try await task.value
        return try await snapshot()
    }

    func addDomain(_ text: String) async throws -> NetworkSharingSnapshot {
        guard let domain = NetworkSharingDomains.normalized(text) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A domain is a host name such as hml.example.com.",
                details: [.init(key: "reason", value: "invalid_domain"), .init(key: "domain", value: text)]
            )
        }
        try update { settings in
            guard !settings.domains.contains(domain) else { return }
            settings.domains.append(domain)
        }
        return try await snapshot()
    }

    func removeDomain(_ text: String) async throws -> NetworkSharingSnapshot {
        let domain = NetworkSharingDomains.normalized(text) ?? text
        guard try settings().domains.contains(domain) else {
            throw TrailError(
                code: .targetNotFound,
                message: "That domain is not in the list.",
                details: [.init(key: "domain", value: text)]
            )
        }
        try update { $0.domains.removeAll { $0 == domain } }
        let left = try settings().domains
        await listener.closeRelays { _, host in !NetworkSharingDomains.cover(host, domains: left) }
        guard left.isEmpty, try settings().enabled else { return try await snapshot() }
        return try await setEnabled(false)
    }

    func removeDevice(id: String) async throws -> NetworkSharingSnapshot {
        guard try settings().devices.contains(where: { $0.id == id }) else {
            throw TrailError(
                code: .targetNotFound,
                message: "No device in network sharing has that ID.",
                details: [.init(key: "deviceId", value: id)]
            )
        }
        try update { $0.devices.removeAll { $0.id == id } }
        for (token, invitation) in invitations where invitation.usedBy?.deviceID == id {
            invitations[token] = nil
        }
        setUp.remove(id)
        settling.removeValue(forKey: id)?.cancel()
        await listener.closeRelays { deviceID, _ in deviceID == id }
        return try await snapshot()
    }

    /// The link one device opens to be added. Earlier ones keep working until they expire: a device may
    /// have read the previous QR code just before it was replaced.
    func startInvitation() async throws -> (url: String, expiresAt: Date) {
        let settings = try settings()
        guard settings.enabled else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Turn network sharing on before adding a device.",
                details: [.init(key: "reason", value: "network_sharing_off")]
            )
        }
        guard let address = await listener.boundAddresses.first else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Mac is not on a local network.",
                retryable: true,
                details: [.init(key: "reason", value: "no_local_network")]
            )
        }
        let now = now()
        invitations = invitations.filter { $0.value.expiresAt > now }
        let token = Self.secret()
        let expiresAt = now.addingTimeInterval(Self.invitationLifetime)
        invitations[token] = Invitation(expiresAt: expiresAt)
        return ("http://\(address):\(settings.port)/add/\(token)", expiresAt)
    }

    /// Ends those not used yet. A device may still reload the page it opened with its own.
    func endInvitations() { invitations = invitations.filter { $0.value.usedBy != nil } }

    // MARK: - What the listener asks

    /// What to do with a request from `source` that arrived at this Mac's address `host`.
    func answer(_ request: NetworkSharingRequest, source: String, host: String) async -> NetworkSharingAnswer {
        let answer = await decide(request, source: source, host: host)
        // Why a device's Wi-Fi settings do not work shows only here. Never the path: it holds the secret.
        if case let .local(path) = request.target, case let .respond(bytes) = answer {
            let route: StaticString = path.hasPrefix("/add/") ? "invitation" : path.hasPrefix("/setup/") ? "page" : "address"
            Self.logger.debug("Network sharing answered a device", [
                "route": .public(route),
                "status": .public(Int(String(decoding: bytes.dropFirst(9).prefix(3), as: UTF8.self)) ?? 0),
                "browser": .public(request.isBrowser),
                "agent": .private(request.userAgent.prefix(24)),
                "source": .private(source),
            ])
        }
        return answer
    }

    private func decide(
        _ request: NetworkSharingRequest, source: String, host: String
    ) async -> NetworkSharingAnswer {
        do {
            let settings = try settings()
            guard settings.enabled else { return .respond(NetworkSharingResponse.refused) }
            switch request.target {
            case let .tunnel(name, port):
                return relay(source: source, host: name, port: port, preface: nil, settings: settings)
            case let .forward(name, port, head):
                return relay(source: source, host: name, port: port, preface: head, settings: settings)
            case let .check(code):
                let isSetUp = settings.devices.contains {
                    $0.code == code && $0.ipAddress == source && $0.lastUsedAt != nil
                }
                return .respond(isSetUp ? NetworkSharingResponse.checked : NetworkSharingResponse.refused)
            case let .local(path):
                guard request.method == "GET" || request.method == "HEAD" else {
                    return .respond(NetworkSharingResponse.notFound)
                }
                let response = try await local(
                    path: path, request: request, source: source, host: host, port: settings.port
                )
                return .respond(request.method == "HEAD" ? NetworkSharingResponse.headOnly(response) : response)
            }
        } catch {
            Self.logger.error("A network sharing request failed", ["error.type": .type(of: error)])
            return .respond(NetworkSharingResponse.unavailable)
        }
    }

    /// False when the device or the domain was removed while the relay was opening: it must close.
    func relayOpened(deviceID: String, host: String) -> Bool {
        openRelays[deviceID, default: 0] += 1
        touch(deviceID: deviceID)
        if let settled = settling.removeValue(forKey: deviceID) {
            settled.cancel()
        } else if openRelays[deviceID] == 1 {
            signal.notifyAll()
        }
        guard let settings = cached else { return false }
        return settings.enabled && settings.devices.contains { $0.id == deviceID }
            && NetworkSharingDomains.cover(host, domains: settings.domains)
    }

    func relayClosed(deviceID: String) {
        let left = max(0, openRelays[deviceID, default: 0] - 1)
        openRelays[deviceID] = left == 0 ? nil : left
        touch(deviceID: deviceID)
        if left == 0 { settle(deviceID: deviceID) }
    }

    /// In use for a while longer, with no relay open.
    private func settle(deviceID: String) {
        guard cached?.devices.contains(where: { $0.id == deviceID }) == true else { return }
        settling[deviceID]?.cancel()
        settling[deviceID] = Task {
            do {
                try await Task.sleep(for: useGrace)
            } catch {
                return // It opened another relay, or was removed.
            }
            guard !Task.isCancelled else { return }
            settling[deviceID] = nil
            signal.notifyAll()
        }
    }

    // MARK: - Private

    private func relay(
        source: String, host: String, port: Int, preface: [UInt8]?, settings: NetworkSharingSettings
    ) -> NetworkSharingAnswer {
        let oldest = now().addingTimeInterval(-Self.ipAddressLifetime)
        guard let device = settings.devices.first(where: {
            $0.ipAddress == source && ($0.lastUsedAt ?? .distantPast) > oldest
        }), NetworkSharingDomains.cover(host, domains: settings.domains) else {
            Self.logger.debug("Network sharing refused a connection", ["source": .private(source)])
            return .respond(NetworkSharingResponse.refused)
        }
        return .relay(deviceID: device.id, host: host, port: port, preface: preface)
    }

    private func local(
        path: String, request: NetworkSharingRequest, source: String, host: String, port: Int
    ) async throws -> [UInt8] {
        let parts = path.split(separator: "/").map(String.init)
        switch parts.count {
        case 2 where parts[0] == "add":
            guard let device = try await redeem(parts[1], request: request, source: source, host: host) else {
                return NetworkSharingResponse.page(NetworkSharingPage.expired(language: request.acceptLanguage))
            }
            return NetworkSharingResponse.added(code: device.code)
        case 2 where parts[0] == "setup":
            guard let device = try settings().devices.first(where: { $0.code == parts[1] }) else {
                return NetworkSharingResponse.page(NetworkSharingPage.expired(language: request.acceptLanguage))
            }
            // By name, an iPhone or iPad takes seconds more to open every page while Trail is closed.
            let named = device.kind == .android ? localHostName().map { "http://\($0):\(port)" } : nil
            let check = "http://\(NetworkSharingRequest.checkHost)"
            return NetworkSharingResponse.page(NetworkSharingPage.setup(
                address: "http://\(host):\(port)/\(device.code)",
                namedAddress: named.map { "\($0)/\(device.code)" }, checkURL: "\(check)/\(device.code)",
                kind: device.kind, wasUsed: device.lastUsedAt != nil, language: request.acceptLanguage
            ), connects: [named, check].compactMap(\.self))
        case 3 where parts[0] == "setup" && parts[2] == "status":
            guard let device = try settings().devices.first(where: { $0.code == parts[1] }) else {
                return NetworkSharingResponse.notFound
            }
            return NetworkSharingResponse.json(#"{"ready":\#(setUp.contains(device.id))}"#)
        case 1:
            guard let device = try settings().devices.first(where: { $0.code == parts[0] }) else {
                return NetworkSharingResponse.notFound
            }
            // Pasted into the browser instead of the Wi-Fi settings: back to the steps.
            if request.isBrowser { return NetworkSharingResponse.redirect(to: "/setup/\(device.code)") }
            // The device reaches the proxy the way it reached this file.
            let macHost = request.host == localHostName() ? request.host : host
            try bind(deviceID: device.id, to: source, host: macHost, port: port)
            setUp.insert(device.id)
            if openRelays[device.id] == nil {
                settle(deviceID: device.id)
                signal.notifyAll()
            }
            if let model = request.androidModel { try rename(device.id, to: model) }
            return NetworkSharingResponse.proxyFile(domains: try settings().domains, macHost: macHost, port: port)
        default:
            return NetworkSharingResponse.notFound
        }
    }

    /// The device an invitation is for: the one already in the list when it reads a code again, with the same
    /// address, else a new one.
    private func redeem(
        _ token: String, request: NetworkSharingRequest, source: String, host: String
    ) async throws -> NetworkSharingDevice? {
        guard let invitation = invitations[token], invitation.expiresAt > now() else { return nil }
        if let used = invitation.usedBy {
            guard used.ipAddress == source else { return nil }
            return try settings().devices.first { $0.id == used.deviceID }
        }
        let now = now()
        let kind = NetworkSharingDevice.Kind(userAgent: request.userAgent)
        var device = try known(code: request.deviceCode, kind: kind, source: source) ?? NetworkSharingDevice(
            id: "share-\(Self.secret(length: 8))", code: Self.secret(), name: nil,
            kind: kind, addedAt: now, host: host, port: try settings().port, ipAddress: source
        )
        device.addedAt = now
        if device.lastUsedAt == nil {
            // Not in its Wi-Fi settings yet: the address it is about to copy is the current one.
            device.host = host
            device.port = try settings().port
            device.ipAddress = source
        }
        let added = device
        // Claimed before the name is asked: another device must not use the invitation meanwhile.
        invitations[token]?.usedBy = (source, added.id)
        setUp.remove(added.id)
        try update { settings in
            settings.devices.removeAll { $0.id != added.id && self.isAbandoned($0) }
            if let index = settings.devices.firstIndex(where: { $0.id == added.id }) {
                settings.devices[index] = added
            } else {
                settings.devices.append(added)
            }
        }
        Self.logger.info("A device was added to network sharing", ["device": .id(added.id)])
        // Android announces a random name, new each time. Its model comes with its automatic proxy file.
        if kind != .android, let name = await resolveName(source) { try rename(added.id, to: name) }
        return added
    }

    private func rename(_ deviceID: String, to name: String) throws {
        try update { settings in
            guard let index = settings.devices.firstIndex(where: { $0.id == deviceID }) else { return }
            settings.devices[index].name = name
        }
    }

    /// By the cookie its browser kept. Without one (another browser, a private tab, a new address of this
    /// Mac), by its IP while that is recent.
    private func known(
        code: String?, kind: NetworkSharingDevice.Kind, source: String
    ) throws -> NetworkSharingDevice? {
        let devices = try settings().devices
        if let code, let device = devices.first(where: { $0.code == code }) { return device }
        let oldest = now().addingTimeInterval(-Self.recognitionLifetime)
        return devices.last {
            $0.ipAddress == source && $0.kind == kind && max($0.addedAt, $0.lastUsedAt ?? .distantPast) > oldest
        }
    }

    /// The device's Wi-Fi settings fetched its file from `source`: the proxy takes it from there now. The
    /// IP leaves whoever had it before.
    private func bind(deviceID: String, to source: String, host: String, port: Int) throws {
        let now = now()
        guard let device = try settings().devices.first(where: { $0.id == deviceID }) else { return }
        let isCurrent = device.ipAddress == source && device.lastUsedAt != nil
            && device.host == host && device.port == port
        if isCurrent { return touch(deviceID: deviceID) }
        try update { settings in
            for index in settings.devices.indices {
                if settings.devices[index].id == deviceID {
                    settings.devices[index].ipAddress = source
                    settings.devices[index].host = host
                    settings.devices[index].port = port
                    settings.devices[index].lastUsedAt = now
                } else if settings.devices[index].ipAddress == source {
                    settings.devices[index].ipAddress = nil
                }
            }
        }
    }

    /// The last use is kept in memory and written at most once a minute: every page opens connections.
    private func touch(deviceID: String) {
        guard var settings = cached, let index = settings.devices.firstIndex(where: { $0.id == deviceID }) else { return }
        let now = now()
        guard now.timeIntervalSince(settings.devices[index].lastUsedAt ?? .distantPast) > 60 else { return }
        settings.devices[index].lastUsedAt = now
        cached = settings
        do {
            try store.save(settings)
        } catch {
            Self.logger.debug("A device's last use could not be saved", ["error.type": .type(of: error)])
        }
    }

    private func isAbandoned(_ device: NetworkSharingDevice) -> Bool {
        device.lastUsedAt == nil && now().timeIntervalSince(device.addedAt) > Self.unusedDeviceLifetime
    }

    private func apply(enabled: Bool) async throws {
        let settings = try settings()
        if enabled {
            guard !settings.domains.isEmpty else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Add a domain before turning network sharing on.",
                    details: [.init(key: "reason", value: "no_domains")]
                )
            }
            do {
                try await startListener()
                try update { $0.enabled = true }
            } catch {
                // Off in the settings means no open port.
                await listener.stop()
                throw error
            }
        } else {
            try update { $0.enabled = false }
            endInvitations()
            await listener.stop()
        }
    }

    private func startListener() async throws {
        let wanted = try settings().port
        for port in wanted ... min(wanted + Self.portAttempts - 1, Int(UInt16.max)) {
            do {
                try await listener.start(port: port, service: self, keepsTrying: false)
            } catch let error as TrailError where error.details.contains(NetworkSharingListener.portInUse) {
                Self.logger.notice("Network sharing port is in use; trying the next one", ["port": .public(port)])
                continue
            }
            // The port that opened is kept: it is in the devices' Wi-Fi settings.
            if port != wanted { try update { $0.port = port } }
            return
        }
        throw TrailError(
            code: .hostTransportUnavailable,
            message: "Network sharing could not open a port from \(wanted).",
            retryable: true,
            details: [NetworkSharingListener.portInUse]
        )
    }

    private func settings() throws -> NetworkSharingSettings {
        if let cached { return cached }
        var loaded = try store.load() ?? NetworkSharingSettings(port: initialPort)
        if !(1 ... Int(UInt16.max)).contains(loaded.port) { loaded.port = initialPort }
        cached = loaded
        return loaded
    }

    private func update(_ change: (inout NetworkSharingSettings) -> Void) throws {
        let current = try settings()
        var updated = current
        change(&updated)
        guard updated != current else { return }
        try store.save(updated)
        cached = updated
        signal.notifyAll()
    }

    /// Letters and digits that are not mistaken for one another. The default length holds 128 bits: the
    /// address is copied, never typed.
    private static func secret(length: Int = 26) -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0 ..< length).map { _ in "abcdefghjkmnpqrstuvwxyz23456789".randomElement(using: &generator)! })
    }
}

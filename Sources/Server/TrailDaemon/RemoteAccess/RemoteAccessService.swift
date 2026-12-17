import Foundation
import TrailLogging
import TrailRemotePairing
import TrailRuntime
import SwiftASN1
import X509

/// Starts and stops the remote listener (`RemoteHostTransport`) with the daemon identity.
protocol RemoteListenerControlling: Sendable {
    func start(identity: DaemonRemoteIdentity, port: Int) async throws
    func stop() async
    var isListening: Bool { get async }
    /// The local-network addresses it is listening on now; empty while it waits for a network.
    var boundAddresses: [String] { get async }
    /// Closes the open connections of a client that was just revoked.
    func disconnect(clientID: String) async
    /// Whether nearby pairing is accepted now; the listener announces it (Bonjour `np`).
    func setNearbyPairingAvailable(_ available: Bool) async
    /// Whether macOS refuses the listener's Bonjour announcement for lack of Local Network
    /// permission: Trail Remote cannot find this Mac until the person allows it again.
    var localNetworkDenied: Bool { get async }
}

/// The remote access state as the local API, the Desktop, the CLI and the MCP see it.
struct RemoteAccessSnapshot: Sendable {
    let enabled: Bool
    let listening: Bool
    /// macOS denies Trail the Local Network while remote access is on (see `RemoteListenerControlling`).
    let localNetworkDenied: Bool
    let port: Int
    let addresses: [String]
    let daemonID: String
    let fingerprint: String
    let pairingSession: RemotePairingCoordinator.Session?
    let pairingURL: String?
    let pendingRequests: [RemotePairingCoordinator.Request]
    /// Devices that paired by QR in the last ten minutes and are still paired.
    let recentDirectPairings: [RemotePairingCoordinator.Request]
    let nearbyPairing: RemotePairingCoordinator.NearbyState
    let clients: [RemoteClientRecord]
}

/// Trail Remote's access to this daemon: off by default; when on, a TLS listener on the local
/// network that paired iPhones and iPads reach with their client certificate. The loopback
/// listener and its policy never change.
actor RemoteAccessService {
    struct Settings: Codable, Equatable, Sendable {
        var enabled = false
        var port: Int
    }

    static let defaultPort = 7411
    private static let logger = TrailLogger(.daemon, "remote-access")

    private let directory: URL
    private let macName: String
    private let listener: (any RemoteListenerControlling)?
    private let initialPort: Int
    let clients: RemoteClientStore
    let pairing = RemotePairingCoordinator()
    private var identity: DaemonRemoteIdentity?
    private var settings: Settings?
    /// Asks the local network for the name a pairing device announces (see `LocalNetworkDeviceName`).
    private let nameResolver: @Sendable (_ origin: String?, _ sentName: String) async -> String?

    /// `directory` is `<data>/runtime/remote-access`.
    init(
        directory: URL,
        macName: String = Host.current().localizedName ?? "Mac",
        port: Int = RemoteAccessService.defaultPort,
        listener: (any RemoteListenerControlling)?,
        nameResolver: @escaping @Sendable (String?, String) async -> String? = { origin, sentName in
            await LocalNetworkDeviceName.resolve(address: origin, sentName: sentName)
        }
    ) {
        self.nameResolver = nameResolver
        self.directory = directory
        initialPort = port
        self.macName = macName
        self.listener = listener
        clients = RemoteClientStore(directory: directory.appendingPathComponent("clients", isDirectory: true))
    }

    /// Restores the listener at boot when remote access was left on.
    func restore() async {
        do {
            if try loadSettings().enabled { try await startListener() }
        } catch {
            Self.logger.error(
                "Remote access could not be restored at boot",
                ["error.type": .type(of: error)]
            )
        }
    }

    func snapshot(now: Date = Date()) async throws -> RemoteAccessSnapshot {
        let settings = try loadSettings()
        let identity = try loadIdentity()
        let session = await pairing.activeSession(now: now)
        let addresses = settings.enabled ? await listener?.boundAddresses ?? [] : []
        let registered = try await clients.list()
        return RemoteAccessSnapshot(
            enabled: settings.enabled,
            listening: await listener?.isListening ?? false,
            localNetworkDenied: settings.enabled ? await listener?.localNetworkDenied ?? false : false,
            port: settings.port,
            addresses: addresses,
            daemonID: identity.daemonID,
            fingerprint: try identity.fingerprint,
            pairingSession: session,
            pairingURL: try session.map {
                try pairingURL(for: $0, identity: identity, port: settings.port, addresses: addresses)
            },
            pendingRequests: await pairing.pendingRequests(now: now),
            recentDirectPairings: await pairing.recentDirectPairings(now: now)
                .filter { direct in registered.contains { $0.clientID == direct.clientID } },
            nearbyPairing: await pairing.nearbyState(now: now),
            clients: registered
        )
    }

    func setEnabled(_ enabled: Bool) async throws -> RemoteAccessSnapshot {
        var settings = try loadSettings()
        settings.enabled = enabled
        try saveSettings(settings)
        if enabled {
            try await startListener()
        } else {
            await listener?.stop()
            // Off ends the open window too: turning back on never revives its secret.
            await pairing.reset()
        }
        return try await snapshot()
    }

    /// Opens the QR's window (the status carries its URL).
    func startPairing(now: Date = Date()) async throws -> RemoteAccessSnapshot {
        _ = try await openPairingSession(kind: .qr, now: now)
        return try await snapshot(now: now)
    }

    /// Opens a window of `kind` and returns it with its pairing URL (`https://gettrail.dev/pair#…`). The `link` secret
    /// leaves the daemon only here, when the person clicks "Copy Link": the status never carries
    /// it, and the QR's secret cannot be told apart from the link's by the device that uses it.
    func openPairingSession(
        kind: RemotePairingCoordinator.SecretKind,
        now: Date = Date()
    ) async throws -> (session: RemotePairingCoordinator.Session, url: String) {
        let settings = try loadSettings()
        guard settings.enabled else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Turn remote access on before pairing a device.",
                details: [.init(key: "reason", value: "remote_access_disabled")]
            )
        }
        let session = await pairing.startSession(kind: kind, now: now)
        let addresses = await listener?.boundAddresses ?? []
        return (session, try pairingURL(for: session, identity: try loadIdentity(), port: settings.port, addresses: addresses))
    }

    /// A device pairs with a window's secret. A `qr` secret is the person's act of presence, so
    /// its request is allowed here and then (certificate issued, client saved) only reported; a
    /// `link` request waits for the person.
    func submitPairing(
        sessionID: String,
        secret: String,
        deviceName: String,
        deviceModel: String,
        signingRequestDER: [UInt8],
        origin: String?,
        now: Date = Date()
    ) async throws -> RemotePairingCoordinator.Request {
        let deviceName = await announcedName(sent: deviceName, origin: origin)
        let request = try await pairing.submit(
            sessionID: sessionID,
            secret: secret,
            deviceName: deviceName,
            deviceModel: deviceModel,
            signingRequestDER: signingRequestDER,
            origin: origin,
            now: now
        )
        guard request.kind == .qr else { return request }
        do {
            _ = try await allow(requestID: request.requestID, now: now)
        } catch {
            // Nothing waits for a person on a QR: a failed direct pairing is a refused one.
            _ = try? await pairing.decide(requestID: request.requestID, allowed: false, now: now)
            Self.logger.error("A QR pairing could not be completed", ["error.type": .type(of: error)])
            throw error
        }
        Self.logger.info(
            "Device paired by QR",
            ["request": .id(request.requestID), "origin": .private(origin ?? "")]
        )
        return await pairing.request(request.requestID, now: now) ?? request
    }

    /// The name the device announces on the local network when it answers in time (iOS hides the
    /// person's own name from apps, so it sends only "iPhone"), else the one it sent. Resolved
    /// before the request is published so the first prompt already has it.
    private func announcedName(sent: String, origin: String?) async -> String {
        guard let resolved = await nameResolver(origin, sent) else {
            Self.logger.debug(
                "Pairing device name: the one the device sent",
                ["name": .private(sent), "origin": .private(origin ?? "")]
            )
            return sent
        }
        Self.logger.debug(
            "Pairing device name: resolved from the local network",
            ["name": .private(resolved), "sent": .private(sent), "origin": .private(origin ?? "")]
        )
        return resolved
    }

    /// Step 1 of nearby pairing. The daemon must be listening for it, and an approver present.
    func submitNearbyPairing(
        deviceName: String,
        deviceModel: String,
        signingRequestDER: [UInt8],
        origin: String?,
        now: Date = Date()
    ) async throws -> (request: RemotePairingCoordinator.Request, daemonID: String, macName: String) {
        guard try loadSettings().enabled else { throw Self.remoteAccessOff() }
        let identity = try loadIdentity()
        let deviceName = await announcedName(sent: deviceName, origin: origin)
        let request = try await pairing.submitNearby(
            deviceName: deviceName,
            deviceModel: deviceModel,
            signingRequestDER: signingRequestDER,
            authorityFingerprint: try Self.fingerprintBytes(identity),
            origin: origin,
            now: now
        )
        Self.logger.info(
            "Nearby pairing requested",
            ["request": .id(request.requestID), "origin": .private(origin ?? "")]
        )
        return (request, identity.daemonID, macName)
    }

    /// Step 2 of nearby pairing: the device's nonce in, the Mac's out.
    func revealNearbyPairing(
        requestID: String,
        deviceNonce: [UInt8],
        now: Date = Date()
    ) async throws -> [UInt8] {
        guard try loadSettings().enabled else { throw Self.remoteAccessOff() }
        let request = try await pairing.reveal(
            requestID: requestID,
            deviceNonce: deviceNonce,
            authorityFingerprint: try Self.fingerprintBytes(try loadIdentity()),
            now: now
        )
        return request.macNonce
    }

    /// An approver (the Desktop) is reading the status: nearby requests are accepted.
    func noteApprover(now: Date = Date()) async {
        await pairing.markApproverPresent(now: now)
    }

    /// An approver put the pending request in front of the person at the Mac.
    func markPairingShown(requestID: String, now: Date = Date()) async throws -> RemoteAccessSnapshot {
        try await pairing.markShown(requestID: requestID, now: now)
        return try await snapshot(now: now)
    }

    /// Lifts the nearby pause.
    func resumeNearbyPairing(now: Date = Date()) async throws -> RemoteAccessSnapshot {
        await pairing.resumeNearby(now: now)
        return try await snapshot(now: now)
    }

    /// `code`, when sent, must be the one the device shows (a link or nearby request); a wrong
    /// one leaves the request waiting.
    func decide(
        requestID: String,
        allow: Bool,
        code: String? = nil,
        now: Date = Date()
    ) async throws -> RemoteAccessSnapshot {
        guard allow else {
            _ = try await pairing.decide(requestID: requestID, allowed: false, now: now)
            return try await snapshot(now: now)
        }
        if let code { try await pairing.verifyCode(code, requestID: requestID, now: now) }
        _ = try await self.allow(requestID: requestID, now: now)
        return try await snapshot(now: now)
    }

    /// Issues the certificate, saves the client and marks the request allowed.
    private func allow(requestID: String, now: Date) async throws -> RemotePairingCoordinator.Request {
        let request = try await pairing.beginAllowing(requestID, now: now)
        do {
            let clientID = "client-\(RemotePairingCoordinator.randomHex(8))"
            let certificate = try loadIdentity().issueClientCertificate(
                csrDER: request.signingRequestDER,
                clientID: clientID,
                now: now
            )
            let der = Data(try Self.der(certificate))
            let superseded = try await clients.add(RemoteClientRecord(
                clientID: clientID,
                deviceName: request.deviceName,
                deviceModel: request.deviceModel,
                keyFingerprint: request.keyFingerprint,
                certificateDER: der,
                pairedAt: now,
                lastSeenAt: nil
            ))
            // The key's older pairing is gone: its open streams go with it.
            for oldClientID in superseded { await listener?.disconnect(clientID: oldClientID) }
            return try await pairing.decide(
                requestID: requestID,
                allowed: true,
                clientID: clientID,
                certificateDER: der,
                now: now
            )
        } catch {
            await pairing.abandonDecision(requestID)
            throw error
        }
    }

    func revoke(clientID: String) async throws -> RemoteAccessSnapshot {
        guard try await clients.revoke(clientID: clientID) else {
            throw TrailError(
                code: .targetNotFound,
                message: "No paired device has that ID.",
                details: [.init(key: "clientId", value: clientID)]
            )
        }
        await listener?.disconnect(clientID: clientID)
        return try await snapshot()
    }

    /// Renews a paired client's certificate, for the key it already has. `clientID` is the caller
    /// the remote listener authenticated; a device revoked meanwhile gets nothing.
    func renewCertificate(clientID: String, now: Date = Date()) async throws -> (der: Data, expiresAt: Date) {
        guard let record = try await clients.list().first(where: { $0.clientID == clientID }) else {
            throw Self.notPaired()
        }
        let certificate = try loadIdentity().renewClientCertificate(
            currentDER: record.certificateDER,
            clientID: clientID,
            now: now
        )
        let der = Data(try Self.der(certificate))
        // Revoked between the two reads: the new certificate is thrown away, never handed out.
        guard try await clients.replaceCertificate(clientID: clientID, certificateDER: der) != nil else {
            throw Self.notPaired()
        }
        Self.logger.info("Remote client certificate renewed", ["client": .id(clientID)])
        return (der, certificate.notValidAfter)
    }

    private static func notPaired() -> TrailError {
        TrailError(code: .unauthenticated, message: "A paired client certificate is required.")
    }

    /// The paired client a connection's certificate belongs to; nil when it is not (or no longer)
    /// paired. The certificate already passed TLS validation against this daemon's authority.
    func pairedClient(subjectPublicKeyInfoDER: [UInt8]) async -> RemoteClientRecord? {
        let fingerprint = RemoteClientStore.keyFingerprint(subjectPublicKeyInfoDER: subjectPublicKeyInfoDER)
        do {
            guard let record = try await clients.client(keyFingerprint: fingerprint) else { return nil }
            await clients.touch(clientID: record.clientID)
            return record
        } catch {
            Self.logger.debug(
                "Paired-client lookup failed",
                ["error.type": .type(of: error)]
            )
            return nil
        }
    }

    // MARK: - Private

    private func startListener() async throws {
        guard let listener else { return }
        await listener.stop()
        // The listener announces `np` from what the coordinator says, now and when it changes.
        await pairing.setAvailabilityObserver { [listener] accepting in
            await listener.setNearbyPairingAvailable(accepting)
        }
        await listener.setNearbyPairingAvailable(await pairing.nearbyState().accepting)
        let settings = try loadSettings()
        let identity = try loadIdentity()
        var port = settings.port
        var attempt = 1
        while true {
            do {
                try await listener.start(identity: identity, port: port)
                break
            } catch let error as TrailError
                where Self.portInUse(error) && attempt < Self.portAttempts && port < Int(UInt16.max) {
                Self.logger.notice("Remote access port is in use; trying the next one", ["port": .public(port)])
                port += 1
                attempt += 1
            }
        }
        // The port that opened is kept: paired devices and typed addresses find it again next time.
        guard port != settings.port else { return }
        var moved = settings
        moved.port = port
        // The listener is up on `port`: snapshot and QR follow it even if the file cannot be written.
        self.settings = moved
        Self.logger.notice(
            "Remote access moved to a free port",
            ["port.previous": .public(settings.port), "port": .public(port)]
        )
        do {
            try saveSettings(moved)
        } catch {
            Self.logger.error(
                "Remote access port could not be saved; the next start tries the earlier one again",
                ["port": .public(port), "error.type": .type(of: error)]
            )
        }
    }

    /// Ports tried from the configured one when another process (a second Trail on this Mac)
    /// holds it: the next ones up. Network sharing starts at the port after the default one, so with
    /// both taken each moves past the other.
    static let portAttempts = 20

    private static func portInUse(_ error: TrailError) -> Bool {
        error.details.contains { $0.key == "reason" && $0.value == RemoteHostTransport.portInUseReason }
    }

    private static func remoteAccessOff() -> TrailError {
        TrailError(
            code: .forbidden,
            message: "Remote access is off.",
            details: [.init(key: "reason", value: "remote_access_off")]
        )
    }

    /// The 32 raw bytes of the authority fingerprint, which the pairing code binds.
    private static func fingerprintBytes(_ identity: DaemonRemoteIdentity) throws -> [UInt8] {
        guard let bytes = TrailRemotePairingSAS.bytes(hex: try identity.fingerprint),
              bytes.count == TrailRemotePairingSAS.fingerprintLength
        else { throw TrailError(code: .internal, message: "The daemon identity fingerprint is malformed.") }
        return bytes
    }

    private func loadIdentity() throws -> DaemonRemoteIdentity {
        if let identity { return identity }
        let loaded = try DaemonRemoteIdentity.loadOrCreate(
            directory: directory.appendingPathComponent(DaemonRemoteIdentity.directoryName, isDirectory: true)
        )
        identity = loaded
        return loaded
    }

    private var settingsURL: URL { directory.appendingPathComponent("settings.json") }

    private func loadSettings() throws -> Settings {
        if let settings { return settings }
        try DaemonSecureFile.prepareDirectory(directory)
        let loaded: Settings
        if FileManager.default.fileExists(atPath: settingsURL.path) {
            let data = try DaemonSecureFile.readUserOnly(settingsURL, maximumByteCount: 4096)
            loaded = try JSONDecoder().decode(Settings.self, from: data)
        } else {
            loaded = Settings(port: initialPort)
        }
        settings = loaded
        return loaded
    }

    private func saveSettings(_ settings: Settings) throws {
        try DaemonSecureFile.prepareDirectory(directory)
        try DaemonSecureFile.writeAtomically(JSONEncoder().encode(settings), to: settingsURL)
        self.settings = settings
    }

    private func pairingURL(
        for session: RemotePairingCoordinator.Session,
        identity: DaemonRemoteIdentity,
        port: Int,
        addresses: [String]
    ) throws -> String {
        // Universal link with every field in the fragment: the secret never reaches a server.
        TrailPairingLinkFormat.universalURL(items: [
            .init(name: "v", value: "1"),
            .init(name: "id", value: identity.daemonID),
            .init(name: "fp", value: try identity.fingerprint),
            .init(name: "h", value: addresses.joined(separator: ",")),
            .init(name: "p", value: String(port)),
            .init(name: "s", value: session.sessionID),
            .init(name: "k", value: session.secret),
            .init(name: "n", value: macName),
        ])
    }

    private static func der(_ certificate: Certificate) throws -> [UInt8] {
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        return serializer.serializedBytes
    }
}

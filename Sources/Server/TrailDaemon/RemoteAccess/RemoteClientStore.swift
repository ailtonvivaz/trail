import Crypto
import Foundation
import TrailLogging
import X509

/// A paired iPhone or iPad: the device the person allowed at the Mac, and the client
/// certificate this daemon issued for its Secure Enclave key.
struct RemoteClientRecord: Codable, Hashable, Sendable {
    let clientID: String
    let deviceName: String
    let deviceModel: String
    /// SHA-256 (lowercase hex) of the client key's SubjectPublicKeyInfo DER: how a connection's
    /// certificate is matched to this record.
    let keyFingerprint: String
    /// The client's current certificate; replaced each time the device renews it.
    var certificateDER: Data
    let pairedAt: Date
    var lastSeenAt: Date?

    /// When the current certificate stops working; nil when it cannot be read.
    var certificateExpiresAt: Date? {
        (try? Certificate(derEncoded: Array(certificateDER)))?.notValidAfter
    }
}

/// The paired clients, one user-only file each under `runtime/remote-access/clients/`. Revoking
/// deletes the file: the device's next connection is refused (`RemoteRequestGuard`).
actor RemoteClientStore {
    private let directory: URL
    private var records: [String: RemoteClientRecord] = [:]
    private var loaded = false
    private static let logger = TrailLogger(.daemon, "remote-clients")
    private static let maximumFileBytes = 64 * 1024
    /// `lastSeenAt` is written at most this often per client.
    static let lastSeenWriteInterval: TimeInterval = 60

    init(directory: URL) {
        self.directory = directory
    }

    func list() throws -> [RemoteClientRecord] {
        try loadIfNeeded()
        return records.values.sorted { $0.pairedAt < $1.pairedAt }
    }

    func client(keyFingerprint: String) throws -> RemoteClientRecord? {
        try loadIfNeeded()
        return records.values.first { $0.keyFingerprint == keyFingerprint }
    }

    /// Saves a newly paired client. A key paired before is paired once: its older record goes,
    /// so revoking the new client ID never leaves the same key authenticating. Returns the client
    /// IDs it replaced, whose open connections the caller must close.
    @discardableResult
    func add(_ record: RemoteClientRecord) throws -> [String] {
        try loadIfNeeded()
        var superseded: [String] = []
        for older in records.values where older.keyFingerprint == record.keyFingerprint && older.clientID != record.clientID {
            records.removeValue(forKey: older.clientID)
            try DaemonSecureFile.removeIfPresent(file(for: older.clientID))
            superseded.append(older.clientID)
        }
        try write(record)
        records[record.clientID] = record
        return superseded
    }

    /// Forgets the client; false when it was not paired.
    @discardableResult
    func revoke(clientID: String) throws -> Bool {
        try loadIfNeeded()
        guard records.removeValue(forKey: clientID) != nil else { return false }
        try DaemonSecureFile.removeIfPresent(file(for: clientID))
        return true
    }

    /// Keeps the certificate a paired client just renewed; nil when it is not (or no longer)
    /// paired, so a revoked device never gets a record back.
    func replaceCertificate(clientID: String, certificateDER: Data) throws -> RemoteClientRecord? {
        try loadIfNeeded()
        guard var record = records[clientID] else { return nil }
        record.certificateDER = certificateDER
        try write(record)
        records[clientID] = record
        return record
    }

    /// Records a connection from the client, writing at most once per `lastSeenWriteInterval`.
    func touch(clientID: String, at now: Date = Date()) {
        guard var record = records[clientID] else { return }
        if let last = record.lastSeenAt, now.timeIntervalSince(last) < Self.lastSeenWriteInterval { return }
        record.lastSeenAt = now
        records[clientID] = record
        do {
            try write(record)
        } catch {
            Self.logger.debug(
                "Remote client last-seen write failed",
                ["client": .id(clientID), "error.type": .type(of: error)]
            )
        }
    }

    static func keyFingerprint(subjectPublicKeyInfoDER: some DataProtocol) -> String {
        SHA256.hash(data: Data(subjectPublicKeyInfoDER)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Files

    private func loadIfNeeded() throws {
        guard !loaded else { return }
        try DaemonSecureFile.prepareDirectory(directory)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let decoder = Self.decoder
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            do {
                let data = try DaemonSecureFile.readUserOnly(url, maximumByteCount: Self.maximumFileBytes)
                let record = try decoder.decode(RemoteClientRecord.self, from: data)
                guard file(for: record.clientID).lastPathComponent == name else {
                    throw DaemonInfrastructureError.invalidState("remote_client_file_name_mismatch")
                }
                records[record.clientID] = record
            } catch {
                // A damaged record pairs nobody: that device pairs again.
                Self.logger.debug(
                    "Ignoring an unreadable paired-client record",
                    ["file": .private(name), "error.type": .type(of: error)]
                )
            }
        }
        loaded = true
    }

    private func write(_ record: RemoteClientRecord) throws {
        try DaemonSecureFile.prepareDirectory(directory)
        try DaemonSecureFile.writeAtomically(Self.encoder.encode(record), to: file(for: record.clientID))
    }

    private func file(for clientID: String) -> URL {
        // Client IDs are daemon-made (`client-<hex>`); never a path from the wire.
        let safe = clientID.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return directory.appendingPathComponent("\(safe).json")
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

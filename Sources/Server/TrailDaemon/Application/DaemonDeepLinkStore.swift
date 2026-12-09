import Crypto
import Foundation
import TrailRuntime

struct DaemonDeepLinkStoreLimits: Equatable, Sendable {
    let maximumLinksPerApplication: Int
    let maximumDocumentByteCount: Int

    init(maximumLinksPerApplication: Int, maximumDocumentByteCount: Int) throws {
        guard maximumLinksPerApplication > 0 else {
            throw DaemonDeepLinkStoreError.invalidLimits(
                reason: "maximumLinksPerApplication"
            )
        }
        guard maximumDocumentByteCount > 0 else {
            throw DaemonDeepLinkStoreError.invalidLimits(reason: "maximumDocumentByteCount")
        }
        self.maximumLinksPerApplication = maximumLinksPerApplication
        self.maximumDocumentByteCount = maximumDocumentByteCount
    }

    static let `default` = try! DaemonDeepLinkStoreLimits(
        maximumLinksPerApplication: 500,
        maximumDocumentByteCount: 2 * 1_024 * 1_024
    )
}

enum DaemonDeepLinkStoreError: Error, Equatable, Sendable {
    case invalidLimits(reason: String)
    case invalidIdentifier
    case identifierGenerationFailed
    case collectionLimitExceeded(applicationID: String, maximum: Int)
    case documentLimitExceeded(applicationID: String, maximumByteCount: Int)
    case corruptCollection(applicationID: String, path: String, reason: String)
    case io(operation: String, path: String, description: String)
}

/// Authoritative Trail Next persistence for application-scoped saved deep links.
///
/// The actor owns the complete read-modify-write transaction. Each candidate document is written
/// atomically before the in-memory cache advances, so concurrent callers cannot lose an update and
/// failed writes cannot expose state that was never persisted.
actor DaemonDeepLinkStore {
    private struct StoredLink: Codable, Sendable {
        let id: String
        let name: String
        let url: String
        let createdAt: Date
        let sequence: UInt64
    }

    private struct Document: Codable, Sendable {
        let schemaVersion: UInt16
        let applicationID: String
        let nextSequence: UInt64
        let links: [StoredLink]

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case applicationID = "applicationId"
            case nextSequence
            case links
        }
    }

    private static let currentSchemaVersion: UInt16 = 1
    private static let identifierAttemptLimit = 8

    private let directory: URL
    private let limits: DaemonDeepLinkStoreLimits
    private let logger: TrailLogger
    private let now: @Sendable () -> Date
    private let makeUUID: @Sendable () -> UUID
    private var documents: [String: Document] = [:]

    init(
        dataDirectory: URL,
        limits: DaemonDeepLinkStoreLimits = .default,
        logger: TrailLogger = TrailLogger(.daemon, "deep-links"),
        now: @escaping @Sendable () -> Date = { Date() },
        makeUUID: @escaping @Sendable () -> UUID = { UUID() }
    ) throws {
        guard dataDirectory.isFileURL else {
            throw DaemonDeepLinkStoreError.io(
                operation: "resolve-root",
                path: dataDirectory.absoluteString,
                description: "data_directory_must_be_file_url"
            )
        }
        self.directory = dataDirectory.standardizedFileURL
            .appendingPathComponent("deep-links", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
        self.limits = limits
        self.logger = logger
        self.now = now
        self.makeUUID = makeUUID
    }

    func list(applicationID: String) throws -> SavedDeepLinkCollection {
        let document = try loadDocument(applicationID: applicationID)
        return try collection(from: document)
    }

    func save(
        applicationID: String,
        url: URL,
        name: String? = nil
    ) throws -> SavedDeepLink {
        var document = try loadDocument(applicationID: applicationID)
        guard document.links.count < limits.maximumLinksPerApplication else {
            throw DaemonDeepLinkStoreError.collectionLimitExceeded(
                applicationID: applicationID,
                maximum: limits.maximumLinksPerApplication
            )
        }
        let (nextSequence, overflowed) = document.nextSequence.addingReportingOverflow(1)
        guard !overflowed else {
            throw corruption(
                applicationID: applicationID,
                reason: "sequence-overflow"
            )
        }

        let normalizedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if let normalizedName, !normalizedName.isEmpty {
            resolvedName = normalizedName
        } else {
            resolvedName = url.absoluteString
        }
        let id = try createUniqueIdentifier(excluding: Set(document.links.map(\.id)))
        let link = try SavedDeepLink(
            id: id,
            applicationID: applicationID,
            name: resolvedName,
            url: url,
            createdAt: now()
        )
        let stored = StoredLink(
            id: link.id,
            name: link.name,
            url: link.url.absoluteString,
            createdAt: link.createdAt,
            sequence: document.nextSequence
        )
        document = Document(
            schemaVersion: Self.currentSchemaVersion,
            applicationID: applicationID,
            nextSequence: nextSequence,
            links: [stored] + document.links
        )
        try persist(document)
        documents[applicationID] = document
        return link
    }

    @discardableResult
    func delete(applicationID: String, id: String) throws -> Bool {
        guard Self.isSafeIdentifier(id) else {
            throw DaemonDeepLinkStoreError.invalidIdentifier
        }
        let document = try loadDocument(applicationID: applicationID)
        let retained = document.links.filter { $0.id != id }
        guard retained.count != document.links.count else { return false }

        let candidate = Document(
            schemaVersion: document.schemaVersion,
            applicationID: document.applicationID,
            nextSequence: document.nextSequence,
            links: retained
        )
        try persist(candidate)
        documents[applicationID] = candidate
        return true
    }

    private func loadDocument(applicationID: String) throws -> Document {
        // Validate before deriving a filename or consulting the cache.
        _ = try SavedDeepLinkCollection(applicationID: applicationID, links: [])
        if let cached = documents[applicationID] { return cached }

        let url = documentURL(applicationID: applicationID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Document(
                schemaVersion: Self.currentSchemaVersion,
                applicationID: applicationID,
                nextSequence: 0,
                links: []
            )
        }

        let data: Data = try performIO(operation: "read", url: url) {
            try DaemonSecureFile.readUserOnly(
                url,
                maximumByteCount: limits.maximumDocumentByteCount
            )
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: Document
        do {
            decoded = try decoder.decode(Document.self, from: data)
        } catch {
            throw corruption(
                applicationID: applicationID,
                reason: "decode:\(String(describing: error))"
            )
        }

        let validated = try validate(decoded, expectedApplicationID: applicationID)
        documents[applicationID] = validated
        return validated
    }

    private func validate(
        _ document: Document,
        expectedApplicationID: String
    ) throws -> Document {
        guard document.schemaVersion == Self.currentSchemaVersion else {
            throw corruption(
                applicationID: expectedApplicationID,
                reason: "unsupported-schema-version"
            )
        }
        guard document.applicationID == expectedApplicationID else {
            throw corruption(
                applicationID: expectedApplicationID,
                reason: "application-identity-mismatch"
            )
        }
        guard document.links.count <= limits.maximumLinksPerApplication else {
            throw corruption(applicationID: expectedApplicationID, reason: "entry-limit")
        }

        var seenIDs: Set<String> = []
        var seenSequences: Set<UInt64> = []
        var links: [(stored: StoredLink, model: SavedDeepLink)] = []
        links.reserveCapacity(document.links.count)
        for stored in document.links {
            guard stored.sequence < document.nextSequence,
                  seenSequences.insert(stored.sequence).inserted,
                  seenIDs.insert(stored.id).inserted,
                  let url = URL(string: stored.url),
                  url.absoluteString == stored.url
            else {
                throw corruption(applicationID: expectedApplicationID, reason: "invalid-entry")
            }
            do {
                let model = try SavedDeepLink(
                    id: stored.id,
                    applicationID: expectedApplicationID,
                    name: stored.name,
                    url: url,
                    createdAt: stored.createdAt
                )
                links.append((stored, model))
            } catch {
                throw corruption(
                    applicationID: expectedApplicationID,
                    reason: "invalid-entry:\(String(describing: error))"
                )
            }
        }

        let ordered = links.sorted { left, right in
            if left.stored.sequence != right.stored.sequence {
                return left.stored.sequence > right.stored.sequence
            }
            return left.model.id < right.model.id
        }.map(\.stored)
        return Document(
            schemaVersion: document.schemaVersion,
            applicationID: document.applicationID,
            nextSequence: document.nextSequence,
            links: ordered
        )
    }

    private func collection(from document: Document) throws -> SavedDeepLinkCollection {
        let links = try document.links.map { stored in
            guard let url = URL(string: stored.url), url.absoluteString == stored.url else {
                throw corruption(
                    applicationID: document.applicationID,
                    reason: "cached-url-invalid"
                )
            }
            do {
                return try SavedDeepLink(
                    id: stored.id,
                    applicationID: document.applicationID,
                    name: stored.name,
                    url: url,
                    createdAt: stored.createdAt
                )
            } catch {
                throw corruption(
                    applicationID: document.applicationID,
                    reason: "cached-entry-invalid:\(String(describing: error))"
                )
            }
        }
        do {
            return try SavedDeepLinkCollection(
                applicationID: document.applicationID,
                links: links
            )
        } catch {
            throw corruption(
                applicationID: document.applicationID,
                reason: "cached-collection-invalid:\(String(describing: error))"
            )
        }
    }

    private func persist(_ document: Document) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(document)
        } catch {
            throw DaemonDeepLinkStoreError.io(
                operation: "encode",
                path: documentURL(applicationID: document.applicationID).path,
                description: String(describing: error)
            )
        }
        guard data.count <= limits.maximumDocumentByteCount else {
            throw DaemonDeepLinkStoreError.documentLimitExceeded(
                applicationID: document.applicationID,
                maximumByteCount: limits.maximumDocumentByteCount
            )
        }

        let url = documentURL(applicationID: document.applicationID)
        try performIO(operation: "write", url: url) {
            try DaemonSecureFile.writeAtomically(data, to: url)
        }
    }

    private func createUniqueIdentifier(excluding existing: Set<String>) throws -> String {
        for _ in 0 ..< Self.identifierAttemptLimit {
            let id = "dl_" + makeUUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            guard Self.isSafeIdentifier(id) else { continue }
            if !existing.contains(id) { return id }
        }
        throw DaemonDeepLinkStoreError.identifierGenerationFailed
    }

    private func documentURL(applicationID: String) -> URL {
        let digest = SHA256.hash(data: Data(applicationID.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory
            .appendingPathComponent("app-\(digest)", isDirectory: false)
            .appendingPathExtension("json")
    }

    private func corruption(
        applicationID: String,
        reason: String
    ) -> DaemonDeepLinkStoreError {
        let path = documentURL(applicationID: applicationID).path
        logger.debug(
            "Saved deep-link collection is corrupt.",
            [
                "app": .hash(applicationID),
                // The file name is an unkeyed digest of the app id: hashed, or it names the app.
                "path": .hash(path),
                "reason": .private(reason),
            ]
        )
        return .corruptCollection(
            applicationID: applicationID,
            path: path,
            reason: reason
        )
    }

    private func performIO<T>(
        operation: String,
        url: URL,
        _ body: () throws -> T
    ) throws -> T {
        do {
            return try body()
        } catch let error as DaemonDeepLinkStoreError {
            throw error
        } catch {
            throw DaemonDeepLinkStoreError.io(
                operation: operation,
                path: url.path,
                description: String(describing: error)
            )
        }
    }

    private static func isSafeIdentifier(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= SavedDeepLinkLimits.maximumIDByteCount
            && value.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII
                    && (CharacterSet.alphanumerics.contains(scalar)
                        || scalar == "_" || scalar == "-")
            }
    }
}

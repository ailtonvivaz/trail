import Crypto
import Foundation
import TrailTools

struct NetworkBodyStoreLimits: Equatable, Sendable {
    let maximumCapturedBytesPerBody: Int
    let maximumStoredBytes: Int
    let maximumEntryCount: Int

    init(
        maximumCapturedBytesPerBody: Int,
        maximumStoredBytes: Int,
        maximumEntryCount: Int
    ) throws {
        guard maximumCapturedBytesPerBody >= 0 else {
            throw NetworkBodyStoreError.invalidLimits(reason: "maximumCapturedBytesPerBody")
        }
        guard maximumStoredBytes >= maximumCapturedBytesPerBody else {
            throw NetworkBodyStoreError.invalidLimits(reason: "maximumStoredBytes")
        }
        guard maximumEntryCount > 0 else {
            throw NetworkBodyStoreError.invalidLimits(reason: "maximumEntryCount")
        }
        self.maximumCapturedBytesPerBody = maximumCapturedBytesPerBody
        self.maximumStoredBytes = maximumStoredBytes
        self.maximumEntryCount = maximumEntryCount
    }

    static let `default` = try! NetworkBodyStoreLimits(
        maximumCapturedBytesPerBody: 4 * 1_024 * 1_024,
        maximumStoredBytes: 256 * 1_024 * 1_024,
        maximumEntryCount: 2_048
    )
}

struct NetworkBodyStoreStatistics: Equatable, Sendable {
    let entryCount: Int
    let storedByteCount: Int
    /// Oldest first. Reads do not mutate this deterministic FIFO order.
    let sha256InEvictionOrder: [String]
}

enum NetworkBodyStoreError: Error, Equatable, Sendable {
    case invalidLimits(reason: String)
    case invalidDeclaredByteCount(declared: Int, supplied: Int)
    case missingBody(sha256: String)
    case invalidBodyFile(sha256: String)
    case corruptBody(
        sha256: String,
        expectedByteCount: Int,
        actualByteCount: Int,
        actualSHA256: String
    )
    case corruptIndex(reason: String)
    case io(operation: String, path: String, description: String)
}

/// A bounded, content-addressed store for captured HTTP body bytes.
///
/// The digest addresses the bytes that are actually retained. `byteCount` on the returned
/// reference continues to describe the complete observed body, so truncated traffic remain
/// honest without pretending that unavailable bytes participated in the digest.
actor NetworkBodyStore {
    private struct Entry: Codable, Equatable, Sendable {
        let sha256: String
        let capturedCount: Int
        let sequence: UInt64
    }

    private struct Manifest: Codable, Sendable {
        let version: Int
        let nextSequence: UInt64
        let entries: [Entry]
    }

    private static let manifestVersion = 1
    private static let manifestFilename = "index.json"
    private static let bodyExtension = "body"

    private let directory: URL
    private let limits: NetworkBodyStoreLimits
    private var entriesBySHA256: [String: Entry] = [:]
    private var nextSequence: UInt64 = 0
    private var isPrepared = false

    init(directory: URL, limits: NetworkBodyStoreLimits = .default) {
        self.directory = directory.standardizedFileURL
        self.limits = limits
    }

    func store(
        _ suppliedBytes: Data,
        byteCount declaredByteCount: Int? = nil,
        mediaType: String? = nil,
        charset: String? = nil,
        contentEncoding: String? = nil,
        filename: String? = nil
    ) throws -> NetworkBodyReference {
        try prepareIfNeeded()

        let byteCount = declaredByteCount ?? suppliedBytes.count
        guard byteCount >= suppliedBytes.count, byteCount >= 0 else {
            throw NetworkBodyStoreError.invalidDeclaredByteCount(
                declared: byteCount,
                supplied: suppliedBytes.count
            )
        }
        let capturedBytes = suppliedBytes.prefix(limits.maximumCapturedBytesPerBody)
        let capturedData = Data(capturedBytes)
        let sha256 = Self.sha256(capturedData)
        let reference = try NetworkBodyReference(
            sha256: sha256,
            byteCount: byteCount,
            capturedCount: capturedData.count,
            mediaType: mediaType,
            charset: charset,
            contentEncoding: contentEncoding,
            filename: filename,
            truncated: capturedData.count < byteCount
        )

        if let existing = entriesBySHA256[sha256] {
            try verifyStoredBody(existing)
            return reference
        }

        let url = bodyURL(sha256: sha256)
        try performIO(operation: "write-body", url: url) {
            try capturedData.write(to: url, options: .atomic)
        }
        let sequence = nextSequence
        let (incrementedSequence, overflowed) = sequence.addingReportingOverflow(1)
        guard !overflowed else {
            throw NetworkBodyStoreError.corruptIndex(reason: "sequence-overflow")
        }
        nextSequence = incrementedSequence
        entriesBySHA256[sha256] = Entry(
            sha256: sha256,
            capturedCount: capturedData.count,
            sequence: sequence
        )
        try evictIfNeeded()
        try persistManifest()
        return reference
    }

    func read(_ reference: NetworkBodyReference) throws -> Data {
        try prepareIfNeeded()
        guard let entry = entriesBySHA256[reference.sha256] else {
            throw NetworkBodyStoreError.missingBody(sha256: reference.sha256)
        }
        let data = try readAndVerify(entry)
        guard data.count == reference.capturedCount else {
            throw NetworkBodyStoreError.corruptBody(
                sha256: reference.sha256,
                expectedByteCount: reference.capturedCount,
                actualByteCount: data.count,
                actualSHA256: Self.sha256(data)
            )
        }
        return data
    }

    func statistics() throws -> NetworkBodyStoreStatistics {
        try prepareIfNeeded()
        let ordered = orderedEntries()
        return NetworkBodyStoreStatistics(
            entryCount: ordered.count,
            storedByteCount: try storedByteCount(of: ordered),
            sha256InEvictionOrder: ordered.map(\.sha256)
        )
    }

    private func prepareIfNeeded() throws {
        guard !isPrepared else { return }
        try performIO(operation: "create-directory", url: directory) {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }

        var recoveredEntries: [String: Entry] = [:]
        var recoveredNextSequence: UInt64 = 0
        let manifestURL = directory.appendingPathComponent(Self.manifestFilename)
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            let manifestData: Data = try performIO(operation: "read-index", url: manifestURL) {
                try Data(contentsOf: manifestURL)
            }
            let manifest: Manifest
            do {
                manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
            } catch {
                throw NetworkBodyStoreError.corruptIndex(reason: String(describing: error))
            }
            guard manifest.version == Self.manifestVersion else {
                throw NetworkBodyStoreError.corruptIndex(reason: "unsupported-version")
            }
            recoveredNextSequence = manifest.nextSequence
            for entry in manifest.entries {
                guard Self.isSHA256(entry.sha256), entry.capturedCount >= 0 else {
                    throw NetworkBodyStoreError.corruptIndex(reason: "invalid-entry")
                }
                guard recoveredEntries[entry.sha256] == nil else {
                    throw NetworkBodyStoreError.corruptIndex(reason: "duplicate-entry")
                }
                let url = bodyURL(sha256: entry.sha256)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    // A stale manifest can be left by a process termination between an eviction
                    // and its atomic index replacement. Missing entries are repaired below.
                    continue
                }
                let values = try bodyResourceValues(url: url, sha256: entry.sha256)
                guard values.fileSize == entry.capturedCount else {
                    throw NetworkBodyStoreError.corruptIndex(reason: "body-size-mismatch")
                }
                recoveredEntries[entry.sha256] = entry
                let (candidate, overflowed) = entry.sequence.addingReportingOverflow(1)
                guard !overflowed else {
                    throw NetworkBodyStoreError.corruptIndex(reason: "sequence-overflow")
                }
                recoveredNextSequence = max(recoveredNextSequence, candidate)
            }
        }

        let bodyURLs: [URL] = try performIO(operation: "list-directory", url: directory) {
            try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        }
        let orphanedSHA256 = bodyURLs.compactMap { url -> String? in
            guard url.pathExtension == Self.bodyExtension else { return nil }
            let sha256 = url.deletingPathExtension().lastPathComponent
            return Self.isSHA256(sha256) && recoveredEntries[sha256] == nil
                ? sha256
                : nil
        }.sorted()
        for sha256 in orphanedSHA256 {
            let url = bodyURL(sha256: sha256)
            let values = try bodyResourceValues(url: url, sha256: sha256)
            guard let byteCount = values.fileSize, byteCount >= 0 else {
                throw NetworkBodyStoreError.invalidBodyFile(sha256: sha256)
            }
            let orphanedData: Data = try performIO(operation: "read-body", url: url) {
                try Data(contentsOf: url)
            }
            let actualSHA256 = Self.sha256(orphanedData)
            guard actualSHA256 == sha256 else {
                throw NetworkBodyStoreError.corruptBody(
                    sha256: sha256,
                    expectedByteCount: byteCount,
                    actualByteCount: orphanedData.count,
                    actualSHA256: actualSHA256
                )
            }
            let sequence = recoveredNextSequence
            let (incrementedSequence, overflowed) = sequence.addingReportingOverflow(1)
            guard !overflowed else {
                throw NetworkBodyStoreError.corruptIndex(reason: "sequence-overflow")
            }
            recoveredEntries[sha256] = Entry(
                sha256: sha256,
                capturedCount: byteCount,
                sequence: sequence
            )
            recoveredNextSequence = incrementedSequence
        }

        entriesBySHA256 = recoveredEntries
        nextSequence = recoveredNextSequence
        isPrepared = true
        do {
            try evictIfNeeded()
            try persistManifest()
        } catch {
            isPrepared = false
            throw error
        }
    }

    private func evictIfNeeded() throws {
        var entries = orderedEntries()
        var storedByteCount = try storedByteCount(of: entries)
        while entries.count > limits.maximumEntryCount
            || storedByteCount > limits.maximumStoredBytes
        {
            guard let victim = entries.first else {
                throw NetworkBodyStoreError.corruptIndex(reason: "eviction-underflow")
            }
            let url = bodyURL(sha256: victim.sha256)
            try performIO(operation: "evict-body", url: url) {
                try FileManager.default.removeItem(at: url)
            }
            entriesBySHA256.removeValue(forKey: victim.sha256)
            storedByteCount -= victim.capturedCount
            entries.removeFirst()
        }
    }

    private func verifyStoredBody(_ entry: Entry) throws {
        _ = try readAndVerify(entry)
    }

    private func readAndVerify(_ entry: Entry) throws -> Data {
        let url = bodyURL(sha256: entry.sha256)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw NetworkBodyStoreError.missingBody(sha256: entry.sha256)
        }
        _ = try bodyResourceValues(url: url, sha256: entry.sha256)
        let data: Data = try performIO(operation: "read-body", url: url) {
            try Data(contentsOf: url)
        }
        let actualSHA256 = Self.sha256(data)
        guard data.count == entry.capturedCount, actualSHA256 == entry.sha256 else {
            throw NetworkBodyStoreError.corruptBody(
                sha256: entry.sha256,
                expectedByteCount: entry.capturedCount,
                actualByteCount: data.count,
                actualSHA256: actualSHA256
            )
        }
        return data
    }

    private func persistManifest() throws {
        let manifest = Manifest(
            version: Self.manifestVersion,
            nextSequence: nextSequence,
            entries: orderedEntries()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(manifest)
        } catch {
            throw NetworkBodyStoreError.corruptIndex(reason: String(describing: error))
        }
        let url = directory.appendingPathComponent(Self.manifestFilename)
        try performIO(operation: "write-index", url: url) {
            try data.write(to: url, options: .atomic)
        }
    }

    private func orderedEntries() -> [Entry] {
        entriesBySHA256.values.sorted {
            ($0.sequence, $0.sha256) < ($1.sequence, $1.sha256)
        }
    }

    private func storedByteCount(of entries: [Entry]) throws -> Int {
        var total = 0
        for entry in entries {
            let (sum, overflowed) = total.addingReportingOverflow(entry.capturedCount)
            guard !overflowed else {
                throw NetworkBodyStoreError.corruptIndex(reason: "stored-byte-count-overflow")
            }
            total = sum
        }
        return total
    }

    private func bodyResourceValues(url: URL, sha256: String) throws -> URLResourceValues {
        let values: URLResourceValues = try performIO(operation: "inspect-body", url: url) {
            try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        }
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw NetworkBodyStoreError.invalidBodyFile(sha256: sha256)
        }
        return values
    }

    private func bodyURL(sha256: String) -> URL {
        directory.appendingPathComponent(sha256).appendingPathExtension(Self.bodyExtension)
    }

    private func performIO<T>(
        operation: String,
        url: URL,
        _ operationBody: () throws -> T
    ) throws -> T {
        do {
            return try operationBody()
        } catch let error as NetworkBodyStoreError {
            throw error
        } catch {
            throw NetworkBodyStoreError.io(
                operation: operation,
                path: url.path,
                description: String(describing: error)
            )
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }
}

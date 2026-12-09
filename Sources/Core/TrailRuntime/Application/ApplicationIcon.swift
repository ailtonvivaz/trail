import Crypto
import Foundation

public enum ApplicationIconLimits {
    /// The public boundary never accepts an icon large enough to become an unbounded JSON or
    /// in-memory payload. Providers must enforce this before reading or transporting the asset.
    public static let maximumPayloadBytes = 4 * 1_024 * 1_024
    public static let maximumSourceRevisionBytes = 512
    public static let maximumCacheEntries = 128
    public static let maximumCachePayloadBytes = 32 * 1_024 * 1_024
}

public enum ApplicationIconUnavailableReason: String, Codable, Sendable, Hashable {
    case applicationNotInstalled = "application_not_installed"
    case iconNotDeclared = "icon_not_declared"
    case iconAssetMissing = "icon_asset_missing"
    case iconAssetUnreadable = "icon_asset_unreadable"
    case invalidImage = "invalid_image"
    case unsupportedMediaType = "unsupported_media_type"
    case payloadTooLarge = "payload_too_large"
    case providerUnavailable = "provider_unavailable"
}

public enum ApplicationIconAvailability: Codable, Sendable, Hashable {
    case available
    case unavailable(ApplicationIconUnavailableReason)
}

public struct ApplicationIconDescriptor: Codable, Sendable, Hashable {
    public let applicationID: String
    public let availability: ApplicationIconAvailability
    public let mediaType: String?
    public let byteCount: Int
    public let sha256: String?
    public let revision: String?

    fileprivate init(
        applicationID: String,
        availability: ApplicationIconAvailability,
        mediaType: String?,
        byteCount: Int,
        sha256: String?,
        revision: String?
    ) {
        self.applicationID = applicationID
        self.availability = availability
        self.mediaType = mediaType
        self.byteCount = byteCount
        self.sha256 = sha256
        self.revision = revision
    }
}

/// Canonical, provider-neutral application icon. Bytes remain binary from provider to Client;
/// base64 is never part of the Runtime model.
public struct ApplicationIcon: Codable, Sendable, Hashable {
    public let descriptor: ApplicationIconDescriptor
    public let data: Data?

    public init(
        applicationID: String,
        mediaType: String,
        data: Data
    ) throws {
        try Self.validateApplicationID(applicationID)
        guard !data.isEmpty, data.count <= ApplicationIconLimits.maximumPayloadBytes else {
            throw TrailError(
                code: .invalidArgument,
                message: "An application icon payload must be non-empty and bounded.",
                details: [
                    .init(
                        key: "maximumBytes",
                        value: String(ApplicationIconLimits.maximumPayloadBytes)
                    ),
                ]
            )
        }

        let normalizedMediaType = mediaType
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let detectedMediaType = Self.detectedMediaType(for: data),
              detectedMediaType == normalizedMediaType
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The application icon media type does not match its bytes."
            )
        }

        let digest = Self.sha256(data)
        descriptor = ApplicationIconDescriptor(
            applicationID: applicationID,
            availability: .available,
            mediaType: normalizedMediaType,
            byteCount: data.count,
            sha256: digest,
            // The content digest is the authoritative public revision. Reinstallation with
            // identical art keeps the revision stable; any byte change invalidates it.
            revision: digest
        )
        self.data = data
    }

    public init(
        applicationID: String,
        unavailable reason: ApplicationIconUnavailableReason
    ) throws {
        try Self.validateApplicationID(applicationID)
        descriptor = ApplicationIconDescriptor(
            applicationID: applicationID,
            availability: .unavailable(reason),
            mediaType: nil,
            byteCount: 0,
            sha256: nil,
            revision: nil
        )
        data = nil
    }

    public static func detectedMediaType(for data: Data) -> String? {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return "image/png"
        }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) {
            return "image/jpeg"
        }
        if data.count >= 12,
           data.prefix(4) == Data("RIFF".utf8),
           data.dropFirst(8).prefix(4) == Data("WEBP".utf8)
        {
            return "image/webp"
        }
        return nil
    }

    private static func validateApplicationID(_ applicationID: String) throws {
        guard !applicationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application identifier must not be empty.",
                details: [.init(key: "field", value: "applicationId")]
            )
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Cache identity is deliberately distinct from the public content revision. Providers derive
/// `sourceRevision` from authoritative installed-artifact metadata before reading bytes; the
/// resulting icon then carries the SHA-256 content revision exposed across the public boundary.
public struct ApplicationIconCacheKey: Sendable, Hashable {
    public let deviceID: DeviceID
    public let applicationID: String
    public let sourceRevision: String

    public init(
        deviceID: DeviceID,
        applicationID: String,
        sourceRevision: String
    ) throws {
        guard !applicationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application icon cache identity requires an application identifier."
            )
        }
        let revisionBytes = sourceRevision.lengthOfBytes(using: .utf8)
        guard revisionBytes > 0,
              revisionBytes <= ApplicationIconLimits.maximumSourceRevisionBytes
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application icon source revision must be non-empty and bounded.",
                details: [
                    .init(
                        key: "maximumBytes",
                        value: String(ApplicationIconLimits.maximumSourceRevisionBytes)
                    ),
                ]
            )
        }
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.sourceRevision = sourceRevision
    }
}

/// Small session-local FIFO cache. A new source revision actively fences the previous entry for
/// the same device/application, while aggregate byte and entry limits prevent icon inventories
/// from growing without bound.
public struct ApplicationIconCache: Sendable {
    private struct Identity: Sendable, Hashable {
        let deviceID: DeviceID
        let applicationID: String
    }

    private let maximumEntries: Int
    private let maximumPayloadBytes: Int
    private var entries: [ApplicationIconCacheKey: ApplicationIcon] = [:]
    private var latestKeys: [Identity: ApplicationIconCacheKey] = [:]
    private var insertionOrder: [ApplicationIconCacheKey] = []
    private var storedPayloadBytes = 0

    public init(
        maximumEntries: Int = ApplicationIconLimits.maximumCacheEntries,
        maximumPayloadBytes: Int = ApplicationIconLimits.maximumCachePayloadBytes
    ) {
        precondition(maximumEntries > 0)
        precondition(maximumPayloadBytes >= ApplicationIconLimits.maximumPayloadBytes)
        self.maximumEntries = maximumEntries
        self.maximumPayloadBytes = maximumPayloadBytes
    }

    public var count: Int { entries.count }
    public var totalPayloadBytes: Int { storedPayloadBytes }

    public func value(for key: ApplicationIconCacheKey) -> ApplicationIcon? {
        entries[key]
    }

    public mutating func insert(
        _ icon: ApplicationIcon,
        for key: ApplicationIconCacheKey
    ) throws {
        guard icon.descriptor.applicationID == key.applicationID else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application icon cache key does not match its payload."
            )
        }

        let identity = Identity(deviceID: key.deviceID, applicationID: key.applicationID)
        if let previousKey = latestKeys[identity], previousKey != key {
            remove(previousKey)
        }
        if entries[key] != nil {
            remove(key)
        }

        entries[key] = icon
        latestKeys[identity] = key
        insertionOrder.append(key)
        storedPayloadBytes += icon.descriptor.byteCount
        evictToBounds()
    }

    public mutating func invalidate(deviceID: DeviceID, applicationID: String) {
        let identity = Identity(deviceID: deviceID, applicationID: applicationID)
        if let key = latestKeys[identity] {
            remove(key)
        }
    }

    public mutating func removeAll() {
        entries.removeAll(keepingCapacity: false)
        latestKeys.removeAll(keepingCapacity: false)
        insertionOrder.removeAll(keepingCapacity: false)
        storedPayloadBytes = 0
    }

    private mutating func evictToBounds() {
        while entries.count > maximumEntries || storedPayloadBytes > maximumPayloadBytes {
            guard let oldest = insertionOrder.first else { break }
            remove(oldest)
        }
    }

    private mutating func remove(_ key: ApplicationIconCacheKey) {
        insertionOrder.removeAll { $0 == key }
        guard let icon = entries.removeValue(forKey: key) else { return }
        storedPayloadBytes -= icon.descriptor.byteCount
        let identity = Identity(deviceID: key.deviceID, applicationID: key.applicationID)
        if latestKeys[identity] == key {
            latestKeys.removeValue(forKey: identity)
        }
    }
}

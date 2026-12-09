import Foundation

public enum ApplicationIconUnavailableReason: String, Codable, Hashable, Sendable, CaseIterable {
    case applicationNotInstalled = "application_not_installed"
    case iconNotDeclared = "icon_not_declared"
    case iconAssetMissing = "icon_asset_missing"
    case iconAssetUnreadable = "icon_asset_unreadable"
    case invalidImage = "invalid_image"
    case unsupportedMediaType = "unsupported_media_type"
    case payloadTooLarge = "payload_too_large"
    case providerUnavailable = "provider_unavailable"
}

public enum ApplicationIconAvailability: Codable, Hashable, Sendable {
    case available
    case unavailable(ApplicationIconUnavailableReason)
}

public struct ApplicationIconDescriptor: Codable, Hashable, Sendable {
    public let applicationID: String
    public let availability: ApplicationIconAvailability
    public let mediaType: String?
    public let byteCount: Int
    public let sha256: String?
    public let revision: String?

    public init(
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

public struct ApplicationIconResult: Sendable, Hashable {
    public let descriptor: ApplicationIconDescriptor
    public let data: Data?
    public let metadata: ResponseMetadata

    public init(
        descriptor: ApplicationIconDescriptor,
        data: Data?,
        metadata: ResponseMetadata
    ) {
        self.descriptor = descriptor
        self.data = data
        self.metadata = metadata
    }
}

/// A flat, JSON-friendly view of an icon descriptor for CLI and MCP output.
public struct ApplicationIconSummary: Codable, Hashable, Sendable {
    public let applicationID: String
    public let available: Bool
    public let unavailableReason: ApplicationIconUnavailableReason?
    public let mediaType: String?
    public let byteCount: Int
    public let sha256: String?
    public let revision: String?

    public init(_ descriptor: ApplicationIconDescriptor) {
        applicationID = descriptor.applicationID
        switch descriptor.availability {
        case .available:
            available = true
            unavailableReason = nil
        case let .unavailable(reason):
            available = false
            unavailableReason = reason
        }
        mediaType = descriptor.mediaType
        byteCount = descriptor.byteCount
        sha256 = descriptor.sha256
        revision = descriptor.revision
    }

    private enum CodingKeys: String, CodingKey {
        case applicationID = "applicationId"
        case available, unavailableReason, mediaType, byteCount, sha256, revision
    }
}

import Foundation

public struct SavedDeepLink: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let applicationID: String
    public let name: String
    public let url: URL
    public let createdAt: Date

    public init(
        id: String,
        applicationID: String,
        name: String,
        url: URL,
        createdAt: Date
    ) {
        self.id = id
        self.applicationID = applicationID
        self.name = name
        self.url = url
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, url, createdAt
        case applicationID = "applicationId"
    }
}

public struct SavedDeepLinkCollection: Codable, Hashable, Sendable {
    public let applicationID: String
    public let links: [SavedDeepLink]
    public let metadata: ResponseMetadata

    public init(applicationID: String, links: [SavedDeepLink], metadata: ResponseMetadata) {
        self.applicationID = applicationID
        self.links = links
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case links, metadata
        case applicationID = "applicationId"
    }
}

public struct SavedDeepLinkDeletion: Codable, Hashable, Sendable {
    public let applicationID: String
    public let linkID: String
    public let deleted: Bool
    public let metadata: ResponseMetadata

    public init(
        applicationID: String,
        linkID: String,
        deleted: Bool,
        metadata: ResponseMetadata
    ) {
        self.applicationID = applicationID
        self.linkID = linkID
        self.deleted = deleted
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deleted, metadata
        case applicationID = "applicationId"
        case linkID = "linkId"
    }
}

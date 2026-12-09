import Foundation

public enum SavedDeepLinkLimits {
    public static let maximumApplicationIDByteCount = 300
    public static let maximumIDByteCount = 64
    // The default display name is the URL itself, so every otherwise-valid URL must also fit here.
    public static let maximumNameByteCount = 4_096
    public static let maximumURLByteCount = 4_096
}

/// One named, application-scoped URL retained by Trail.
///
/// The URL remains a Foundation value at the public seam so every consumer executes exactly the
/// validated absolute value. Persistence and wire layers may choose their own representation.
public struct SavedDeepLink: Codable, Sendable, Hashable {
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
    ) throws {
        try SavedDeepLinkContract.validateApplicationID(applicationID)
        try SavedDeepLinkContract.validateID(id)
        try SavedDeepLinkContract.validateName(name)
        try SavedDeepLinkContract.validateURL(url)
        guard createdAt.timeIntervalSinceReferenceDate.isFinite else {
            throw SavedDeepLinkContract.invalid(field: "createdAt")
        }

        self.id = id
        self.applicationID = applicationID
        self.name = name
        self.url = url
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case applicationID = "applicationId"
        case name
        case url
        case createdAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: container.decode(String.self, forKey: .id),
            applicationID: container.decode(String.self, forKey: .applicationID),
            name: container.decode(String.self, forKey: .name),
            url: container.decode(URL.self, forKey: .url),
            createdAt: container.decode(Date.self, forKey: .createdAt)
        )
    }
}

/// Snapshot of the authoritative saved-link library for exactly one application.
public struct SavedDeepLinkCollection: Codable, Sendable, Hashable {
    public let applicationID: String
    /// Newest saved item first. Equal timestamps retain the authoritative store order.
    public let links: [SavedDeepLink]

    public init(applicationID: String, links: [SavedDeepLink]) throws {
        try SavedDeepLinkContract.validateApplicationID(applicationID)

        var seenIDs: Set<String> = []
        for link in links {
            guard link.applicationID == applicationID else {
                throw SavedDeepLinkContract.invalid(field: "links.applicationId")
            }
            guard seenIDs.insert(link.id).inserted else {
                throw SavedDeepLinkContract.invalid(field: "links.id")
            }
        }

        self.applicationID = applicationID
        self.links = links
    }

    private enum CodingKeys: String, CodingKey {
        case applicationID = "applicationId"
        case links
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            applicationID: container.decode(String.self, forKey: .applicationID),
            links: container.decode([SavedDeepLink].self, forKey: .links)
        )
    }
}

enum SavedDeepLinkContract {
    static func validateApplicationID(_ value: String) throws {
        guard canonical(value, maximumByteCount: SavedDeepLinkLimits.maximumApplicationIDByteCount),
              value.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.whitespacesAndNewlines.contains(scalar)
                      && !CharacterSet.controlCharacters.contains(scalar)
              })
        else {
            throw invalid(field: "applicationId")
        }
    }

    static func validateID(_ value: String) throws {
        guard canonical(value, maximumByteCount: SavedDeepLinkLimits.maximumIDByteCount),
              value.unicodeScalars.allSatisfy({ scalar in
                  scalar.isASCII
                      && (CharacterSet.alphanumerics.contains(scalar)
                          || scalar == "_" || scalar == "-")
              })
        else {
            throw invalid(field: "id")
        }
    }

    static func validateName(_ value: String) throws {
        guard canonical(value, maximumByteCount: SavedDeepLinkLimits.maximumNameByteCount),
              value.unicodeScalars.allSatisfy({
                  !CharacterSet.controlCharacters.contains($0)
              })
        else {
            throw invalid(field: "name")
        }
    }

    static func validateURL(_ value: URL) throws {
        let string = value.absoluteString
        guard value.baseURL == nil,
              canonical(string, maximumByteCount: SavedDeepLinkLimits.maximumURLByteCount),
              let scheme = value.scheme,
              validScheme(scheme),
              string.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.whitespacesAndNewlines.contains(scalar)
                      && !CharacterSet.controlCharacters.contains(scalar)
              })
        else {
            throw invalid(field: "url")
        }
    }

    static func invalid(field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The saved deep link is invalid.",
            details: [.init(key: "field", value: field)]
        )
    }

    private static func canonical(_ value: String, maximumByteCount: Int) -> Bool {
        !value.isEmpty
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.utf8.count <= maximumByteCount
    }

    private static func validScheme(_ value: String) -> Bool {
        guard let first = value.unicodeScalars.first,
              CharacterSet.letters.contains(first)
        else {
            return false
        }
        return value.unicodeScalars.dropFirst().allSatisfy { scalar in
            scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar)
                    || scalar == "+" || scalar == "-" || scalar == ".")
        }
    }
}

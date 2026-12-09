import Foundation

/// How an element query found its element (D8): its exact text, or the tolerant
/// fallback (trimmed, NFC, case-insensitive) accepted only when one candidate was left.
public enum ElementMatchKind: String, Codable, Hashable, Sendable, CaseIterable {
    case exact
    case tolerant
}

/// What an element wait waits for (D7).
public enum ElementWaitUntil: String, Codable, Hashable, Sendable, CaseIterable {
    case appears
    case disappears
    case actionable
    case hasText
}

/// The last state an element wait saw.
public enum ElementWaitState: String, Codable, Hashable, Sendable, CaseIterable {
    case notFound
    case ambiguous
    case offscreen
    case disabled
    case moving
    case covered
    /// Nothing matched while a system surface covers the app: the element may
    /// exist behind it. `systemOwner` names who draws it.
    case systemOverlay
    case textMismatch
    case present
    case actionable
}

public struct ElementWaitCondition: Codable, Hashable, Sendable {
    public let query: ElementQuery
    public let until: ElementWaitUntil
    /// Only for `hasText`.
    public let text: String?

    public init(query: ElementQuery, until: ElementWaitUntil, text: String? = nil) throws {
        if until == .hasText {
            guard let text,
                  !text.isEmpty,
                  text.lengthOfBytes(using: .utf8) <= InputLimits.maximumSelectorBytes,
                  text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "An element wait for text needs a non-empty text without control characters."
                )
            }
        } else if text != nil {
            throw TrailClientError(
                code: .invalidArgument,
                message: "`text` only applies to an element wait until hasText."
            )
        }
        self.query = query
        self.until = until
        self.text = text
    }

    private enum CodingKeys: String, CodingKey {
        case query, until, text
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            query: container.decode(ElementQuery.self, forKey: .query),
            until: container.decode(ElementWaitUntil.self, forKey: .until),
            text: container.decodeIfPresent(String.self, forKey: .text)
        )
    }
}

public struct ElementWaitElement: Codable, Hashable, Sendable {
    public let accessibilityIdentifier: String?
    public let label: String?
    public let title: String?
    public let value: String?
    public let role: PerceptionRole?
    public let frameInScreenPoints: ScreenRect?
    public let enabled: Bool?
    public let onScreen: Bool

    public init(
        accessibilityIdentifier: String? = nil,
        label: String? = nil,
        title: String? = nil,
        value: String? = nil,
        role: PerceptionRole? = nil,
        frameInScreenPoints: ScreenRect? = nil,
        enabled: Bool? = nil,
        onScreen: Bool
    ) {
        self.accessibilityIdentifier = accessibilityIdentifier
        self.label = label
        self.title = title
        self.value = value
        self.role = role
        self.frameInScreenPoints = frameInScreenPoints
        self.enabled = enabled
        self.onScreen = onScreen
    }
}

public struct ElementWaitOutcome: Codable, Hashable, Sendable {
    public let until: ElementWaitUntil
    public let satisfied: Bool
    public let state: ElementWaitState
    public let matchedBy: ElementMatchKind?
    public let textMatchedBy: ElementMatchKind?
    public let candidateCount: Int
    public let element: ElementWaitElement?
    public let coveredBy: String?
    public let systemOwner: String?

    public init(
        until: ElementWaitUntil,
        satisfied: Bool,
        state: ElementWaitState,
        matchedBy: ElementMatchKind? = nil,
        textMatchedBy: ElementMatchKind? = nil,
        candidateCount: Int,
        element: ElementWaitElement? = nil,
        coveredBy: String? = nil,
        systemOwner: String? = nil
    ) {
        self.until = until
        self.satisfied = satisfied
        self.state = state
        self.matchedBy = matchedBy
        self.textMatchedBy = textMatchedBy
        self.candidateCount = candidateCount
        self.element = element
        self.coveredBy = coveredBy
        self.systemOwner = systemOwner
    }
}

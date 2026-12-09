public struct TrailProductVersion: Comparable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let description: String

    public init(_ value: String) {
        description = value
    }

    public init(from decoder: any Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    private var components: [Int]? {
        let parts = description.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard part.utf8.allSatisfy({ (48...57).contains($0) }),
                  part.first != "0" || part.count == 1
            else { return nil }
            return Int(part)
        }
        return numbers.count == 3 ? numbers : nil
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.components, rhs.components) {
        case let (left?, right?): left.lexicographicallyPrecedes(right)
        case (nil, .some): true
        case (.some, nil): false
        case (nil, nil): lhs.description < rhs.description
        }
    }
}

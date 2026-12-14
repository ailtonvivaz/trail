import Foundation

/// Hides secret values in the text Trail itself writes about a plan: step summaries, messages,
/// notes and logs. The screen read back is the platform's: a secure field shows dots there.
public struct SecretMask: Sendable, Hashable {
    public static let placeholder = "••••"
    /// Longest first, so a secret that contains another is hidden whole.
    private let secrets: [String]

    public init(secrets: some Sequence<String>) {
        self.secrets = Set(secrets.filter { !$0.isEmpty }).sorted { $0.count > $1.count }
    }

    public static let none = SecretMask(secrets: [])

    public var isEmpty: Bool { secrets.isEmpty }

    public func apply(_ text: String) -> String {
        secrets.reduce(text) { $0.replacingOccurrences(of: $1, with: Self.placeholder) }
    }

    /// Whether `text` holds a secret: a value that must not leave the daemon unmasked.
    public func reveals(_ text: String) -> Bool {
        secrets.contains { text.contains($0) }
    }
}

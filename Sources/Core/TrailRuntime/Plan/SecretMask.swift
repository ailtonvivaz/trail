import Foundation

/// Hides secret values in everything a plan shows: step messages, errors echoed from the runtime,
/// stored results and logs.
public struct SecretMask: Sendable, Hashable {
    public static let placeholder = "••••"
    /// Longest first, so a secret that contains another is hidden whole.
    private let secrets: [String]

    /// Each secret is also hidden in its JSON-escaped form (`"` → `\"`, `\` → `\\`, control
    /// characters), so masking text that is already JSON (a snapshot) misses nothing.
    public init(secrets: some Sequence<String>) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var forms = Set<String>()
        for secret in secrets where !secret.isEmpty {
            forms.insert(secret)
            if let data = try? encoder.encode(secret),
               let quoted = String(data: data, encoding: .utf8),
               quoted.count >= 2
            {
                forms.insert(String(quoted.dropFirst().dropLast()))
            }
        }
        self.secrets = forms.sorted { $0.count > $1.count }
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

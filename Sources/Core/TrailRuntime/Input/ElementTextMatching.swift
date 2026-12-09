import Foundation

/// How an element query found its element: by the exact text it carries, or by the tolerant
/// fallback. Reported on the input receipt, on target errors and on element waits.
public enum ElementMatchKind: String, Codable, Sendable, Hashable, CaseIterable {
    case exact
    case tolerant
}

/// Text comparison for element queries. One rule for every surface that matches an element by its
/// text (Perception, the iOS host accessibility tree, the Android re-grounding), so the CLI, the
/// MCP and the Desktop find the same element.
///
/// Exact first, always. The tolerant form — surrounding whitespace trimmed, Unicode NFC, case
/// folded — is only a fallback for a query the exact form found nothing for, and a caller accepts
/// it only when exactly one candidate is left. Developer identifiers are never compared tolerantly.
public enum ElementTextMatching {
    /// The exact comparison every surface already used: NFC on both sides, nothing else.
    public static func exact(_ candidate: String?, _ query: String) -> Bool {
        guard let candidate else { return false }
        return candidate.precomposedStringWithCanonicalMapping
            == query.precomposedStringWithCanonicalMapping
    }

    /// Trimmed, NFC, case folded without a locale, without
    /// private-use characters. An icon font draws its glyphs from the Unicode private-use areas,
    /// and React Native puts them in the label: a production app's "Pay in installments, \u{F1A9}" (the
    /// chevron) prints as a blank, so an agent copying the visible text never matched it.
    /// A Unicode category, never a word of any language.
    public static func tolerantKey(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isPrivateUse($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    /// The Basic Multilingual Plane's private-use area and the two supplementary ones.
    static func isPrivateUse(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0xE000...0xF8FF, 0xF0000...0xFFFFD, 0x100000...0x10FFFD: true
        default: false
        }
    }

    public static func tolerant(_ candidate: String?, _ query: String) -> Bool {
        guard let candidate else { return false }
        let key = tolerantKey(query)
        // A query that is only whitespace has nothing left to compare; it never matches loosely.
        guard !key.isEmpty else { return false }
        return tolerantKey(candidate) == key
    }

    /// `exact` when any field matches exactly, else `tolerant` when any matches loosely, else nil.
    public static func match(_ fields: [String?], _ query: String) -> ElementMatchKind? {
        if fields.contains(where: { exact($0, query) }) { return .exact }
        if fields.contains(where: { tolerant($0, query) }) { return .tolerant }
        return nil
    }

    /// The error a tolerant search answers when more than one candidate is left. Only a unique
    /// tolerant match is ever acted on; the caller is told to use the exact text instead.
    public static func ambiguousTolerantMatch(
        candidateCount: Int,
        details: [TrailErrorDetail] = []
    ) -> TrailError {
        TrailError(
            code: .targetAmbiguous,
            message: """
            No element carries this exact text, and the case- and space-insensitive match found \
            more than one. Use the exact text, an accessibility identifier, or a role.
            """,
            details: details + [
                .init(key: "candidateCount", value: String(candidateCount)),
                .init(key: "matchedBy", value: ElementMatchKind.tolerant.rawValue),
            ]
        )
    }
}

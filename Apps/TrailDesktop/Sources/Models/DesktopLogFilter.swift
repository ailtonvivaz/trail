import Foundation

enum DesktopLogFilterField: String, CaseIterable, Hashable, Sendable {
    case source
    case level
    case category
    case subsystem
    case tag
    case message
}

struct DesktopLogFilterToken: Identifiable, Hashable, Sendable {
    let value: String

    init?(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        self.value = trimmed
    }

    var id: String { value.lowercased() }
}

struct DesktopLogFieldValues: Hashable, Sendable {
    private(set) var categories: Set<String> = []
    private(set) var subsystems: Set<String> = []
    private(set) var tags: Set<String> = []
    private(set) var sources: Set<DesktopLogSource> = []

    mutating func observe(_ entry: DesktopLogEntry) {
        sources.insert(entry.source)
        if let category = normalized(entry.category) { categories.insert(category) }
        if let subsystem = normalized(entry.subsystem) { subsystems.insert(subsystem) }
        if let tag = normalized(entry.tag) { tags.insert(tag) }
    }

    func values(for field: DesktopLogFilterField) -> [String] {
        switch field {
        case .source:
            DesktopLogSource.allCases.filter(sources.contains).map(\.rawValue)
        case .level:
            DesktopLogSeverity.allCases.map(\.rawValue)
        case .category:
            Array(categories)
        case .subsystem:
            Array(subsystems)
        case .tag:
            Array(tags)
        case .message:
            []
        }
    }

    private func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct DesktopLogFilter: Hashable, Sendable {
    private let fields: [DesktopLogFilterField: Set<String>]
    private let textTerms: [String]

    init(tokens: [DesktopLogFilterToken]) {
        var fields: [DesktopLogFilterField: Set<String>] = [:]
        var textTerms: [String] = []

        for token in tokens {
            if let structured = Self.structuredTerm(token.value) {
                fields[structured.field, default: []].insert(structured.value.lowercased())
            } else {
                textTerms.append(token.value.lowercased())
            }
        }

        self.fields = fields
        self.textTerms = textTerms
    }

    func matches(_ entry: DesktopLogEntry) -> Bool {
        for (field, acceptedValues) in fields {
            let value = fieldValue(field, in: entry).lowercased()
            let acceptsValue = acceptedValues.contains { expected in
                field == .level || field == .source ? value == expected : value.contains(expected)
            }
            guard acceptsValue else { return false }
        }

        guard !textTerms.isEmpty else { return true }
        let haystack = [
            entry.tag,
            entry.process,
            entry.processID.map(String.init),
            entry.message,
            entry.raw,
        ]
        .compactMap { $0 }
        .joined(separator: " ")
        .lowercased()
        return textTerms.allSatisfy(haystack.contains)
    }

    static func isCommittable(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let colon = trimmed.firstIndex(of: ":") else { return true }
        let field = trimmed[..<colon]
        let term = trimmed[trimmed.index(after: colon)...]
        guard !field.isEmpty, !term.isEmpty else { return false }
        return field.allSatisfy { character in
            character.isASCII && (character.isLetter || character == "-")
        }
    }

    private static func structuredTerm(
        _ value: String
    ) -> (field: DesktopLogFilterField, value: String)? {
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let rawField = value[..<colon].lowercased()
        let rawValue = value[value.index(after: colon)...]
        guard let field = DesktopLogFilterField(rawValue: rawField) else { return nil }
        let normalizedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedValue.isEmpty else { return nil }
        return (field, normalizedValue)
    }

    private func fieldValue(
        _ field: DesktopLogFilterField,
        in entry: DesktopLogEntry
    ) -> String {
        switch field {
        case .source:
            entry.source.rawValue
        case .level:
            entry.severity.rawValue
        case .category:
            entry.category ?? ""
        case .subsystem:
            entry.subsystem ?? ""
        case .tag:
            entry.tag ?? ""
        case .message:
            entry.message
        }
    }
}

struct DesktopLogFilterSuggestion: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case field(DesktopLogFilterField)
        case value(field: DesktopLogFilterField, value: String)
    }

    let kind: Kind
    let label: String

    var id: String { label.lowercased() }

    var fieldDraft: String? {
        guard case let .field(field) = kind else { return nil }
        return "\(field.rawValue):"
    }

    var token: DesktopLogFilterToken? {
        guard case let .value(field, value) = kind else { return nil }
        return DesktopLogFilterToken("\(field.rawValue):\(value)")
    }
}

extension DesktopLogFilterSuggestion {
    static func suggestions(
        for draft: String,
        fieldValues: DesktopLogFieldValues,
        limit: Int
    ) -> [Self] {
        precondition(limit >= 0)
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.lowercased()
        if normalized.hasPrefix("level:") {
            let prefix = normalized.dropFirst("level:".count)
            return DesktopLogSeverity.allCases
                .map(\.rawValue)
                .filter { prefix.isEmpty || $0.contains(prefix) }
                .prefix(limit)
                .map { value in
                    Self(
                        kind: .value(field: .level, value: value),
                        label: "level:\(value)"
                    )
                }
        }
        guard let colon = trimmed.firstIndex(of: ":") else {
            let prefix = trimmed.lowercased()
            return DesktopLogFilterField.allCases
                .filter { $0.rawValue.hasPrefix(prefix) }
                .prefix(limit)
                .map { field in
                    Self(kind: .field(field), label: "\(field.rawValue):")
                }
        }

        let rawField = trimmed[..<colon].lowercased()
        guard let field = DesktopLogFilterField(rawValue: rawField) else { return [] }
        let prefix = trimmed[trimmed.index(after: colon)...].lowercased()
        return fieldValues.values(for: field)
            .filter { prefix.isEmpty || $0.lowercased().contains(prefix) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .prefix(limit)
            .map { value in
                Self(
                    kind: .value(field: field, value: value),
                    label: "\(field.rawValue):\(value)"
                )
            }
    }
}

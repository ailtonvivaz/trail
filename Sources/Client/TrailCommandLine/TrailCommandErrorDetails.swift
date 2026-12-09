import TrailClient

/// Which error details the CLI prints beside the message, and how. The key rule is
/// `TrailErrorReport`'s, the same the Desktop shows and copies.
enum TrailCommandErrorDetails {
    /// Keys already rendered on their own line, or that never help a reader.
    private static let handledElsewhere: Set<String> = ["remediation"]

    /// One `  key: value` line per printable detail, in the order the producer gave them.
    static func lines(for details: [TrailErrorDetail]) -> [String] {
        TrailErrorReport.printableDetails(details, excluding: handledElsewhere)
            .map { "  \($0.key): \($0.value)" }
    }

    /// What a `confirmation_required` refusal prints: the effect, the summary of what would happen,
    /// and the way to go ahead. Nothing ran. `effect` and `summary` are producer-written (never
    /// typed text), so they are safe to print; empty when the details carry neither.
    static func confirmationLines(for details: [TrailErrorDetail]) -> [String] {
        func value(_ key: String) -> String? {
            details.first { $0.key == key }.map { compact($0.value) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        var lines: [String] = []
        if let effect = value("effect") { lines.append("  effect: \(effect)") }
        if let summary = value("summary") { lines.append("  summary: \(summary)") }
        lines.append("  Nothing ran. To go ahead, run the command again with `--confirm`.")
        return lines
    }

    private static func compact(_ value: String) -> String { TrailErrorReport.compact(value) }
}

import Foundation

/// How a perception snapshot is handed to an agent or a person (J7).
///
/// `compact` is one line per element plus a few state fields; `full` is the snapshot JSON. The
/// CLI and MCP render with the same `PerceptionCompactRenderer`, so both read alike.
public enum PerceptionFormat: String, Codable, Hashable, Sendable, CaseIterable {
    case compact
    case full
}

/// The one compact rendering of a snapshot (legacy lean render). Lines, in order: one per element
/// (`e12 button "Fazer log-in" #login [disabled]`; a system surface over the app is a
/// `window [system com.apple.springboard]` line followed by its elements), then one per off-screen
/// side (`[off-screen below] 3: "a", "b", +1`).
///
/// `eN` names element `node-N` of the snapshot: a handle to read by, not a target. Act with the
/// quoted text (`value`) or the `#identifier`.
public enum PerceptionCompactRenderer {
    public static func lines(_ snapshot: PerceptionSnapshot) -> [String] {
        var lines = snapshot.elements.map(elementLine)
        lines.append(contentsOf: (snapshot.offscreen ?? []).map(offscreenLine))
        return lines
    }

    /// State in one line: `com.app · foreground · talkBack on · loading · keyboard shown · truncated (element_budget; 12 omitted)`.
    public static func header(_ snapshot: PerceptionSnapshot) -> String {
        var parts = [snapshot.applicationID]
        if let presence = snapshot.presence {
            parts.append(presence.rawValue)
        }
        if let reader = snapshot.screenReader, reader.enabled {
            parts.append("\(reader.reader.rawValue) on")
        }
        if let readiness = snapshot.readiness, readiness != .ready {
            parts.append(readiness.rawValue)
        }
        if snapshot.keyboardVisible == true {
            parts.append("keyboard shown")
        }
        if let hint = snapshot.externalControlHint {
            parts.append(hint)
        }
        if snapshot.truncated {
            var detail: [String] = []
            if let reason = snapshot.truncationReason { detail.append(reason) }
            if snapshot.omittedElementCount > 0 { detail.append("\(snapshot.omittedElementCount) omitted") }
            parts.append(detail.isEmpty ? "truncated" : "truncated (\(detail.joined(separator: "; ")))")
        }
        return parts.joined(separator: " · ")
    }

    /// The tool result's text when the structure carries the screen: who, state and size only, so
    /// a client that shows the model both never pays for the screen twice.
    public static func summary(_ snapshot: PerceptionSnapshot) -> String {
        let count = snapshot.elements.count
        return "\(header(snapshot)) · \(count) element\(count == 1 ? "" : "s")"
    }

    /// The header and the lines, for a person reading a terminal.
    public static func text(_ snapshot: PerceptionSnapshot) -> String {
        ([header(snapshot)] + lines(snapshot)).joined(separator: "\n")
    }

    public static func elementLine(_ element: PerceptionElement) -> String {
        var line = "\(handle(element.elementID)) \(element.role.rawValue)"
        let candidates: [(String?, Bool)] = [
            (element.label, false),
            (element.title, false),
            (element.value, true),
            (element.placeholder, false),
        ]
        let shownIndex = candidates.firstIndex { nonBlank($0.0) != nil }
        if let shownIndex, let text = nonBlank(candidates[shownIndex].0) {
            line += " \(quoted(text))"
        }
        if let identifier = nonBlank(element.accessibilityIdentifier) {
            line += " #\(bare(identifier))"
        }
        // A field shows its value after its name; an empty field shows its hint.
        if shownIndex != 2, let value = nonBlank(element.value) {
            line += " = \(quoted(value))"
        } else if shownIndex != 3, shownIndex != 2, let placeholder = nonBlank(element.placeholder) {
            line += " (\(quoted(placeholder)))"
        }
        line += flags(element)
        return line
    }

    static func flags(_ element: PerceptionElement) -> String {
        var flags: [String] = []
        if let owner = nonBlank(element.systemOwner) { flags.append("system \(bare(owner))") }
        if !element.enabled { flags.append("disabled") }
        if element.focused == true { flags.append("focused") }
        if element.selected == true { flags.append("selected") }
        if element.checkable == true, let checked = element.checked {
            flags.append(checked ? "checked" : "unchecked")
        }
        if element.heading == true { flags.append("heading") }
        // Whether a tap would reach it now: past the viewport (scroll first) or under something.
        if let side = element.offscreen { flags.append("off-screen \(side.rawValue)") }
        if let cover = nonBlank(element.coveredBy) { flags.append("covered by \(bare(cover))") }
        // A scrollable container says where it can still go (Android reports it; iOS only says it scrolls).
        if element.scrollable == true {
            flags.append("scrollable")
            if element.canScrollBackward == false { flags.append("at start") }
            if element.canScrollForward == false { flags.append("at end") }
        }
        return flags.map { " [\($0)]" }.joined()
    }

    static func offscreenLine(_ hint: PerceptionOffscreenHint) -> String {
        let shown = hint.labels.map(quoted).joined(separator: ", ")
        if shown.isEmpty {
            return "[off-screen \(hint.side.rawValue)] \(hint.count)"
        }
        let more = hint.count > hint.labels.count ? ", +\(hint.count - hint.labels.count)" : ""
        return "[off-screen \(hint.side.rawValue)] \(hint.count): \(shown)\(more)"
    }

    /// `node-12` → `e12`; anything else stays as it is.
    static func handle(_ elementID: String) -> String {
        elementID.hasPrefix("node-") ? "e" + String(elementID.dropFirst("node-".count)) : elementID
    }

    /// A key shown without quotes (`#login`, a bundle ID) only when it cannot be mistaken for
    /// more of the line: anything with whitespace, a control character, a quote, a bracket or `#`
    /// goes quoted and escaped, so text an app controls can never forge another line or flag.
    static func bare(_ text: String) -> String {
        let plain = !text.isEmpty && text.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.controlCharacters.contains(scalar)
                && !"\"\\[]()#=".unicodeScalars.contains(scalar)
        }
        return plain ? text : quoted(text)
    }

    /// One line per element: quotes and line breaks are escaped, never cut here (the agent
    /// projection already cut long text with `…`).
    static func quoted(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\n")
        // Any other control character (a tab, U+2028…) is spelled out, never passed through.
        let visible = escaped.unicodeScalars.map { scalar -> String in
            guard CharacterSet.controlCharacters.contains(scalar)
                || scalar == "\u{2028}" || scalar == "\u{2029}"
            else { return String(scalar) }
            return "\\u{\(String(scalar.value, radix: 16))}"
        }.joined()
        return "\"\(visible)\""
    }

    /// The text as the element has it (a query matches it whole), or `nil` when it is blank.
    private static func nonBlank(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return text
    }
}

import TrailClient

// The text of the brief results: one verdict line, then, when the call
// waited, the screen after it rendered exactly as `trail snapshot` prints it. The facts come from
// the `*Brief` types, the same ones MCP serializes, so both surfaces say the same thing.

/// `tap performed · changed`, then the screen. With no wait (`completion: dispatch`) only the line.
func inputBriefDescription(_ receipt: ActionReceipt) -> String {
    let brief = ActionBrief(receipt)
    var parts = ["\(receipt.kind.rawValue) \(brief.outcome.rawValue)"]
    if let terminal = brief.terminal {
        parts.append(terminal.rawValue)
        if terminal != .changed, let changed = brief.changed {
            parts.append(changed ? "changed" : "unchanged")
        }
    }
    if let failure = brief.failureCode { parts.append("failure \(failure.rawValue)") }
    if let matchedBy = brief.matchedBy { parts.append("matched by \(matchedBy.rawValue)") }
    if let field = brief.field { parts.append(fieldBriefDescription(field)) }
    if let scrolled = brief.scrolled { parts.append("scrolled \(scrollMovementDescription(scrolled))") }
    if let element = brief.element { parts.append("element \(element.state.rawValue)") }
    let wait = receipt.synchronization.flatMap { $0.mode == .dispatch ? nil : $0 }
    var line = parts.joined(separator: " · ")
    if let notice = receipt.screenReader?.touchBypassNotice(driveWith: "`trail screen-reader do`") {
        line += "\n" + notice
    }
    return briefText(line: line, snapshot: wait?.terminalSnapshot)
}

/// `wait changed`, `wait settled · unchanged`, `element wait satisfied · actionable`, then the screen.
func synchronizationBriefDescription(_ result: SynchronizationResult, label: String) -> String {
    let brief = SynchronizationBrief(result)
    var parts = ["\(label) \(brief.terminal.rawValue)"]
    if brief.element == nil, brief.terminal != .changed {
        parts.append(brief.changed ? "changed" : "unchanged")
    }
    if let element = brief.element { parts.append(element.state.rawValue) }
    if let failure = brief.failureCode { parts.append("failure \(failure.rawValue)") }
    return briefText(line: parts.joined(separator: " · "), snapshot: result.terminalSnapshot)
}

/// `scrolled 3 swipes down, reached the end · element actionable`, then the screen.
func scrollBriefDescription(_ result: ScrollResult) -> String {
    let brief = ScrollBrief(result)
    var parts = ["scrolled \(scrollMovementDescription(brief.movement))"]
    if let element = brief.element { parts.append("element \(element.state.rawValue)") }
    return briefText(line: parts.joined(separator: " · "), snapshot: result.terminalSnapshot)
}

private func briefText(line: String, snapshot: PerceptionSnapshot?) -> String {
    guard let snapshot else { return line }
    return line + "\n" + PerceptionCompactRenderer.text(snapshot)
}

/// `field "123.456.789-09"`, `field secure`, `field "…" (clipped)`: what the field holds, as read.
func fieldBriefDescription(_ field: FieldBrief) -> String {
    guard let value = field.value else { return "field secure" }
    return "field \(String(reflecting: value))" + (field.clipped == true ? " (clipped)" : "")
}

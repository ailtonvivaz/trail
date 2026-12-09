import Foundation
import TrailRuntime

/// Whether an accessibility candidate is what an `ElementTarget` names. Pure; shared by the
/// simulator and the physical-device providers.
public enum IOSAccessibilityCandidateMatching {
    /// Whether `candidate` is what `target` names: the read-back of a field the Runtime grounded.
    public static func matches(_ target: ElementTarget, _ candidate: IOSAccessibilityCandidate) -> Bool {
        if let identifier = target.accessibilityIdentifier {
            guard candidate.identifier == identifier else { return false }
        }
        if let label = target.label {
            // A text field's visible text is its content (or, empty, its placeholder), not its
            // label: "fill GRU 'Florianopolis - FLN'" names the field by what it shows (PR #8).
            // Text also matches as the cut form the agent projection showed (`AgentTextClip`).
            guard AgentTextClip.matches(candidate.label, query: label) || candidate.identifier == label
                || (IOSAccessibilityFill.isTextEntry(candidate) && !candidate.secure
                    && (AgentTextClip.matches(candidate.value, query: label)
                        || AgentTextClip.matches(candidate.placeholder, query: label)))
            else { return false }
        }
        if let title = target.title {
            guard candidate.label == title else { return false }
        }
        if let text = target.text {
            guard candidate.value == text || candidate.label == text
                || candidate.placeholder == text
            else { return false }
        }
        if let role = target.role {
            guard IOSAccessibilityRoles.canonical(role: candidate.role, subrole: candidate.subrole) == role
            else { return false }
        }
        return true
    }
}

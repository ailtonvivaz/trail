import Foundation
import TrailRuntime

public enum IOSAccessibilityFill {
    public static func isTextEntry(_ candidate: IOSAccessibilityCandidate) -> Bool {
        guard candidate.role != nil else { return false }
        switch IOSAccessibilityRoles.canonical(role: candidate.role, subrole: candidate.subrole) {
        case .textField, .secureTextField, .textArea, .searchField: return true
        default: return candidate.secure
        }
    }
}

/// A directed write requires one named editor. The system keyboard, a matching frame or a
/// successful tap alone cannot establish which object will receive the mutation.
package struct IOSFieldEditor: Sendable {
    package let identifier: String
    package let role: PerceptionRole
    private let containers: [String]

    package init(target: ElementTarget, grounding: GroundedElement) throws {
        let signature = grounding.signature
        guard let id = signature.accessibilityIdentifier, !id.isEmpty,
              target.accessibilityIdentifier == id, target.ordinal == nil,
              target.role == nil || target.role == signature.role,
              [.textField, .secureTextField, .textArea, .searchField].contains(signature.role),
              !grounding.ancestors.contains(where: { $0.role == .list || $0.role == .listItem })
        else { throw Self.unidentified }
        identifier = id
        role = signature.role
        containers = grounding.ancestors.compactMap(\.accessibilityIdentifier)
    }

    package func matchesContainers(_ current: [String]) -> Bool {
        current == containers
    }

    package func matches(_ candidate: IOSAccessibilityCandidate, traits: UInt64?) -> Bool {
        let current = candidate.secure ? PerceptionRole.secureTextField : IOSAccessibilityRoles.canonical(
            role: candidate.role, subrole: candidate.subrole, traitsRaw: traits)
        return candidate.identifier == identifier && candidate.enabled == true && current == role
    }

    package static var unidentified: TrailError {
        TrailError(code: .targetNotActionable,
                   message: "Trail couldn’t verify which text field has focus. Check the field before typing.",
                   details: [.init(key: "reason", value: "focus_not_acquired")])
    }

    package static var unsupportedInsertion: TrailError {
        TrailError(code: .inputUnsupported,
                   message: "Trail can’t insert text at the selection in this iOS field. Check the focus before typing.",
                   details: [.init(key: "reason", value: "direct_insertion_unavailable")])
    }

    package static var unsupported: TrailError {
        TrailError(code: .inputUnsupported,
                   message: "Trail can’t replace the text in this field directly. Check that the field is editable.",
                   details: [.init(key: "reason", value: "direct_edit_unavailable")])
    }

    package static var uncertain: TrailError {
        TrailError(code: .actionOutcomeUnknown,
                   message: "The field may have changed. Check its value before trying again.")
    }
}

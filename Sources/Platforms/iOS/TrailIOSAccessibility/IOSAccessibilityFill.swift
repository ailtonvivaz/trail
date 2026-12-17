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

    package static var unidentified: TrailError { unidentified(nil) }

    /// `cause` names the check that never held while Trail waited for focus, so a refusal on an app
    /// nobody here can run still says where focus went.
    package static func unidentified(_ cause: IOSFocusMiss?) -> TrailError {
        var details: [TrailErrorDetail] = [.init(key: "reason", value: "focus_not_acquired")]
        if let cause { details.append(.init(key: "cause", value: cause.rawValue)) }
        return TrailError(code: .targetNotActionable,
                          message: "Trail couldn’t verify which text field has focus. Check the field before typing.",
                          details: details)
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

/// Why the object holding keyboard focus was not proven to be the requested field. Structure only:
/// a code, never the app's text.
package enum IOSFocusMiss: String, Error, Sendable, Equatable {
    /// The tree's front application is not the one the action names.
    case otherApplication = "other_application"
    /// The tree was cut short, so a second holder could be missing from it.
    case treeTruncated = "tree_truncated"
    /// No text entry element holds focus.
    case noFocusHolder = "no_focus_holder"
    /// More than one text entry element reports focus.
    case severalFocusHolders = "several_focus_holders"
    /// The requested identifier is on no element, or on more than one.
    case identifierNotUnique = "identifier_not_unique"
    /// Focus is on a text entry element other than the requested field.
    case focusOnAnotherElement = "focus_on_another_element"
    /// The element holding focus belongs to another process than the application's.
    case otherProcess = "other_process"
    /// The field sits in a list or a list row, where an identifier does not name one field.
    case insideList = "inside_list"
    /// The field's identified containers differ from the ones the target was resolved in.
    case containersDiffer = "containers_differ"
    /// The field now is another accessibility object than the one the target resolved to.
    case objectChanged = "object_changed"
    /// The element at the field's point, before the tap, is not the requested field.
    case pointOnAnotherElement = "point_on_another_element"
    /// The field lost focus, or changed, while its value was being replaced.
    case focusLost = "focus_lost"
}

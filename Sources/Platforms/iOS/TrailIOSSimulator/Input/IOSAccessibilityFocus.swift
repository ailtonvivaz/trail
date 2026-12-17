import Foundation
import TrailIOSAccessibility
import TrailRuntime

/// Keyboard focus on the accessibility path. A tap starts focus; it does not finish it. On a
/// loaded Mac the field can take well over a frame to become first responder, and keys sent
/// before that go nowhere (or to the field that had focus before).
package enum IOSAccessibilityFocus {
    /// How long a tapped field may take to take focus. Generous: a slow machine is the case.
    static let deadlineNanoseconds = IOSAccessibilityTextFocus.deadlineNanoseconds
    static let pollNanoseconds = IOSAccessibilityTextFocus.pollNanoseconds

    /// The system keyboard is on screen: the tree holds a key or the keyboard container. A key is
    /// known by its role or its `keyboardKey` trait (the host source gives keys as `AXButton`
    /// with that trait, so the trait-less surface cannot tell; the same rule as Perception's
    /// `keyboardVisible`). Structure only, never a key's label.
    static func keyboardShown(in tree: IOSAccessibilityTree) -> Bool {
        tree.nodes.contains { node in
            let role = IOSAccessibilityRoles.canonical(
                role: node.candidate.role,
                subrole: node.candidate.subrole,
                traitsRaw: node.traitsRaw
            )
            return role == .key || role == .keyboard
        }
    }

    /// Some text entry element holds keyboard focus that keys reach: it reports `AXFocused` and
    /// the keyboard is on screen. `AXFocused` alone is not enough: a web text area (WKWebView)
    /// reports it before any tap, with no keyboard, and keys typed then go to the app, not the
    /// field (measured, a production app's chat: React Native Debug read them as its dev-menu keys).
    ///
    /// The field's own `isEditing` trait counts as well: UIKit sets it only on the first responder
    /// being edited, and with VoiceOver on (or a hardware keyboard) the software keyboard is not on
    /// screen while keys still reach the field (sample Form and Focus).
    static func textFocusHolder(in tree: IOSAccessibilityTree) -> IOSAccessibilityCandidate? {
        guard tree.truncationReason == nil, case let .success(holder) = focusHolder(in: tree) else { return nil }
        return tree.nodes[holder].candidate
    }

    /// The index of the one text entry element holding focus, or why there is not exactly one.
    private static func focusHolder(in tree: IOSAccessibilityTree) -> Result<Int, IOSFocusMiss> {
        let keyboard = keyboardShown(in: tree)
        let holders = tree.nodes.indices.filter { index in
            let node = tree.nodes[index]
            return IOSAccessibilityFill.isTextEntry(node.candidate)
                && (isEditing(node.traitsRaw) || (keyboard && node.candidate.focused == true))
        }
        switch holders.count {
        case 0: return .failure(.noFocusHolder)
        case 1: return .success(holders[0])
        default: return .failure(.severalFocusHolders)
        }
    }

    package static func receiver(
        in tree: IOSAccessibilityTree, editor: IOSFieldEditor, applicationID: String
    ) -> IOSAccessibilityTreeNode? {
        try? focusReceiver(in: tree, editor: editor, applicationID: applicationID).get()
    }

    /// The node holding keyboard focus when it is the field `editor` names, or the first check
    /// that does not hold, in the order they are read.
    package static func focusReceiver(
        in tree: IOSAccessibilityTree, editor: IOSFieldEditor, applicationID: String
    ) -> Result<IOSAccessibilityTreeNode, IOSFocusMiss> {
        guard tree.rootBundleIdentifier == applicationID, let pid = tree.rootProcessID
        else { return .failure(.otherApplication) }
        guard tree.truncationReason == nil else { return .failure(.treeTruncated) }
        let holder: Int
        switch focusHolder(in: tree) {
        case let .success(index): holder = index
        case let .failure(miss): return .failure(miss)
        }
        guard tree.nodes.filter({ $0.candidate.identifier == editor.identifier }).count == 1
        else { return .failure(.identifierNotUnique) }
        let node = tree.nodes[holder]
        guard editor.matches(node.candidate, traits: node.traitsRaw) else { return .failure(.focusOnAnotherElement) }
        guard node.processID == pid else { return .failure(.otherProcess) }
        var containers: [String] = []
        var parent = node.parentIndex
        while let index = parent {
            guard tree.nodes.indices.contains(index) else { return .failure(.treeTruncated) }
            let ancestor = tree.nodes[index]
            let role = IOSAccessibilityRoles.canonical(
                role: ancestor.candidate.role, subrole: ancestor.candidate.subrole, traitsRaw: ancestor.traitsRaw)
            guard role != .list, role != .listItem else { return .failure(.insideList) }
            // An empty identifier is none, as the snapshot the target was resolved in reads it
            // (React Native gives some views an empty one).
            if role != .application, role != .window, let identifier = ancestor.candidate.identifier,
               !identifier.isEmpty {
                containers.append(identifier)
            }
            parent = ancestor.parentIndex
        }
        guard editor.matchesContainers(containers) else { return .failure(.containersDiffer) }
        return .success(node)
    }

    /// `UIAccessibilityTraitIsEditing`, bit 21 (`AccessibilityTraitVocabulary`).
    static func isEditing(_ traitsRaw: UInt64?) -> Bool {
        IOSAccessibilityTextFocus.isEditing(traitsRaw)
    }

    /// The tap is needed only when the field does not have focus yet. Tapping a field that
    /// already has it opens the edit menu, and the next key only dismisses the menu (measured
    /// `type "ab"` wrote "b", every time). Focus counts only with the keyboard on
    /// screen (`textFocusHolder`).
    static func needsTap(_ candidate: IOSAccessibilityCandidate, keyboardShown: Bool) -> Bool {
        IOSAccessibilityTextFocus.needsTap(candidate, keyboardShown: keyboardShown)
    }
}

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
        let keyboard = keyboardShown(in: tree)
        guard tree.truncationReason == nil else { return nil }
        let holders = tree.nodes.filter { node in
            IOSAccessibilityFill.isTextEntry(node.candidate)
                && (isEditing(node.traitsRaw) || (keyboard && node.candidate.focused == true))
        }
        return holders.count == 1 ? holders[0].candidate : nil
    }

    package static func receiver(
        in tree: IOSAccessibilityTree, editor: IOSFieldEditor, applicationID: String
    ) -> IOSAccessibilityTreeNode? {
        guard tree.rootBundleIdentifier == applicationID, let pid = tree.rootProcessID,
              let holder = textFocusHolder(in: tree),
              tree.nodes.filter({ $0.candidate.identifier == editor.identifier }).count == 1,
              let node = tree.nodes.first(where: { $0.candidate == holder }),
              node.processID == pid, editor.matches(holder, traits: node.traitsRaw)
        else { return nil }
        var containers: [String] = []
        var parent = node.parentIndex
        while let index = parent {
            guard tree.nodes.indices.contains(index) else { return nil }
            let ancestor = tree.nodes[index]
            let role = IOSAccessibilityRoles.canonical(
                role: ancestor.candidate.role, subrole: ancestor.candidate.subrole, traitsRaw: ancestor.traitsRaw)
            guard role != .list, role != .listItem else { return nil }
            if role != .application, role != .window, let identifier = ancestor.candidate.identifier {
                containers.append(identifier)
            }
            parent = ancestor.parentIndex
        }
        guard editor.matchesContainers(containers) else { return nil }
        return node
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

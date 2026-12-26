//! Keyboard focus on the accessibility path. A tap starts focus; it does not finish it. On a loaded
//! Mac the field can take well over a frame to become first responder, and keys sent before that go
//! nowhere (or to the field that had focus before).

use trail_ios_shared::{
    IosAccessibilityCandidate, IosAccessibilityFill, IosAccessibilityRoles, IosAccessibilityTextFocus, IosFieldEditor,
    IosFocusMiss,
};
use trail_runtime::PerceptionRole;

use crate::perception_tree::{IosAccessibilityTree, IosAccessibilityTreeNode};

pub struct IosAccessibilityFocus;

fn role_of(node: &IosAccessibilityTreeNode) -> PerceptionRole {
    IosAccessibilityRoles::canonical(node.candidate.role.as_deref(), node.candidate.subrole.as_deref(), node.traits_raw)
}

impl IosAccessibilityFocus {
    /// The system keyboard is on screen: the tree holds a key or the keyboard container. A key is
    /// known by its role or its `keyboardKey` trait (the host source gives keys as `AXButton` with
    /// that trait, so the trait-less surface cannot tell; the same rule as Perception's
    /// `keyboard_visible`). Structure only, never a key's label.
    pub fn keyboard_shown(tree: &IosAccessibilityTree) -> bool {
        tree.nodes.iter().any(|node| matches!(role_of(node), PerceptionRole::Key | PerceptionRole::Keyboard))
    }

    /// Some text entry element holds keyboard focus that keys reach: it reports `AXFocused` and the
    /// keyboard is on screen. `AXFocused` alone is not enough: a web text area (WKWebView) reports it
    /// before any tap, with no keyboard, and keys typed then go to the app, not the field (measured,
    /// a production app's chat: React Native Debug read them as its dev-menu keys).
    ///
    /// The field's own `isEditing` trait counts as well: UIKit sets it only on the first responder
    /// being edited, and with VoiceOver on (or a hardware keyboard) the software keyboard is not on
    /// screen while keys still reach the field (sample Form and Focus).
    pub fn text_focus_holder(tree: &IosAccessibilityTree) -> Option<&IosAccessibilityCandidate> {
        if tree.truncation_reason.is_some() {
            return None;
        }
        Self::focus_holder(tree).ok().map(|holder| &tree.nodes[holder].candidate)
    }

    /// The index of the one text entry element holding focus, or why there is not exactly one.
    fn focus_holder(tree: &IosAccessibilityTree) -> Result<usize, IosFocusMiss> {
        let keyboard = Self::keyboard_shown(tree);
        let mut holders = tree.nodes.iter().enumerate().filter(|(_, node)| {
            IosAccessibilityFill::is_text_entry(&node.candidate)
                && (Self::is_editing(node.traits_raw) || (keyboard && node.candidate.focused == Some(true)))
        });
        match (holders.next(), holders.next()) {
            (None, _) => Err(IosFocusMiss::NoFocusHolder),
            (Some((holder, _)), None) => Ok(holder),
            _ => Err(IosFocusMiss::SeveralFocusHolders),
        }
    }

    pub fn receiver<'a>(
        tree: &'a IosAccessibilityTree,
        editor: &IosFieldEditor,
        application_id: &str,
    ) -> Option<&'a IosAccessibilityTreeNode> {
        Self::focus_receiver(tree, editor, application_id).ok()
    }

    /// The node holding keyboard focus when it is the field `editor` names, or the first check that
    /// does not hold, in the order they are read.
    pub fn focus_receiver<'a>(
        tree: &'a IosAccessibilityTree,
        editor: &IosFieldEditor,
        application_id: &str,
    ) -> Result<&'a IosAccessibilityTreeNode, IosFocusMiss> {
        let pid = match (tree.root_bundle_identifier.as_deref(), tree.root_process_id) {
            (Some(bundle), Some(pid)) if bundle == application_id => pid,
            _ => return Err(IosFocusMiss::OtherApplication),
        };
        if tree.truncation_reason.is_some() {
            return Err(IosFocusMiss::TreeTruncated);
        }
        let holder = Self::focus_holder(tree)?;
        let named = tree
            .nodes
            .iter()
            .filter(|node| node.candidate.identifier.as_deref() == Some(editor.identifier.as_str()))
            .count();
        if named != 1 {
            return Err(IosFocusMiss::IdentifierNotUnique);
        }
        let node = &tree.nodes[holder];
        if !editor.matches(&node.candidate, node.traits_raw) {
            return Err(IosFocusMiss::FocusOnAnotherElement);
        }
        if node.process_id != Some(pid) {
            return Err(IosFocusMiss::OtherProcess);
        }
        let mut containers = Vec::new();
        let mut parent = node.parent_index;
        // A chain longer than the tree would be a cycle.
        for _ in 0..=tree.nodes.len() {
            let Some(index) = parent else {
                return if editor.matches_containers(&containers) {
                    Ok(node)
                } else {
                    Err(IosFocusMiss::ContainersDiffer)
                };
            };
            let ancestor = tree.nodes.get(index).ok_or(IosFocusMiss::TreeTruncated)?;
            let role = role_of(ancestor);
            if matches!(role, PerceptionRole::List | PerceptionRole::ListItem) {
                return Err(IosFocusMiss::InsideList);
            }
            // An empty identifier is none, as the snapshot the target was resolved in reads it
            // (React Native gives some views an empty one).
            if !matches!(role, PerceptionRole::Application | PerceptionRole::Window)
                && let Some(identifier) = ancestor.candidate.identifier.as_ref().filter(|id| !id.is_empty())
            {
                containers.push(identifier.clone());
            }
            parent = ancestor.parent_index;
        }
        Err(IosFocusMiss::TreeTruncated)
    }

    /// `UIAccessibilityTraitIsEditing`, bit 21 (`AccessibilityTraitVocabulary`).
    pub fn is_editing(traits_raw: Option<u64>) -> bool {
        IosAccessibilityTextFocus::is_editing(traits_raw)
    }

    /// The tap is needed only when the field does not have focus yet. Tapping a field that already
    /// has it opens the edit menu, and the next key only dismisses the menu (measured `type "ab"`
    /// wrote "b", every time). Focus counts only with the keyboard on screen (`text_focus_holder`).
    pub fn needs_tap(candidate: &IosAccessibilityCandidate, keyboard_shown: bool) -> bool {
        IosAccessibilityTextFocus::needs_tap(candidate, keyboard_shown)
    }
}

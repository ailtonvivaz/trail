//! Turns one host accessibility read into the platform observation the Runtime builds a
//! `PerceptionSnapshot` from. Pure: every rule here was measured.

use std::collections::{HashMap, HashSet};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_shared::{IosAccessibilityFill, IosAccessibilityRoles};
use trail_runtime::{
    PerceptionRole, PlatformPerceptionNode, PlatformPerceptionObservation, ScreenRect, perception_limits,
};
use unicode_segmentation::UnicodeSegmentation;

use crate::perception_tree::{IosAccessibilityTree, IosAccessibilityTreeNode};
use crate::process_identity::IosSimulatorProcessIdentity;

pub struct IosAccessibilityPerceptionMapper;

fn role_of(node: &IosAccessibilityTreeNode) -> PerceptionRole {
    IosAccessibilityRoles::canonical(node.candidate.role.as_deref(), node.candidate.subrole.as_deref(), node.traits_raw)
}

fn preorder_broken() -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, "The iOS accessibility tree is not in preorder.")
}

impl IosAccessibilityPerceptionMapper {
    pub fn observation(
        tree: &IosAccessibilityTree,
        application_id: &str,
    ) -> TrailResult<PlatformPerceptionObservation> {
        let root = tree.nodes.first().filter(|root| root.parent_index.is_none()).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS accessibility tree has no root application.",
            )
            .retryable(true)
        })?;
        // Nodes of another application sit in the app's area but are not the app: the status bar
        // (SpringBoard), found by the hit-test recovery. Its clock would change the fingerprint
        // every minute. A node goes with its subtree, so preorder stays intact. Another *process* is
        // not another application: a WKWebView's content lives in WebKit's WebContent service, which
        // runs no app (a production app's payment screen: dropping it by process id hid every web
        // element the accessibility tree showed). The owner rule is the tree's: a node with no
        // application of its own is the app's.
        let root_application = tree.root_bundle_identifier.as_ref().or(root.application_id.as_ref());
        let mut dropped = HashSet::new();
        let mut new_index = HashMap::new();
        let mut kept: Vec<&IosAccessibilityTreeNode> = Vec::new();
        for node in &tree.nodes {
            if node.parent_index.is_some_and(|parent| dropped.contains(&parent))
                || node.application_id.as_ref().or(root_application) != root_application
            {
                dropped.insert(node.index);
                continue;
            }
            new_index.insert(node.index, kept.len());
            kept.push(node);
        }

        let mut text_clipped = false;
        let mut keyboard_visible = false;
        let keyboard = Self::keyboard_container(
            &kept,
            |node| node.parent_index.and_then(|parent| new_index.get(&parent).copied()),
            tree.geometry.viewport_in_screen_points,
        );
        let placeholders = keyboard.map(|keyboard| Self::keyboard_placeholders(&kept, keyboard)).unwrap_or_default();
        let mut nodes = Vec::with_capacity(kept.len());
        for (offset, node) in kept.iter().enumerate() {
            let candidate = &node.candidate;
            let role = if candidate.secure {
                PerceptionRole::SecureTextField
            } else if Some(offset) == keyboard || placeholders.contains(&offset) {
                PerceptionRole::Keyboard
            } else {
                role_of(node)
            };
            if matches!(role, PerceptionRole::Key | PerceptionRole::Keyboard) {
                keyboard_visible = true;
            }
            let is_text = IosAccessibilityFill::is_text_entry(candidate);
            let parent = match node.parent_index {
                Some(parent) => Some(*new_index.get(&parent).ok_or_else(preorder_broken)?),
                None => None,
            };
            let frame = match candidate.frame_in_screen_points {
                Some(frame) => frame,
                None => ScreenRect::new(0.0, 0.0, 0.0, 0.0)?,
            };
            let mut mapped = PlatformPerceptionNode::new(
                offset,
                parent,
                role,
                candidate.role.as_deref().filter(|role| !role.is_empty()).unwrap_or("AXUnknown"),
                frame,
                // UIKit answers AXEnabled for every real element; an absent one is synthetic.
                candidate.enabled.unwrap_or(true),
            );
            mapped.accessibility_identifier = clip(candidate.identifier.as_deref(), &mut text_clipped);
            mapped.label = clip(candidate.label.as_deref(), &mut text_clipped);
            if role != PerceptionRole::SecureTextField {
                mapped.value = clip(candidate.value.as_deref(), &mut text_clipped);
            }
            mapped.placeholder = clip(candidate.placeholder.as_deref(), &mut text_clipped);
            // `AXFocused` proves keyboard focus on a text field; on any other role it is not known
            // to mean anything, so it is not reported.
            mapped.focused = is_text.then(|| candidate.focused.unwrap_or(false));
            mapped.selected = node.selected;
            mapped.heading = node.heading;
            mapped.checkable = node.checkable;
            mapped.checked = node.checked;
            // The host tree names a scroll container (`AXScrollArea`) but never whether it can move
            // further; `can_scroll_*` stay unobserved and the scroll reads the end from an unchanged
            // container instead.
            mapped.scrollable = (candidate.role.as_deref() == Some("AXScrollArea")).then_some(true);
            mapped.activation_point_in_screen_points = candidate.activation_point_in_screen_points;
            nodes.push(mapped.normalized());
        }

        Self::require_requested_application(tree, application_id)?;
        if let Some(owner) = Self::system_surface_owner(tree, &nodes, application_id)?
            && let Some(first) = nodes.first_mut()
        {
            // The surface over the app is a system window, as Android reports its dialogs: its
            // elements are ordinary elements the agent reads and targets. An application root
            // reports no frame of its own; the window spans the screen.
            first.role = PerceptionRole::Window;
            if first.frame_in_screen_points.is_empty() {
                first.frame_in_screen_points = tree.geometry.viewport_in_screen_points;
            }
            first.system_owner = Some(owner.to_owned());
            *first = first.clone().normalized();
        }

        let truncation_reason = match (&tree.truncation_reason, text_clipped) {
            (Some(reason), true) => Some(format!("{reason},text_limit")),
            (Some(reason), false) => Some(reason.clone()),
            (None, true) => Some("text_limit".to_owned()),
            (None, false) => None,
        };
        let mut observation = PlatformPerceptionObservation::new(application_id, tree.geometry, nodes);
        observation.external_control = tree.external_control;
        observation.truncated = truncation_reason.is_some();
        observation.truncation_reason = truncation_reason;
        observation.keyboard_visible = Some(keyboard_visible);
        Ok(observation)
    }

    /// Where the software keyboard is drawn in an automation read (the named keyboard, else
    /// `keyboard_container`), or `None` with no system keyboard up. The screen reader's tree hangs
    /// the keyboard's unnamed parts loose beside its keys; this frame is what tells them from the
    /// app's content there.
    pub fn keyboard_frame(tree: &IosAccessibilityTree) -> Option<ScreenRect> {
        // A read that names the keyboard (`AXKeyboard`) gives its frame directly.
        if let Some(named) = tree.nodes.iter().find(|node| role_of(node) == PerceptionRole::Keyboard) {
            return named.candidate.frame_in_screen_points;
        }
        let mut position = HashMap::new();
        for (offset, node) in tree.nodes.iter().enumerate() {
            position.entry(node.index).or_insert(offset);
        }
        let nodes: Vec<&IosAccessibilityTreeNode> = tree.nodes.iter().collect();
        let keyboard = Self::keyboard_container(
            &nodes,
            |node| node.parent_index.and_then(|parent| position.get(&parent).copied()),
            tree.geometry.viewport_in_screen_points,
        )?;
        nodes[keyboard].candidate.frame_in_screen_points
    }

    /// The element that is the software keyboard, as a position in `nodes`, when the tree names none
    /// (`AXKeyboard`). The automation read vends the keyboard as plain groups around its keys (the
    /// suggestion bar, the layout, the dictation row), iOS 27.2: the container is the keys' nearest
    /// common ancestor, widened up while the ancestor is not the whole screen, so the bar above the
    /// keys joins it, and it must reach the screen's bottom. Keys only, by trait and geometry: never
    /// by an identifier or a label's wording.
    fn keyboard_container(
        nodes: &[&IosAccessibilityTreeNode],
        parent: impl Fn(&IosAccessibilityTreeNode) -> Option<usize>,
        viewport: ScreenRect,
    ) -> Option<usize> {
        // The system keyboard is up for a focused text field; keys with none focused are the app's
        // own keypad (a PIN pad at the bottom carries the keyboardKey trait too).
        nodes.iter().find(|node| {
            IosAccessibilityFill::is_text_entry(&node.candidate) && node.candidate.focused == Some(true)
        })?;
        let mut key_paths: Vec<Vec<usize>> = Vec::new();
        for node in nodes {
            match role_of(node) {
                PerceptionRole::Keyboard => return None,
                PerceptionRole::Key => {}
                _ => continue,
            }
            let mut path = Vec::new();
            let mut cursor = parent(node);
            while let Some(current) = cursor {
                if current >= nodes.len() || path.len() > nodes.len() {
                    break;
                }
                path.push(current);
                cursor = parent(nodes[current]);
            }
            path.reverse();
            key_paths.push(path);
        }
        let mut paths = key_paths.into_iter();
        let mut common = paths.next()?;
        for path in paths {
            let shared = common.iter().zip(&path).take_while(|(a, b)| a == b).count();
            common.truncate(shared);
        }
        // `common` runs root first; the deepest entry is the nearest common ancestor.
        let whole_screen = viewport.height * 0.75;
        let mut container = None;
        for &position in common.iter().rev() {
            let node = nodes[position];
            match node.candidate.frame_in_screen_points {
                Some(frame) if node.parent_index.is_some() && frame.height < whole_screen => {
                    container = Some(position);
                }
                _ => break,
            }
        }
        // The system keyboard rises from the screen's bottom; an app's own keypad (a PIN pad) drawn
        // above it is not the keyboard.
        let container = container?;
        let frame = nodes[container].candidate.frame_in_screen_points?;
        ((frame.y + frame.height - (viewport.y + viewport.height)).abs() <= 2.0).then_some(container)
    }

    /// Empty groups the app's own hierarchy holds where the keyboard is drawn: UIKit leaves a
    /// childless, unlabelled `inputView` with the keyboard's exact frame in another branch
    /// (measured, iOS 27.2). They are the keyboard's place, not content.
    fn keyboard_placeholders(nodes: &[&IosAccessibilityTreeNode], keyboard: usize) -> HashSet<usize> {
        let Some(frame) = nodes[keyboard].candidate.frame_in_screen_points else { return HashSet::new() };
        let parents: HashSet<usize> = nodes.iter().filter_map(|node| node.parent_index).collect();
        nodes
            .iter()
            .enumerate()
            .filter(|(offset, node)| {
                *offset != keyboard
                    && !parents.contains(&node.index)
                    && node.candidate.label.as_deref().unwrap_or_default().is_empty()
                    && node.candidate.role.as_deref() == Some("AXGroup")
                    && node.candidate.frame_in_screen_points.is_some_and(|other| {
                        (other.x - frame.x).abs() <= 1.0
                            && (other.y - frame.y).abs() <= 1.0
                            && (other.width - frame.width).abs() <= 1.0
                            && (other.height - frame.height).abs() <= 1.0
                    })
            })
            .map(|(offset, _)| offset)
            .collect()
    }

    /// Refuses the tree of another application. For a few seconds after one app replaces another in
    /// front, the frontmost accessibility application is still the one that left (measured, iOS
    /// 27.2): its elements would be read, and tapped, as the requested app's. SpringBoard has its
    /// own rule (`system_surface_owner`), and a view service at the root is taken as the app it
    /// draws in.
    fn require_requested_application(tree: &IosAccessibilityTree, application_id: &str) -> TrailResult<()> {
        match tree.root_bundle_identifier.as_deref() {
            Some(owner)
                if owner != application_id
                    && owner != IosSimulatorProcessIdentity::SPRING_BOARD_BUNDLE_IDENTIFIER
                    && !tree.root_is_view_service =>
            {
                Err(TrailError::new(
                    TrailErrorCode::ApplicationNotForeground,
                    "The screen still answers for another application, not the requested one.",
                )
                .retryable(true)
                .detail("expected", application_id)
                .detail("observed", owner))
            }
            _ => Ok(()),
        }
    }

    /// With a system alert up, the frontmost accessibility application is SpringBoard and its tree
    /// is the alert (measured, notification request, iOS 26.2). The app underneath cannot be read
    /// until the agent acts on it. SpringBoard in front with no button is not drawn over the app
    /// (Home, App Library): the app is simply not in front. Nor is the Home screen: its icons are
    /// buttons too, but each one's identifier is its own name (identifier equals label). An alert's
    /// buttons carry no identifier (notification request, iOS 26.2) or one that is not their label
    /// (camera permission, iOS 27.2: `kTCCServiceCamera-allow-button` on "Permitir"); an alert also
    /// says something (a text). Structure only, never a label's wording. Returns the surface's
    /// owner, or `None` when the tree is the requested application's.
    fn system_surface_owner(
        tree: &IosAccessibilityTree,
        nodes: &[PlatformPerceptionNode],
        application_id: &str,
    ) -> TrailResult<Option<&'static str>> {
        let owner = IosSimulatorProcessIdentity::SPRING_BOARD_BUNDLE_IDENTIFIER;
        if tree.root_bundle_identifier.as_deref() != Some(owner) || application_id == owner {
            return Ok(None);
        }
        let has_alert_button = nodes.iter().any(|node| {
            node.role == PerceptionRole::Button
                && node.enabled
                && node.label.is_some()
                && (node.accessibility_identifier.is_none() || node.accessibility_identifier != node.label)
        });
        let says_something = nodes.iter().any(|node| node.role == PerceptionRole::Text && node.label.is_some());
        if !(has_alert_button && says_something) {
            return Err(TrailError::new(
                TrailErrorCode::ApplicationNotForeground,
                "SpringBoard is in front of the requested application.",
            )
            // Right after a launch the read may still be SpringBoard's for a few seconds.
            .retryable(true)
            .detail("expected", application_id)
            .detail("observed", owner));
        }
        Ok(Some(owner))
    }
}

/// Bounds a field to Perception's per-field limit on a character boundary; empty is absent.
fn clip(text: Option<&str>, clipped: &mut bool) -> Option<String> {
    let text = text.filter(|text| !text.is_empty())?;
    let limit = perception_limits::MAXIMUM_TEXT_BYTES;
    if text.len() <= limit {
        return Some(text.to_owned());
    }
    *clipped = true;
    let end = text
        .grapheme_indices(true)
        .map(|(start, character)| start + character.len())
        .take_while(|end| *end <= limit)
        .last()
        .unwrap_or(0);
    Some(text[..end].to_owned())
}

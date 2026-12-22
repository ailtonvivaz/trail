//! The identity of an element and the fingerprint of a snapshot's meaning.
//!
//! Both are SHA-256 over a sequence of optional fields: each field is its UTF-8 length as a
//! big-endian `u64` followed by the bytes, and an absent field is `u64::MAX`. Lowercase hex.

use std::collections::HashMap;
use std::fmt::Write as _;

use sha2::{Digest, Sha256};

use crate::perception::{PerceptionElement, PerceptionRole, PlatformPerceptionNode};
use crate::screen::ScreenGeometry;
use crate::text::{composed, non_blank};

pub struct SemanticFingerprint;

impl SemanticFingerprint {
    pub fn stable_id(fields: &[Option<&str>]) -> String {
        let mut hasher = Sha256::new();
        for field in fields {
            append(&mut hasher, *field);
        }
        format!("stable-{}", hex(hasher))
    }

    /// The fingerprint of what a snapshot means: the screen and each element's content, place and
    /// state.
    pub fn snapshot(
        application_id: &str,
        geometry: &ScreenGeometry,
        elements: &[PerceptionElement],
    ) -> String {
        let mut hasher = Sha256::new();
        let viewport = geometry.viewport_in_screen_points;
        let pixels = geometry.pixel_size;
        let mut field = |value: Option<&str>| append(&mut hasher, value);
        field(Some(application_id));
        for value in [viewport.x, viewport.y, viewport.width, viewport.height] {
            field(Some(&quantized(value)));
        }
        field(Some(&scale(geometry.scale)));
        field(Some(geometry.orientation.as_str()));
        field(geometry.device_physical_orientation.map(|o| o.as_str()));
        field(pixels.map(|p| p.width.to_string()).as_deref());
        field(pixels.map(|p| p.height.to_string()).as_deref());
        if let Some(display) = geometry.display {
            // A posture change lights another panel: the same tree there is a different screen.
            field(Some(&display.identifier.to_string()));
            field(display.posture.map(|p| p.as_str()));
            field(Some(&display.content_rotation.to_string()));
        }
        let flag = |value: bool| if value { "1" } else { "0" };
        for element in elements {
            // `checked` is state, like `selected`: a tap on a switch whose platform reports only the
            // check state (Android) changes nothing else, and a completion that cannot see it times
            // out on an action that worked. `heading`/`checkable` describe what the element is,
            // never what it is doing, so they stay out.
            let frame = element.frame_in_screen_points;
            field(Some(&element.stable_id));
            field(Some(&element.depth.to_string()));
            field(Some(element.role.as_str()));
            field(Some(&element.platform_role));
            field(element.accessibility_identifier.as_deref());
            field(element.label.as_deref());
            field(element.title.as_deref());
            field(element.value.as_deref());
            field(element.placeholder.as_deref());
            for value in [frame.x, frame.y, frame.width, frame.height] {
                field(Some(&quantized(value)));
            }
            field(Some(flag(element.enabled)));
            field(element.focused.map(flag));
            field(element.selected.map(flag));
            field(element.checked.map(flag));
        }
        hex(hasher)
    }
}

fn append(hasher: &mut Sha256, field: Option<&str>) {
    match field {
        Some(value) => {
            hasher.update((value.len() as u64).to_be_bytes());
            hasher.update(value.as_bytes());
        }
        None => hasher.update(u64::MAX.to_be_bytes()),
    }
}

fn hex(hasher: Sha256) -> String {
    hasher.finalize().iter().fold(String::with_capacity(64), |mut out, byte| {
        // Writing to a String cannot fail.
        let _ = write!(out, "{byte:02x}");
        out
    })
}

/// Half points: finer movement is not a change.
fn quantized(value: f64) -> String {
    ((value * 2.0).round() as i64).to_string()
}

/// The scale always carries a fraction (`3.0`, `2.625`).
fn scale(value: f64) -> String {
    format!("{value:?}")
}

#[derive(Clone, PartialEq, Eq, Hash)]
struct SiblingKey {
    parent_index: Option<usize>,
    role: PerceptionRole,
    identifier: Option<String>,
}

impl SiblingKey {
    fn of(node: &PlatformPerceptionNode) -> Self {
        Self {
            parent_index: node.parent_index,
            role: node.role,
            // Canonically equivalent identifiers are one identifier.
            identifier: identifier(node).map(composed),
        }
    }
}

fn identifier(node: &PlatformPerceptionNode) -> Option<&str> {
    node.accessibility_identifier.as_deref().and_then(non_blank)
}

/// Gives each node, in preorder, the identity that survives a new read of the same screen: its
/// parent's identity, role and identifier, plus an ordinal among siblings only when those do not
/// tell it apart.
pub struct StableIdentityContext {
    duplicate_counts: HashMap<SiblingKey, usize>,
    ordinals: HashMap<SiblingKey, usize>,
}

impl StableIdentityContext {
    pub fn new(nodes: &[PlatformPerceptionNode]) -> Self {
        let mut duplicate_counts = HashMap::new();
        for node in nodes {
            *duplicate_counts.entry(SiblingKey::of(node)).or_insert(0) += 1;
        }
        Self {
            duplicate_counts,
            ordinals: HashMap::new(),
        }
    }

    pub fn stable_id(
        &mut self,
        node: &PlatformPerceptionNode,
        parent_stable_id: Option<&str>,
    ) -> String {
        let key = SiblingKey::of(node);
        let duplicated = self.duplicate_counts.get(&key).copied().unwrap_or(0) > 1;
        let slot = self.ordinals.entry(key).or_insert(0);
        let ordinal = *slot;
        *slot += 1;
        let identifier = identifier(node);
        let ordinal = (identifier.is_none() || duplicated).then(|| ordinal.to_string());
        SemanticFingerprint::stable_id(&[
            parent_stable_id,
            Some(node.role.as_str()),
            identifier,
            ordinal.as_deref(),
        ])
    }
}

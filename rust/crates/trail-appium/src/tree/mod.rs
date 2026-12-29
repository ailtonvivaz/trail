//! The two drivers' XML page sources as the tree every Trail tool reads, with the same roles,
//! identifiers and texts as the local readers of each platform.

mod android;
mod ios;
mod xml;

pub(crate) use android::android_tree;
pub(crate) use android::{front_package, shows_keyboard};
pub(crate) use ios::{SPRINGBOARD, has_alert, has_keyboard, ios_tree};
pub(crate) use xml::XmlElement;

use trail_runtime::PlatformPerceptionNode;

/// The nodes in preorder, stopping at the limit a tree may have.
#[derive(Default)]
pub(crate) struct Nodes {
    pub(crate) nodes: Vec<PlatformPerceptionNode>,
    pub(crate) truncated: bool,
}

impl Nodes {
    fn push(&mut self, node: PlatformPerceptionNode) -> Option<usize> {
        if self.nodes.len() >= trail_runtime::perception_limits::MAXIMUM_NODES {
            self.truncated = true;
            return None;
        }
        self.nodes.push(node.normalized());
        Some(self.nodes.len() - 1)
    }
}

/// A non-empty text within the limit of one field.
fn text(value: Option<&str>) -> Option<String> {
    let value = value.filter(|value| !value.is_empty())?;
    let mut end = value.len().min(trail_runtime::perception_limits::MAXIMUM_TEXT_BYTES);
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    Some(value[..end].to_owned())
}

fn platform_role(value: &str, fallback: &str) -> String {
    let value = value.trim();
    let value = if value.is_empty() { fallback } else { value };
    let mut end = value.len().min(trail_runtime::perception_limits::MAXIMUM_PLATFORM_ROLE_BYTES);
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    value[..end].to_owned()
}

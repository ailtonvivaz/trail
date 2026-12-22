//! Shared fixtures of the accessibility tree tests.

#![allow(dead_code)]

use trail_runtime::{ScreenGeometry, ScreenRect};
use trail_tools::{AccessibilityNode, AccessibilityNodeInit, AccessibilityTreeElement};

pub fn init(index: usize, parent: Option<usize>, depth: usize, role: &str) -> AccessibilityNodeInit {
    AccessibilityNodeInit {
        index,
        parent_index: parent,
        depth,
        role: Some(role.to_owned()),
        ..AccessibilityNodeInit::default()
    }
}

pub fn text(value: &str) -> Option<String> {
    Some(value.to_owned())
}

pub fn rect(x: f64, y: f64, width: f64, height: f64) -> ScreenRect {
    ScreenRect::new(x, y, width, height).unwrap()
}

pub fn node(init: AccessibilityNodeInit) -> AccessibilityNode {
    AccessibilityNode::new(init).unwrap()
}

pub fn geometry(width: f64, height: f64, scale: f64) -> ScreenGeometry {
    ScreenGeometry::new(rect(0.0, 0.0, width, height), None, scale, None, None, None).unwrap()
}

pub fn flatten(elements: &[AccessibilityTreeElement]) -> Vec<&AccessibilityTreeElement> {
    elements
        .iter()
        .flat_map(|element| std::iter::once(element).chain(flatten(&element.children)))
        .collect()
}

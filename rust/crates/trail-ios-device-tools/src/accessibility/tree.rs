//! The accessibility tree of a physical iPhone, from the remote accessibility service of its
//! Session. The nodes are read in the AX role vocabulary the canonical tree builder already
//! consumes, so the audit and the canonical tree run in the common code over this payload; nothing
//! is decided here.
//!
//! The phone's tree is the application's own (by pid), so every node belongs to the application,
//! web content processes included. A hit test may land on another process (an alert, the status
//! bar): it is reported without an owner. This is the **automation view** (`XCUIElementType`); the
//! simulator's assistive view is not proven on the phone, so the tree says "automation" where the
//! simulator tells the two apart.

use trail_base::TrailResult;
use trail_tools::{AccessibilityNode, AccessibilityNodeInit, AccessibilityTreePayload, accessibility_limits};

use crate::tool_provider::IosDeviceToolsProvider;
use trail_ios_device_accessibility::{IosDeviceAccessibilityTreeNode, IosDeviceAccessibilityTreeReading};

impl IosDeviceToolsProvider {
    /// The payload the common code builds the canonical tree from. A walk longer than the payload's
    /// bound is cut at the bound (pre-order, so every kept node's parent is kept) and says so.
    pub(crate) fn tree_payload(reading: &IosDeviceAccessibilityTreeReading) -> TrailResult<AccessibilityTreePayload> {
        let limit = accessibility_limits::MAXIMUM_NODE_COUNT;
        let truncation =
            if reading.nodes.len() > limit { Some("node_limit".to_owned()) } else { reading.truncation_reason.clone() };
        let nodes = reading
            .nodes
            .iter()
            .take(limit)
            .map(|node| Self::accessibility_node(node, Some(&reading.application_id)))
            .collect::<TrailResult<Vec<_>>>()?;
        AccessibilityTreePayload::new(
            reading.geometry,
            nodes,
            Some(reading.application_id.clone()),
            truncation,
            reading.keyboard_frame,
        )
    }

    pub(crate) fn accessibility_node(
        node: &IosDeviceAccessibilityTreeNode,
        application_id: Option<&str>,
    ) -> TrailResult<AccessibilityNode> {
        AccessibilityNode::new(AccessibilityNodeInit {
            index: node.index,
            parent_index: node.parent_index,
            depth: node.depth,
            role: Some(node.role.clone()),
            subrole: node.subrole.clone(),
            label: node.label.clone(),
            identifier: node.identifier.clone(),
            value: node.value.clone(),
            help: None,
            placeholder: node.placeholder.clone(),
            role_description: None,
            frame_in_screen_points: node.frame_in_screen_points,
            activation_point_in_screen_points: node.activation_point_in_screen_points,
            enabled: Some(node.enabled),
            focused: node.focused,
            selected: Some(node.selected),
            traits_raw: Some(node.traits_raw),
            secure: node.secure,
            heading: Some(node.heading),
            checkable: Some(node.checkable),
            checked: node.checked,
            application_id: application_id.map(str::to_owned),
            native_role: Some(node.native_role.clone()),
        })
    }
}

//! XCUITest's source as the tree the local iOS readers build.

use trail_base::TrailResult;
use trail_runtime::{PerceptionRole, PlatformPerceptionNode};

use super::{Nodes, XmlElement, platform_role, text};
use crate::geometry::Surface;

pub(crate) const SPRINGBOARD: &str = "com.apple.springboard";

/// The tree of `source`. `system_owner` marks the windows when a system alert is over the app.
pub(crate) fn ios_tree(source: &XmlElement, system_owner: Option<&str>, surface: &Surface) -> TrailResult<Nodes> {
    let mut tree = Nodes::default();
    walk(source, None, None, system_owner, surface, &mut tree);
    Ok(tree)
}

pub(crate) fn has_alert(source: &XmlElement) -> bool {
    source.any(&|element| element.name == "XCUIElementTypeAlert")
}

pub(crate) fn has_keyboard(source: &XmlElement) -> bool {
    source.any(&|element| element.name == "XCUIElementTypeKeyboard" && element.flag("visible") != Some(false))
}

fn shows_anything(element: &XmlElement) -> bool {
    element.any(&|element| element.flag("visible") != Some(false))
}

fn on_screen(element: &XmlElement, surface: &Surface) -> bool {
    let number = |name: &str| element.number(name).unwrap_or(0.0);
    let (x, y, width, height) = (number("x"), number("y"), number("width"), number("height"));
    width > 0.0
        && height > 0.0
        && x < surface.driver_width
        && y < surface.driver_height
        && x + width > 0.0
        && y + height > 0.0
}

fn walk(
    element: &XmlElement,
    parent: Option<usize>,
    parent_role: Option<PerceptionRole>,
    system_owner: Option<&str>,
    surface: &Surface,
    tree: &mut Nodes,
) {
    // The driver's own wrapper around the applications says nothing.
    if element.attributes.is_empty() {
        for child in &element.children {
            walk(child, parent, parent_role, system_owner, surface, tree);
        }
        return;
    }
    // The driver calls some elements invisible that take a touch, so only one that is also off the
    // screen is left out.
    if parent.is_some() && !shows_anything(element) && !on_screen(element, surface) {
        return;
    }
    let name = element.attribute("type").unwrap_or(&element.name);
    let role = role(name, parent_role);
    let frame = |name: &str| element.number(name).unwrap_or(0.0);
    let index = tree.nodes.len();
    let mut node = PlatformPerceptionNode::new(
        index,
        parent,
        role,
        platform_role(name, "XCUIElementTypeOther"),
        surface.frame(frame("x"), frame("y"), frame("width"), frame("height")),
        element.flag("enabled").unwrap_or(true),
    );
    let label = element.attribute("label");
    // The driver answers the label as the name of an element without an identifier.
    node.accessibility_identifier = text(element.attribute("name").filter(|name| Some(*name) != label));
    node.label = text(label);
    let placeholder = element.attribute("placeholderValue");
    node.placeholder = text(placeholder);
    if role != PerceptionRole::SecureTextField {
        // An empty field answers its placeholder as the value.
        node.value = text(element.attribute("value").filter(|value| Some(*value) != placeholder));
    }
    node.focused = element.flag("focused");
    node.selected = element.flag("selected");
    node.heading = element.attribute("traits").map(|traits| traits.contains("Header"));
    if role == PerceptionRole::Switch {
        node.checkable = Some(true);
        node.checked = element.attribute("value").map(|value| value == "1");
    }
    if matches!(role, PerceptionRole::ScrollView | PerceptionRole::List) {
        node.scrollable = Some(true);
    }
    if role == PerceptionRole::Window {
        node.system_owner = system_owner.map(str::to_owned);
    }
    let Some(index) = tree.push(node) else { return };
    for child in &element.children {
        walk(child, Some(index), Some(role), system_owner, surface, tree);
    }
}

fn role(element_type: &str, parent: Option<PerceptionRole>) -> PerceptionRole {
    use PerceptionRole as Role;
    match element_type.strip_prefix("XCUIElementType").unwrap_or(element_type) {
        "Application" => Role::Application,
        "Window" | "Alert" | "Sheet" | "Dialog" => Role::Window,
        "Button" if parent == Some(Role::TabBar) => Role::Tab,
        "Button" => Role::Button,
        "StaticText" => Role::Text,
        "TextField" => Role::TextField,
        "SecureTextField" => Role::SecureTextField,
        "TextView" => Role::TextArea,
        "Switch" | "Toggle" | "CheckBox" | "RadioButton" => Role::Switch,
        "Slider" => Role::Slider,
        "Link" => Role::Link,
        "Image" | "Icon" => Role::Image,
        // The simulator's own tree has no table or cell, and a form is one of each to the driver: as
        // a list, no field inside it could be filled.
        "Table" | "CollectionView" | "ScrollView" => Role::ScrollView,
        "NavigationBar" => Role::NavigationBar,
        "TabBar" => Role::TabBar,
        "SearchField" => Role::SearchField,
        "Picker" | "PickerWheel" | "DatePicker" => Role::Picker,
        "ProgressIndicator" | "ActivityIndicator" => Role::ProgressIndicator,
        "Keyboard" => Role::Keyboard,
        "Key" => Role::Key,
        "Menu" => Role::Menu,
        "MenuItem" => Role::MenuItem,
        _ => Role::Other,
    }
}

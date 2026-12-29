//! UiAutomator2's hierarchy as the tree the Runner of a local Android device builds: the
//! application, the window, then the views.

use trail_base::TrailResult;
use trail_device::ANDROID_SYSTEM_UI_PACKAGES;
use trail_runtime::{PerceptionRole, PlatformPerceptionNode, ScreenRect};

use super::{Nodes, XmlElement, platform_role, text};
use crate::geometry::Surface;

/// The tree of `hierarchy` for `application_id`, the app the caller asked about.
pub(crate) fn android_tree(hierarchy: &XmlElement, application_id: &str, surface: &Surface) -> TrailResult<Nodes> {
    let mut tree = Nodes::default();
    let viewport = surface.geometry.viewport_in_screen_points;
    let mut root = PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "android.app.Application".to_owned(),
        viewport,
        true,
    );
    root.accessibility_identifier = text(Some(application_id));
    tree.push(root);
    let mut window = PlatformPerceptionNode::new(
        1,
        Some(0),
        PerceptionRole::Window,
        "android.view.accessibility.AccessibilityWindowInfo".to_owned(),
        viewport,
        true,
    );
    window.system_owner = front_package(hierarchy)
        .filter(|package| *package != application_id && ANDROID_SYSTEM_UI_PACKAGES.contains(package))
        .map(str::to_owned);
    tree.push(window);
    for child in &hierarchy.children {
        walk(child, 1, surface, &mut tree);
    }
    Ok(tree)
}

/// The package of the window on screen.
pub(crate) fn front_package(hierarchy: &XmlElement) -> Option<&str> {
    hierarchy.children.iter().find_map(|child| child.attribute("package"))
}

fn walk(element: &XmlElement, parent: usize, surface: &Surface, tree: &mut Nodes) {
    let class = element.attribute("class").unwrap_or(&element.name);
    let class = platform_role(class, "android.view.View");
    let password = element.flag("password") == Some(true);
    let index = tree.nodes.len();
    let mut node = PlatformPerceptionNode::new(
        index,
        Some(parent),
        role(&class, password),
        class,
        frame(element, surface),
        element.flag("enabled").unwrap_or(true),
    );
    node.accessibility_identifier = text(element.attribute("resource-id"));
    // A password field keeps its identifier and nothing it could leak through.
    if !password {
        node.label = text(element.attribute("content-desc"));
        let hint = text(element.attribute("hint"));
        // An empty field answers its hint as the text.
        node.value = text(element.attribute("text")).filter(|value| Some(value) != hint.as_ref());
        node.placeholder = hint;
    }
    node.focused = element.flag("focused");
    node.selected = element.flag("selected");
    node.heading = element.flag("heading");
    node.checkable = element.flag("checkable");
    node.checked = element.flag("checked");
    node.scrollable = element.flag("scrollable");
    let Some(index) = tree.push(node) else { return };
    for child in &element.children {
        walk(child, index, surface, tree);
    }
}

/// `[left,top][right,bottom]` in pixels.
fn frame(element: &XmlElement, surface: &Surface) -> ScreenRect {
    let numbers: Vec<f64> = element
        .attribute("bounds")
        .unwrap_or_default()
        .split(['[', ']', ','])
        .filter(|part| !part.is_empty())
        .filter_map(|part| part.parse().ok())
        .collect();
    match numbers[..] {
        [left, top, right, bottom] => surface.frame(left, top, right - left, bottom - top),
        _ => surface.frame(0.0, 0.0, 0.0, 0.0),
    }
}

/// The roles of the Runner's projection.
fn role(class: &str, password: bool) -> PerceptionRole {
    use PerceptionRole as Role;
    if password {
        return Role::SecureTextField;
    }
    let is = |suffix: &str| class.ends_with(suffix);
    if is("AutoCompleteTextView") || class.contains("SearchView") {
        Role::SearchField
    } else if is("Switch") || is("CheckBox") || is("RadioButton") || is("ToggleButton") {
        Role::Switch
    } else if is("ImageButton") || is("Button") {
        Role::Button
    } else if is("EditText") {
        Role::TextField
    } else if is("TextView") {
        Role::Text
    } else if is("SeekBar") || is("RatingBar") {
        Role::Slider
    } else if is("ImageView") {
        Role::Image
    } else if is("ListView") || is("RecyclerView") || is("GridView") {
        Role::List
    } else if is("ScrollView") || is("NestedScrollView") {
        Role::ScrollView
    } else if is("ProgressBar") {
        Role::ProgressIndicator
    } else if is("TabWidget") || is("TabLayout") {
        Role::TabBar
    } else if is("TabView") {
        Role::Tab
    } else if is("Toolbar") || is("ActionBarContainer") {
        Role::NavigationBar
    } else if is("KeyboardView") {
        Role::Keyboard
    } else {
        Role::Other
    }
}

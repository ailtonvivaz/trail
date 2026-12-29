//! UiAutomator2's hierarchy as the tree the Runner of a local Android device builds: the
//! application, the window, then the views.

use trail_base::TrailResult;
use trail_device::ANDROID_SYSTEM_UI_PACKAGES;
use trail_runtime::{PerceptionRole, PlatformPerceptionNode, ScreenRect};

use super::{Nodes, XmlElement, platform_role, text};
use crate::geometry::Surface;

const SYSTEM_UI: &str = "com.android.systemui";
const WINDOW_CLASS: &str = "android.view.accessibility.AccessibilityWindowInfo";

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
    // The driver lists the topmost window first; the tree goes in drawing order.
    let front = front_window(hierarchy, surface);
    let front_package = front.and_then(|window| window.attribute("package"));
    let system_owner = front_package.filter(|package| ANDROID_SYSTEM_UI_PACKAGES.contains(package));
    for child in hierarchy.children.iter().rev() {
        if let Some(area) = input_area(child) {
            push_keyboard(area, surface, &mut tree);
            continue;
        }
        let is_front = front.is_some_and(|front| std::ptr::eq(front, child));
        let package = child.attribute("package");
        let shares_screen = system_owner.is_some() || front_package == Some(application_id);
        let belongs = is_front || (shares_screen && package == Some(application_id));
        if !belongs {
            continue;
        }
        let mut window = PlatformPerceptionNode::new(
            tree.nodes.len(),
            Some(0),
            PerceptionRole::Window,
            WINDOW_CLASS.to_owned(),
            frame(child, surface),
            true,
        );
        window.system_owner = system_owner.filter(|owner| is_front && *owner != application_id).map(str::to_owned);
        let Some(index) = tree.push(window) else { break };
        walk(child, index, surface, &mut tree);
    }
    Ok(tree)
}

/// The window the person acts on: the topmost one that is neither the keyboard nor a system bar.
fn front_window<'a>(hierarchy: &'a XmlElement, surface: &Surface) -> Option<&'a XmlElement> {
    let viewport = surface.geometry.viewport_in_screen_points;
    let (x, y) = (viewport.x + viewport.width / 2.0, viewport.y + viewport.height / 2.0);
    let is_bar = |window: &XmlElement| {
        let area = frame(window, surface);
        window.attribute("package") == Some(SYSTEM_UI)
            && !(area.x <= x && x <= area.x + area.width && area.y <= y && y <= area.y + area.height)
    };
    hierarchy.children.iter().find(|window| input_area(window).is_none() && !is_bar(window))
}

/// The package of the window on screen.
pub(crate) fn front_package<'a>(hierarchy: &'a XmlElement, surface: &Surface) -> Option<&'a str> {
    front_window(hierarchy, surface)?.attribute("package")
}

/// Whether the on-screen keyboard is up.
pub(crate) fn shows_keyboard(hierarchy: &XmlElement, surface: &Surface) -> bool {
    hierarchy.children.iter().filter_map(input_area).any(|area| takes_space(&frame(area, surface)))
}

/// Where the keys are, when `element` holds the window of a keyboard. Android gives this area to every
/// input method, and a dialog of the same package has none.
fn input_area(element: &XmlElement) -> Option<&XmlElement> {
    if element.attribute("resource-id") == Some("android:id/inputArea") {
        return Some(element);
    }
    element.children.iter().find_map(input_area)
}

fn takes_space(area: &ScreenRect) -> bool {
    area.width > 0.0 && area.height > 0.0
}

/// The keyboard covers what lies under it, so the tree says where it is: one leaf, never the keys.
fn push_keyboard(area: &XmlElement, surface: &Surface, tree: &mut Nodes) {
    let area = frame(area, surface);
    if takes_space(&area) {
        let role = PerceptionRole::Keyboard;
        tree.push(PlatformPerceptionNode::new(tree.nodes.len(), Some(0), role, WINDOW_CLASS.to_owned(), area, true));
    }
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

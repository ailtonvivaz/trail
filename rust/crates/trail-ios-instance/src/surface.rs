use serde::Deserialize;
use serde_json::Value;
use trail_base::TrailResult;
use trail_instance::{Surface, invalid_reply};
use trail_runtime::{
    DevicePhysicalOrientation, PerceptionRole, PlatformPerceptionNode, PlatformPerceptionObservation, ScreenGeometry,
    ScreenPixelSize, ScreenRect,
};

use crate::channel::hex;

#[derive(Deserialize)]
struct Geometry {
    width: f64,
    height: f64,
    scale: f64,
    revision: u64,
    orientation: u8,
}

pub(crate) fn geometry(value: &Value, capture_scale: Option<u8>) -> TrailResult<(ScreenGeometry, u64)> {
    let Geometry { width, height, scale, revision, orientation } =
        serde_json::from_value(value["geometry"].clone()).map_err(|_| invalid_reply("geometry"))?;
    if !(1.0..=8192.0).contains(&width)
        || !(1.0..=8192.0).contains(&height)
        || !(1.0..=4.0).contains(&scale)
        || revision == 0
    {
        return Err(invalid_reply("geometry"));
    }
    let axis = match orientation {
        1 if height >= width => DevicePhysicalOrientation::Portrait,
        2 if height >= width => DevicePhysicalOrientation::PortraitUpsideDown,
        3 if width >= height => DevicePhysicalOrientation::LandscapeRight,
        4 if width >= height => DevicePhysicalOrientation::LandscapeLeft,
        _ => return Err(invalid_reply("orientation")),
    };
    let scale = capture_scale.map_or(scale, f64::from);
    let pixels = ScreenPixelSize::new((width * scale).round() as i64, (height * scale).round() as i64)?;
    let geometry =
        ScreenGeometry::new(ScreenRect::new(0., 0., width, height)?, Some(pixels), scale, Some(axis), None, None)?;
    Ok((geometry, revision))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Node {
    role: String,
    frame: [f64; 4],
    id: Option<String>,
    label: Option<String>,
    value: Option<String>,
    selected: Option<bool>,
    #[serde(default)]
    secure: bool,
    #[serde(default)]
    disabled: bool,
    #[serde(default)]
    offscreen: bool,
    #[serde(default)]
    covered: bool,
    #[serde(default)]
    scrolling: bool,
}

fn role(name: &str, secure: bool) -> PerceptionRole {
    use PerceptionRole as Role;
    if secure {
        return Role::SecureTextField;
    }
    match name {
        "button" => Role::Button,
        "textField" => Role::TextField,
        "text" | "header" => Role::Text,
        "switch" => Role::Switch,
        "image" => Role::Image,
        "searchField" => Role::SearchField,
        "slider" => Role::Slider,
        "link" => Role::Link,
        _ => Role::Other,
    }
}

pub(crate) fn hit(value: &Value) -> TrailResult<Option<usize>> {
    let result = &value["hit"];
    match (result["kind"].as_str(), result.get("index")) {
        (Some("exact" | "grouped"), Some(index)) => {
            // The Session inserts the app root before the first public leaf.
            let leaf = index
                .as_u64()
                .and_then(|v| usize::try_from(v).ok())
                .filter(|&v| value["nodes"].as_array().is_some_and(|nodes| v < nodes.len()))
                .ok_or_else(|| invalid_reply("hit_test_index"))?;
            Ok(Some(leaf + 1))
        }
        (Some("none" | "ambiguous" | "partial"), None) => Ok(None),
        _ => Err(invalid_reply("hit_test")),
    }
}

pub(crate) fn tree(app: &str, mut value: Value) -> TrailResult<Surface> {
    let (geometry, revision) = geometry(&value, None)?;
    let partial = value["partial"].as_bool().ok_or_else(|| invalid_reply("tree_completeness"))?;
    if !value["revision"].as_str().is_some_and(|s| hex(s, 64)) {
        return Err(invalid_reply("tree_revision"));
    }
    let transitioning = value["transitioning"] == true;
    let raw: Vec<Node> = serde_json::from_value(value["nodes"].take()).map_err(|_| invalid_reply("tree_nodes"))?;
    // A valid tree can be empty during launch. Keep the app root so a wait can observe
    // the first control without interpreting a blank screen as a transport failure.
    let mut nodes = vec![PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "application",
        geometry.viewport_in_screen_points,
        true,
    )];
    for node in raw {
        let [x, y, w, h] = node.frame;
        let frame = ScreenRect::new(x, y, w, h)?;
        let enabled =
            !(node.disabled || node.offscreen || node.covered || node.scrolling || transitioning || frame.is_empty());
        let mut projected = PlatformPerceptionNode::new(
            nodes.len(),
            Some(0),
            role(&node.role, node.secure),
            &node.role,
            frame,
            enabled,
        );
        projected.accessibility_identifier = node.id;
        projected.label = node.label;
        if !node.secure {
            projected.value = node.value;
        }
        projected.selected = node.selected;
        if node.role == "header" {
            projected.heading = Some(true);
        }
        nodes.push(projected);
    }
    let mut observation = PlatformPerceptionObservation::new(app, geometry, nodes);
    observation.truncated = partial;
    observation.truncation_reason = partial.then(|| "partial_tree".to_owned());
    Ok(Surface { observation, revision })
}

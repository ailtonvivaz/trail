use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::Value;
use trail_base::TrailResult;
use trail_instance::{Obstruction, Surface, invalid_reply};
use trail_runtime::{
    ApplicationSurface, DevicePhysicalOrientation, PerceptionRole, PlatformPerceptionNode,
    PlatformPerceptionObservation, ScreenGeometry, ScreenPixelSize, ScreenRect,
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

impl Geometry {
    fn read(value: &Value) -> TrailResult<Self> {
        let result = Self::deserialize(&value["geometry"]).map_err(|_| invalid_reply("geometry"))?;
        if !(1.0..=8192.0).contains(&result.width)
            || !(1.0..=8192.0).contains(&result.height)
            || !(1.0..=4.0).contains(&result.scale)
            || result.revision == 0
        {
            return Err(invalid_reply("geometry"));
        }
        Ok(result)
    }

    fn resizing(&self) -> bool {
        match self.orientation {
            1 | 2 => self.width > self.height,
            3 | 4 => self.height > self.width,
            _ => false,
        }
    }
}

pub(super) fn between_layouts(value: &Value) -> bool {
    Geometry::read(value).is_ok_and(|geometry| geometry.resizing())
}

pub(crate) fn geometry(value: &Value, capture_scale: Option<u8>) -> TrailResult<(ScreenGeometry, u64)> {
    let geometry = Geometry::read(value)?;
    if geometry.resizing() {
        return Err(invalid_reply("orientation"));
    }
    let Geometry { width, height, scale, revision, orientation } = geometry;
    let axis = match orientation {
        1 => DevicePhysicalOrientation::Portrait,
        2 => DevicePhysicalOrientation::PortraitUpsideDown,
        3 => DevicePhysicalOrientation::LandscapeRight,
        4 => DevicePhysicalOrientation::LandscapeLeft,
        _ => return Err(invalid_reply("orientation")),
    };
    let scale = capture_scale.map_or(scale, f64::from);
    let pixels = ScreenPixelSize::new((width * scale).round() as i64, (height * scale).round() as i64)?;
    let geometry =
        ScreenGeometry::new(ScreenRect::new(0., 0., width, height)?, Some(pixels), scale, Some(axis), None, None)?;
    Ok((geometry, revision))
}

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct Node {
    pub role: String,
    pub frame: [f64; 4],
    pub id: Option<String>,
    pub label: Option<String>,
    pub value: Option<String>,
    pub selected: Option<bool>,
    #[serde(default)]
    pub secure: bool,
    #[serde(default)]
    pub disabled: bool,
    #[serde(default)]
    pub offscreen: bool,
    #[serde(default)]
    pub covered: bool,
    #[serde(default)]
    pub scrolling: bool,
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

pub(crate) fn front(lifecycle: &Value, app: &str) -> TrailResult<ApplicationSurface> {
    match lifecycle["state"].as_str() {
        Some("background") => Ok(ApplicationSurface::Home),
        Some("foreground") => Ok(ApplicationSurface::Application(app.to_owned())),
        _ => Err(invalid_reply("lifecycle_state")),
    }
}

pub(crate) fn hit(value: &Value) -> TrailResult<Option<usize>> {
    let result = &value["hit"];
    match (result["kind"].as_str(), result.get("index")) {
        (Some("exact" | "grouped"), Some(index)) => {
            let leaf = index
                .as_u64()
                .and_then(|v| usize::try_from(v).ok())
                .filter(|&v| value["nodes"].as_array().is_some_and(|nodes| v < nodes.len()))
                .ok_or_else(|| invalid_reply("hit_test_index"))?;
            Ok(Some(leaf))
        }
        (Some("none" | "ambiguous" | "partial"), None) => Ok(None),
        _ => Err(invalid_reply("hit_test")),
    }
}

pub(super) struct Tree {
    pub geometry: ScreenGeometry,
    pub revision: u64,
    pub partial: bool,
    pub transitioning: bool,
    pub nodes: Vec<Node>,
}

pub(super) fn observation(mut value: Value) -> TrailResult<Tree> {
    let (geometry, revision) = geometry(&value, None)?;
    let partial = value["partial"].as_bool().ok_or_else(|| invalid_reply("tree_completeness"))?;
    value["revision"].as_str().filter(|s| hex(s, 64)).ok_or_else(|| invalid_reply("tree_revision"))?;
    let transitioning = value["transitioning"] == true;
    let nodes = serde_json::from_value(value["nodes"].take()).map_err(|_| invalid_reply("tree_nodes"))?;
    Ok(Tree { geometry, revision, partial, transitioning, nodes })
}

#[cfg(test)]
pub(crate) fn tree(app: &str, value: Value) -> TrailResult<Surface> {
    project(app, observation(value)?)
}

pub(super) fn project(app: &str, tree: Tree) -> TrailResult<Surface> {
    let Tree { geometry, revision, partial, transitioning, nodes: raw } = tree;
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
    let mut obstructions = BTreeMap::new();
    for node in raw {
        let [x, y, w, h] = node.frame;
        let frame = ScreenRect::new(x, y, w, h)?;
        let enabled = !(node.disabled || frame.is_empty());
        if transitioning || node.scrolling {
            obstructions.insert(nodes.len(), Obstruction::Moving);
        } else if node.covered || node.offscreen {
            obstructions.insert(nodes.len(), Obstruction::Covered);
        }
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
    Ok(Surface { observation, revision, obstructions: Some(obstructions) })
}

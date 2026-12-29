//! The control protocol reports display pixels and density. A Session uses logical
//! points for snapshots and normalized coordinates for touches.
use serde::Deserialize;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_instance::{Surface, invalid_reply};
use trail_runtime::{
    NormalizedPoint, PerceptionRole, PlatformPerceptionNode, PlatformPerceptionObservation, ScreenGeometry,
    ScreenPixelSize, ScreenRect,
};

use crate::channel::Channel;

mod hierarchy;

pub(crate) fn field<'a>(text: &'a str, key: &str) -> TrailResult<&'a str> {
    let mut matches = text
        .split_ascii_whitespace()
        .filter_map(|pair| pair.split_once('='))
        .filter_map(|(k, v)| (k == key).then_some(v));
    match (matches.next(), matches.next()) {
        (Some(value), None) if !value.is_empty() => Ok(value),
        _ => Err(invalid_reply("android_field")),
    }
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Display {
    pub(super) width: u32,
    pub(super) height: u32,
    density: f64,
    pub geometry: ScreenGeometry,
}

#[derive(Deserialize)]
struct Inspection {
    rev: u64,
    display: Metrics,
}

#[derive(Deserialize)]
struct Metrics {
    width: u32,
    height: u32,
    density: f64,
}

// Read just the structured screen header. The raw View records may contain private
// field values. Only the accessibility selector supplies the Session's nodes.
pub(crate) fn display(reply: &str) -> TrailResult<(u64, Display)> {
    let bad = || invalid_reply("android_geometry");
    let Inspection { rev, display: Metrics { width, height, density } } =
        serde_json::from_str(reply).map_err(|_| bad())?;
    if !(1..=8192).contains(&width) || !(1..=8192).contains(&height) || !(0.5..=8.).contains(&density) {
        return Err(bad());
    }
    let geometry = ScreenGeometry::new(
        ScreenRect::new(0., 0., f64::from(width) / density, f64::from(height) / density)?,
        Some(ScreenPixelSize::new(i64::from(width), i64::from(height))?),
        density,
        Some(if height >= width {
            trail_runtime::DevicePhysicalOrientation::Portrait
        } else {
            trail_runtime::DevicePhysicalOrientation::LandscapeRight
        }),
        None,
        None,
    )?;
    Ok((rev, Display { width, height, density, geometry }))
}

impl Display {
    pub fn pixels(&self, point: NormalizedPoint) -> (u32, u32) {
        let pixel = |unit: f64, extent: u32| ((unit * f64::from(extent)).floor() as u32).min(extent - 1);
        (pixel(point.x, self.width), pixel(point.y, self.height))
    }
}

#[derive(Deserialize)]
struct Revision {
    rev: u64,
}

pub(crate) async fn revision(channel: &mut Channel) -> TrailResult<u64> {
    let reply = channel.command("ui rev").await?;
    let value: Revision = serde_json::from_str(&reply).map_err(|_| invalid_reply("android_revision"))?;
    Ok(value.rev)
}

#[derive(Deserialize)]
struct Tree {
    count: usize,
    nodes: Vec<Node>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Node {
    id: String,
    #[serde(default)]
    actions: Vec<String>,
    bounds: [i32; 4],
    role: String,
    test_tag: Option<String>,
    res_id: Option<String>,
    desc: Option<String>,
    hint: Option<String>,
    text: Option<String>,
    clickable: bool,
    enabled: bool,
    field: bool,
    #[serde(default)]
    offscreen: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Editor {
    View,
    Virtual,
}

// The selector exposes vN for a View, cN for Compose and vN:M for other virtual
// accessibility nodes. Never use an app's name or the field's text to choose how to edit.
pub(super) fn editor_at(reply: &str, x: u32, y: u32) -> TrailResult<Editor> {
    let fields: Tree = serde_json::from_str(reply).map_err(|_| invalid_reply("android_editors"))?;
    if fields.count > 4096 || fields.nodes.len() != fields.count {
        return Err(stale_input());
    }
    let mut candidates = fields.nodes.iter().filter(|node| {
        let [left, top, right, bottom] = node.bounds;
        node.field
            && node.enabled
            && !node.offscreen
            && (left..right).contains(&(x as i32))
            && (top..bottom).contains(&(y as i32))
    });
    let id = &candidates.next().ok_or_else(stale_input)?.id;
    if candidates.next().is_some() {
        return Err(stale_input());
    }
    if id.strip_prefix('c').is_some_and(|n| n.parse::<i32>().is_ok()) {
        return Ok(Editor::Virtual);
    }
    if let Some(view) = id.strip_prefix('v') {
        if view.parse::<u64>().is_ok() {
            return Ok(Editor::View);
        }
        if let Some((v, n)) = view.split_once(':')
            && v.parse::<u64>().is_ok()
            && n.parse::<i32>().is_ok()
        {
            return Ok(Editor::Virtual);
        }
    }
    Err(invalid_reply("android_editor_id"))
}

fn role(node: &Node) -> PerceptionRole {
    use PerceptionRole as Role;
    if node.field {
        return Role::TextField;
    }
    match node.role.as_str() {
        "Button" | "ImageButton" => Role::Button,
        "EditText" => Role::TextField,
        "Switch" | "SwitchCompat" => Role::Switch,
        "SeekBar" => Role::Slider,
        "ImageView" => Role::Image,
        "ScrollView" | "NestedScrollView" | "HorizontalScrollView" => Role::ScrollView,
        "ListView" | "GridView" | "RecyclerView" => Role::List,
        _ if node.clickable => Role::Button,
        "TextView" => Role::Text,
        _ => Role::Other,
    }
}

pub(super) fn projected(
    app: &str,
    display: Display,
    revision: u64,
    reply: &str,
    structure: &str,
    path: &[String],
) -> TrailResult<(Surface, Option<usize>)> {
    let mut selected: Option<(usize, usize)> = None;
    let parsed: Tree = serde_json::from_str(reply).map_err(|_| invalid_reply("android_tree"))?;
    let truncated = parsed.count > 4096;
    if parsed.nodes.len() != parsed.count.min(4096) {
        return Err(invalid_reply("android_tree_count"));
    }
    let mut nodes = vec![PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "application",
        display.geometry.viewport_in_screen_points,
        true,
    )];
    let points = |p: i32| f64::from(p) / display.density;
    let mut hierarchy = hierarchy::Hierarchy::new(structure);
    for node in parsed.nodes {
        let info = hierarchy.take(&node.id, node.bounds)?;
        let [l, t, r, b] = node.bounds;
        if node.offscreen
            || l >= r
            || t >= b
            || b <= 0
            || r <= 0
            || l >= display.width as i32
            || t >= display.height as i32
        {
            continue;
        }
        let frame = ScreenRect::new(points(l), points(t), points(r) - points(l), points(b) - points(t))?;
        let secure = info.flags.contains('p');
        let scrollable = info.flags.contains('s') || node.actions.iter().any(|action| action == "scroll");
        let role = if secure { PerceptionRole::SecureTextField } else { role(&node) };
        let mut item =
            PlatformPerceptionNode::new(nodes.len(), Some(info.parent), role, &node.role, frame, node.enabled);
        item.scrollable = Some(scrollable);
        if info.flags.contains('k') {
            item.checkable = Some(true);
            item.checked = Some(info.flags.contains('K'));
        }
        item.accessibility_identifier = node
            .test_tag
            .or_else(|| node.res_id.map(|id| id.rsplit_once(":id/").map_or(id.as_str(), |(_, name)| name).to_owned()));
        // The accessibility selector omits password text. Never fall back to the raw View tree.
        item.label = node.desc.or(node.hint);
        if !secure {
            if !node.field && item.label.is_none() {
                item.label = node.text;
            } else {
                item.value = node.text;
            }
        }
        if item.label.is_some()
            || item.value.is_some()
            || item.accessibility_identifier.is_some()
            || node.clickable
            || node.field
            || scrollable
            || item.checkable == Some(true)
        {
            if let Some(depth) = path.iter().rposition(|key| key == &node.id)
                && selected.is_none_or(|(old, _)| depth > old)
            {
                selected = Some((depth, nodes.len()));
            }
            hierarchy.retain(nodes.len());
            nodes.push(item);
        }
    }
    if !truncated {
        hierarchy.finish()?;
    }
    let mut observation = PlatformPerceptionObservation::new(app, display.geometry, nodes);
    observation.truncated = truncated;
    observation.truncation_reason = truncated.then(|| "partial_tree".to_owned());
    Ok((Surface { observation, revision, obstructions: None }, selected.map(|(_, index)| index)))
}

/// A touch anywhere on the engine's home screen brings the app back, so its button is the whole screen.
fn home_button(geometry: &ScreenGeometry, name: Option<String>) -> PlatformPerceptionNode {
    let frame = geometry.viewport_in_screen_points;
    let mut button = PlatformPerceptionNode::new(1, Some(0), PerceptionRole::Button, "button", frame, true);
    button.accessibility_identifier = Some("apksim.home.app".to_owned());
    button.label = name;
    button
}

/// A layout change during a read is transient. Let the Session wait for a fresh
/// observation within its existing deadline, without retrying an input.
pub(crate) async fn observe(app: &str, channel: &mut Channel) -> TrailResult<Surface> {
    inspect(app, channel, None).await.map(|(surface, _)| surface)
}

pub(crate) async fn inspect(
    app: &str,
    channel: &mut Channel,
    point: Option<NormalizedPoint>,
) -> TrailResult<(Surface, Option<usize>)> {
    for _ in 0..3 {
        let (before, display) = channel.screen().await?;
        let reply = channel.command("ui find visible=true limit=4096").await?;
        let structure = channel.command("nodes tree ids").await?;
        // Never project private View text. Match the receiving path back to public
        // accessibility IDs and reject a layout change between the two reads.
        let path = if let Some(point) = point {
            #[derive(Deserialize)]
            struct Hit {
                id: Option<String>,
                #[serde(default)]
                path: Vec<String>,
            }
            let (x, y) = display.pixels(point);
            let result = channel.command(&format!("ui at {x} {y}")).await?;
            let hit: Hit = serde_json::from_str(&result).map_err(|_| invalid_reply("android_hit_test"))?;
            if hit.path.len() > 512 || hit.id.as_ref() != hit.path.last() {
                return Err(invalid_reply("android_hit_path"));
            }
            hit.path
        } else {
            Vec::new()
        };
        // The engine draws its home screen without describing it: only then is a blank tree the home screen.
        let home = serde_json::from_str::<Tree>(&reply).is_ok_and(|tree| tree.count == 0) && channel.at_home().await?;
        if before == revision(channel).await? {
            match projected(app, display, before, &reply, &structure, &path) {
                Ok((mut surface, _)) if home => {
                    surface.observation.nodes.push(home_button(&surface.observation.geometry, channel.name.clone()));
                    return Ok((surface, point.map(|_| 1)));
                }
                Err(error) if error.code == TrailErrorCode::ObservationStale => {
                    crate::LOG.debug("Android accessibility changed during inspection", &[]);
                }
                result => return result,
            }
        }
    }
    Err(stale_observation())
}

pub(crate) fn stale_observation() -> TrailError {
    TrailError::new(TrailErrorCode::ObservationStale, "The Android screen changed during inspection.")
        .detail("reason", "android_revision_changed")
        .retryable(true)
}

pub(crate) fn stale_input() -> TrailError {
    TrailError::new(
        TrailErrorCode::TargetNotActionable,
        "The Android app changed before the touch. Take another snapshot and try again.",
    )
    .detail("reason", "android_revision_changed")
}

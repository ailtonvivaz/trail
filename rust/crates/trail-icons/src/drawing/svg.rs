//! The SVG subset used for Trail drawings. Keep the original path topology:
//! an extra line, even one of zero length, can be a point in another weight.

use super::{Drawing, Layer, Role};
use crate::Result;
use crate::geometry::{Outline, P, Segment, Subpath, scaled};
use kurbo::{BezPath, PathEl, Rect};
use roxmltree::{Document, Node};

pub(crate) fn read(name: &str, svg: &str) -> Result<Drawing> {
    let doc = Document::parse(svg).map_err(|error| error.to_string())?;
    let root = doc.root_element();
    if !root.has_tag_name("svg") || root.attribute("viewBox") != Some("0 0 20 20") {
        return Err("the SVG grid must be 0 0 20 20".into());
    }
    let size = positive(root, "data-size")?;
    let (mut regular, mut thin, mut black) = (None, None, None);
    for group in root.children().filter(Node::is_element) {
        let slot = match (group.tag_name().name(), group.attribute("id")) {
            ("g", Some("regular")) => &mut regular,
            ("g", Some("thin")) => &mut thin,
            ("g", Some("black")) => &mut black,
            _ => return Err("put paths in a regular, thin or black group".into()),
        };
        if slot.is_some() {
            return Err("each weight must have a single group".into());
        }
        *slot = Some(layers(group, size)?);
    }
    Ok(Drawing {
        name: name.to_owned(),
        disc: flag(root, "data-disc", false)?,
        base: identifier(root, "data-base")?,
        system: root.attribute("data-system").map(str::to_owned),
        draws: flag(root, "data-draw", true)?,
        size,
        regular: regular.ok_or("no regular group")?,
        thin,
        black,
    })
}

fn flag(node: Node<'_, '_>, key: &str, default: bool) -> Result<bool> {
    match node.attribute(key) {
        Some("true") => Ok(true),
        Some("false") => Ok(false),
        None => Ok(default),
        _ => Err(format!("{key} must be true or false")),
    }
}

fn identifier(node: Node<'_, '_>, key: &str) -> Result<Option<String>> {
    let Some(text) = node.attribute(key) else { return Ok(None) };
    if text.is_empty() || !text.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-') {
        return Err(format!("use lowercase letters, numbers and hyphens in {key}"));
    }
    Ok(Some(text.to_owned()))
}

fn positive(node: Node<'_, '_>, key: &str) -> Result<f64> {
    let Some(text) = node.attribute(key) else { return Ok(1.0) };
    text.parse::<f64>()
        .ok()
        .filter(|v| *v > 0.0 && *v <= 20.0)
        .ok_or_else(|| format!("{key} must be positive and at most 20"))
}

fn layers(group: Node<'_, '_>, size: f64) -> Result<Vec<Layer>> {
    let mut layers = Vec::new();
    let mut screens = Vec::new();
    for path in group.children().filter(Node::is_element) {
        let role = match (path.tag_name().name(), path.attribute("data-role")) {
            ("path", Some("line")) => Role::Line,
            ("path", Some("solid")) => Role::Solid,
            ("path", Some("screen")) => Role::Screen,
            ("path", Some("cut")) => Role::Cut,
            _ => return Err("each layer must be a path with data-role line, solid, screen or cut".into()),
        };
        let color = path.attribute("data-color").unwrap_or("label");
        if !matches!(color, "black" | "label" | "blue" | "green" | "red" | "orange" | "purple" | "gray") {
            return Err(format!("unknown data-color {color}"));
        }
        let level = path
            .attribute("data-level")
            .unwrap_or("1")
            .parse::<u8>()
            .ok()
            .filter(|level| (1..=3).contains(level))
            .ok_or("data-level must be 1, 2 or 3")?;
        let part = path.attribute("data-part");
        if !matches!(part, None | Some("slash" | "badge" | "enclosure")) {
            return Err("data-part must be slash, badge or enclosure".into());
        }
        let value = path.attribute("data-value");
        if let Some(text) = value
            && !text.parse::<f64>().is_ok_and(|v| (0.0..=1.0).contains(&v))
        {
            return Err("data-value must be a number from 0 to 1".into());
        }
        let filled = path.attribute("fill") != Some("none");
        let width = match path.attribute("stroke") {
            None | Some("none") => 0.0,
            Some(_) => positive(path, "stroke-width")?,
        };
        if !filled && width == 0.0 {
            return Err("a path must have a fill or a stroke".into());
        }
        let d = path.attribute("d").ok_or("each path needs a d attribute")?;
        let (outline, bounds) = outline(d)?;
        // A screen is opaque in multicolor. A matching outline is fine, but
        // anything inside it painted in its color would disappear.
        if role == Role::Screen {
            screens.push((color, d, bounds));
        } else if matches!(role, Role::Line | Role::Solid)
            && screens.iter().any(|&(tint, area, surface)| color == tint && d != area && surface.contains_rect(bounds))
        {
            return Err(format!("a part inside a {color} screen needs a different data-color"));
        }
        layers.push(Layer {
            role,
            level,
            color: color.to_owned(),
            path: scaled(&outline, size, Some(P::new(10.0, 10.0))),
            width,
            filled,
            even_odd: path.attribute("fill-rule") == Some("evenodd"),
            part: part.map(str::to_owned),
            shape: identifier(path, "data-shape")?,
            value: value.map(str::to_owned),
        });
    }
    if layers.is_empty() {
        return Err("each weight needs at least one path".into());
    }
    Ok(layers)
}

fn outline(d: &str) -> Result<(Outline, Rect)> {
    const COMMANDS: &str = "use only explicit absolute M, L, C and Z commands";
    let mut commands = 0;
    for c in d.bytes() {
        match c {
            b'M' | b'L' | b'C' | b'Z' => commands += 1,
            b'0'..=b'9' | b'.' | b',' | b'+' | b'-' | b'e' | b'E' => {}
            _ if c.is_ascii_whitespace() => {}
            _ => return Err(COMMANDS.into()),
        }
    }
    if !d.trim_start().starts_with('M') {
        return Err("a path must start with M".into());
    }
    let path = BezPath::from_svg(d).map_err(|e| format!("invalid path: {e}"))?;
    if path.elements().len() != commands {
        return Err(COMMANDS.into());
    }
    let bounds = path.control_box();
    // Leave ample room for control points outside the grid while rejecting
    // overflow and wildly misplaced coordinates before geometry operations.
    if !path.is_finite() || !Rect::new(-1024.0, -1024.0, 1024.0, 1024.0).contains_rect(bounds) {
        return Err("path coordinates are out of range for the 20 × 20 grid".into());
    }
    let mut outline = Vec::new();
    for subpath in path.subpaths() {
        let [PathEl::MoveTo(start), rest @ ..] = subpath else { return Err(COMMANDS.into()) };
        let mut current = *start;
        let mut segments = Vec::new();
        for &element in rest {
            let segment = match element {
                PathEl::LineTo(end) => Segment::Line(current, end),
                PathEl::CurveTo(a, b, end) => Segment::Curve(current, a, b, end),
                PathEl::ClosePath => break,
                _ => return Err(COMMANDS.into()),
            };
            current = segment.end();
            segments.push(segment);
        }
        if segments.is_empty() {
            return Err("a subpath must have at least one segment".into());
        }
        outline.push(Subpath { segments, closed: matches!(rest.last(), Some(PathEl::ClosePath)) });
    }
    Ok((outline, bounds))
}

//! A web symbol or Android drawable paints only the visible shapes. Subtract each
//! new layer from the ones below it, leaving a small overlap to avoid hairlines.

use crate::drawing::{Drawing, Role, Weight, regions};
use crate::geometry::{P, Subpath, bezier};
use crate::{Result, number};
use i_overlay::core::fill_rule::FillRule;
use i_overlay::core::overlay_rule::OverlayRule;
use i_overlay::float::simplify::SimplifyShape;
use i_overlay::float::single::SingleFloatOverlay;
use i_overlay::i_shape::base::data::Shapes;
use i_overlay::mesh::outline::offset::OutlineOffset;
use i_overlay::mesh::style::{LineJoin, OutlineStyle};
use kurbo::{Affine, BezPath, CubicBez, ParamCurve, PathEl, Rect, Vec2};

#[cfg(test)]
mod tests;

type Area = Shapes<[f64; 2]>;

/// Resolve overlaps and holes before cutting. Subdivide more finely than the
/// final 0.01-unit grid, especially for the small dots on a device.
fn polygons(outline: &[Subpath]) -> Area {
    let mut contours = Vec::new();
    kurbo::flatten(bezier(outline), 0.001, |el| match el {
        PathEl::MoveTo(p) => contours.push(vec![[p.x, p.y]]),
        PathEl::LineTo(p) => contours.last_mut().expect("a subpath starts with M").push([p.x, p.y]),
        _ => {}
    });
    contours.simplify_shape(FillRule::NonZero)
}

/// The cut under a solid must hide the whole part in every symbol weight.
pub(crate) fn sticks_out(front: &[Subpath], cut: &[Subpath]) -> bool {
    let left = polygons(front).overlay(&polygons(cut), OverlayRule::Difference, FillRule::NonZero);
    left.iter()
        .flatten()
        .flatten()
        .map(|&[x, y]| Rect::new(x, y, x, y))
        .reduce(|a, b| a.union(b))
        // Allow for rounding when the overlay maps the grid to integers and back.
        .is_some_and(|bounds| bounds.width().min(bounds.height()) >= 0.05 - 1e-7)
}

struct Part {
    screen: bool,
    level: u8,
    area: Area,
}

fn flattened(drawing: &Drawing, weight: Weight) -> Result<Vec<Part>> {
    let mut parts: Vec<Part> = Vec::new();
    for region in regions(drawing, weight)? {
        let area = polygons(&region.area);
        let layer = region.layer;
        if layer.role == Role::Cut {
            for part in &mut parts {
                part.area = part.area.overlay(&area, OverlayRule::Difference, FillRule::NonZero);
            }
            continue;
        }
        let screen = layer.role == Role::Screen;
        let level = layer.level;
        let same_color = |part: &Part| part.screen == screen && part.level == level;
        if parts.iter().any(|part| !same_color(part)) {
            // A painted edge conceals the overlap. An unpainted cut removes
            // its full area, including the edge.
            let hidden = area.outline(&OutlineStyle::new(-0.1).line_join(LineJoin::Round(0.2)));
            for part in parts.iter_mut().filter(|part| !same_color(part)) {
                part.area = part.area.overlay(&hidden, OverlayRule::Difference, FillRule::NonZero);
            }
        }
        if let Some(part) = parts.iter_mut().find(|part| same_color(part)) {
            part.area = part.area.overlay(&area, OverlayRule::Union, FillRule::NonZero);
        } else {
            parts.push(Part { screen, level, area });
        }
    }
    parts.retain(|part| !part.area.is_empty());
    parts.sort_by_key(|part| !part.screen);
    if parts.is_empty() {
        return Err("no visible part remains after the cuts".into());
    }
    Ok(parts)
}

/// Fit the two inner control points by least squares, measuring progress by
/// distance along the polygon. The endpoints stay on the clipped edges.
fn fit(points: &[P]) -> Option<CubicBez> {
    let mut lengths = vec![0.0];
    let mut length = 0.0;
    for edge in points.windows(2) {
        length += edge[0].distance(edge[1]);
        lengths.push(length);
    }
    if length == 0. {
        return None;
    }
    let start = points[0];
    let end = *points.last()?;
    let (mut aa, mut ab, mut bb) = (0., 0., 0.);
    let (mut u, mut v) = (Vec2::ZERO, Vec2::ZERO);
    for (&p, t) in points.iter().zip(&mut lengths) {
        *t /= length;
        let t = *t;
        let a = 3. * t * (1. - t) * (1. - t);
        let b = 3. * t * t * (1. - t);
        let delta = p - start.lerp(end, t * t * (3. - 2. * t));
        aa += a * a;
        ab += a * b;
        bb += b * b;
        u += delta * a;
        v += delta * b;
    }
    let det = aa * bb - ab * ab;
    if det <= 1e-12 {
        return None;
    }
    let curve = CubicBez::new(start, start + (u * bb - v * ab) / det, end + (v * aa - u * ab) / det, end);
    // The difference of two cubic curves lies in the convex hull of the
    // differences of their control points. This bounds the error everywhere
    // along each edge, including between vertices and at sharp corners.
    for (edge, t) in points.windows(2).zip(lengths.windows(2)) {
        let c = curve.subsegment(t[0]..t[1]);
        for (i, p) in [c.p0, c.p1, c.p2, c.p3].into_iter().enumerate() {
            if p.distance_squared(edge[0].lerp(edge[1], i as f64 / 3.)) > 0.005 * 0.005 {
                return None;
            }
        }
    }
    Some(curve)
}

fn trace(path: &mut BezPath, points: &[P]) {
    if points.len() <= 3 {
        for &p in &points[1..] {
            path.line_to(p);
        }
    } else if let Some(curve) = fit(points) {
        path.curve_to(curve.p1, curve.p2, curve.p3);
    } else {
        let mid = points.len() / 2;
        trace(path, &points[..=mid]);
        trace(path, &points[mid..]);
    }
}

/// A long straight edge can be drawn as a single line. Fit short runs of
/// points back to smooth curves to keep Android pathData and the sprite small.
fn path(area: &Area) -> BezPath {
    let mut path = BezPath::new();
    for contour in area.iter().flatten() {
        let mut points: Vec<_> = contour.iter().map(|&[x, y]| P::new(x, y)).collect();
        let Some(&first) = points.first() else { continue };
        points.push(first);
        path.move_to(first);
        let mut start = 0;
        for (i, edge) in points.windows(2).enumerate() {
            if edge[0].distance_squared(edge[1]) > 0.5 * 0.5 {
                trace(&mut path, &points[start..=i]);
                if i + 1 < contour.len() {
                    path.line_to(edge[1]);
                }
                start = i + 1;
            }
        }
        trace(&mut path, &points[start..]);
        path.close_path();
    }
    path
}

/// Absolute commands shared by SVG paths and Android pathData.
pub(crate) fn commands(path: &BezPath, digits: usize) -> String {
    write_commands(path, |x| number(x, digits))
}

fn clipped_commands(path: &BezPath) -> String {
    // The polygon overlay maps coordinates through an integer grid. Remove
    // that conversion noise before rounding a half step, so opposite edges
    // of the same stroke keep a consistent width when clipped separately.
    write_commands(path, |x| {
        let hundredths = (x * 1_000_000.).round() / 10_000.;
        number(hundredths.round_ties_even() / 100., 2)
    })
}

fn write_commands(path: &BezPath, coordinate: impl Fn(f64) -> String) -> String {
    let mut text = String::new();
    let point = |text: &mut String, p: P| {
        text.push_str(&coordinate(p.x));
        text.push(' ');
        text.push_str(&coordinate(p.y));
    };
    for el in path.iter() {
        match el {
            PathEl::MoveTo(p) => {
                text.push('M');
                point(&mut text, p);
            }
            PathEl::LineTo(p) => {
                text.push('L');
                point(&mut text, p);
            }
            PathEl::QuadTo(a, b) => {
                text.push('Q');
                point(&mut text, a);
                text.push(' ');
                point(&mut text, b);
            }
            PathEl::CurveTo(a, b, c) => {
                text.push('C');
                point(&mut text, a);
                text.push(' ');
                point(&mut text, b);
                text.push(' ');
                point(&mut text, c);
            }
            PathEl::ClosePath => text.push('Z'),
        }
    }
    text
}

fn drawable(drawing: &Drawing, parts: &[Part], screen: bool) -> Result<String> {
    let mut layers = parts.iter().filter(|part| part.screen == screen).map(|part| &part.area);
    let Some(first) = layers.next() else {
        let part = if screen { "screen" } else { "outline" };
        return Err(format!("no visible {part} for the Android drawable"));
    };
    let area = layers.fold(first.clone(), |a, b| a.overlay(b, OverlayRule::Union, FillRule::NonZero));
    // A larger icon gets a larger box. The stroke stays the same width as
    // the other icons when each drawable is displayed at its intrinsic size.
    let side = 20.0 * drawing.size;
    let origin = (side - 20.0) / 2.0;
    let data = clipped_commands(&(Affine::translate((origin, origin)) * path(&area)));
    if data.len() > 32_767 {
        return Err("pathData exceeds the Android string pool limit of 32,767 bytes".into());
    }
    let dp = number(24.0 * drawing.size, 2);
    let viewport = number(side, 2);
    let source = &drawing.name;
    Ok(format!(
        r#"<?xml version="1.0" encoding="utf-8"?>
<!-- Generated by trail-icons from Design/Icons/{source}.svg. Do not edit. -->
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="{dp}dp"
    android:height="{dp}dp"
    android:viewportWidth="{viewport}"
    android:viewportHeight="{viewport}">
  <path
      android:fillColor="@android:color/white"
      android:pathData="{data}"/>
</vector>
"#
    ))
}

pub(crate) fn android(drawing: &Drawing) -> Result<Vec<(String, String)>> {
    let name = format!("trail_{}", drawing.name.replace('-', "_"));
    let regular = flattened(drawing, Weight::REGULAR)?;
    let mut files = vec![(format!("{name}.xml"), drawable(drawing, &regular, false)?)];
    if drawing.disc {
        let thin = flattened(drawing, Weight::THIN)?;
        files.push((format!("{name}_outline.xml"), drawable(drawing, &thin, false)?));
        files.push((format!("{name}_screen.xml"), drawable(drawing, &thin, true)?));
    }
    Ok(files)
}

fn symbol(id: &str, parts: &[Part]) -> String {
    let mut svg = format!(r#"<symbol id="{id}" viewBox="0 0 20 20" overflow="visible">"#);
    for part in parts {
        let paint = if part.screen {
            r#"fill="var(--trail-icon-screen, currentColor)" fill-opacity="var(--trail-icon-screen-opacity, .28)""#
                .into()
        } else {
            format!(r#"fill="var(--trail-icon-{}, currentColor)""#, part.level)
        };
        let d = clipped_commands(&path(&part.area));
        svg.push_str(&format!(r#"<path {paint} d="{d}"/>"#));
    }
    svg.push_str("</symbol>");
    svg
}

pub(crate) fn web(drawing: &Drawing) -> Result<String> {
    let mut svg = symbol(&drawing.name, &flattened(drawing, Weight::REGULAR)?);
    if drawing.disc {
        svg.push('\n');
        svg.push_str(&symbol(&format!("{}-disc", drawing.name), &flattened(drawing, Weight::THIN)?));
    }
    Ok(svg)
}

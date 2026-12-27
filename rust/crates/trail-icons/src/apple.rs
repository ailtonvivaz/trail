//! SF Symbols interpolate corresponding points. Preserve the curves of each layer and
//! use transparent layers that clear what is behind them for the cuts.

use std::fmt::Write;

use kurbo::TranslateScale;

use crate::drawing::{Drawing, Layer, Role, Weight, regions};
use crate::flat::{commands, sticks_out};
use crate::geometry::{Guide, Outline, bezier, bounds};
use crate::{Result, number};

#[cfg(test)]
mod tests;

struct Part<'a> {
    layer: &'a Layer,
    area: Outline,
    guides: Vec<Guide>,
    group: usize,
}

fn ink(layer: &Layer) -> bool {
    matches!(layer.role, Role::Line | Role::Solid)
}

fn parts(drawing: &Drawing, weight: Weight) -> Result<Vec<Part<'_>>> {
    let mut parts: Vec<Part<'_>> = Vec::new();
    for region in regions(drawing, weight)? {
        let layer = region.layer;
        let mut group = 0;
        if let Some(last) = parts.last_mut() {
            let previous = last.layer;
            let joined = ink(previous)
                && ink(layer)
                && previous.level == layer.level
                && previous.color == layer.color
                && previous.part == layer.part
                && previous.value == layer.value;
            // A solid and a stroke move together but only the stroke has drawing guides.
            if joined && last.guides.is_empty() == region.guides.is_empty() {
                let offset = last.area.len() as f64;
                last.guides.extend(region.guides.into_iter().map(|g| Guide {
                    left: g.left + offset,
                    right: g.right + offset,
                    ..g
                }));
                last.area.extend(region.area);
                continue;
            }
            // A cut or a screen moves with the stroke over it.
            group = last.group + usize::from(!joined && ink(previous));
        }
        parts.push(Part { layer, area: region.area, guides: region.guides, group });
    }
    // The system bends closed strokes unless their outlines run counterclockwise.
    for part in &mut parts {
        for path in &mut part.area {
            *path = path.reversed();
        }
        for guide in &mut part.guides {
            *guide = guide.flipped();
        }
    }
    Ok(parts)
}

fn check_cuts(parts: &[Part<'_>], weight: Weight) -> Result<()> {
    for (cut, front) in parts.iter().zip(parts.iter().skip(1)) {
        if cut.layer.role == Role::Cut
            && cut.layer.part.is_none()
            && ink(front.layer)
            && front.guides.is_empty()
            && sticks_out(&front.area, &cut.area)
        {
            return Err(format!(
                "at {}, a part sticks out of the cut under it, which leaves a sliver of what is behind",
                weight.name
            ));
        }
    }
    Ok(())
}

fn color(layer: &Layer) -> String {
    match layer.color.as_str() {
        "black" => "black".into(),
        "label" => "labelColor".into(),
        name => format!("system{}{}Color", name[..1].to_ascii_uppercase(), &name[1..]),
    }
}

fn level(layer: &Layer) -> &'static str {
    ["primary", "secondary", "tertiary"][usize::from(layer.level - 1)]
}

fn styles(drawing: &Drawing, parts: &[Part<'_>]) -> String {
    let mut css = String::new();
    for (i, part) in parts.iter().enumerate() {
        let layer = part.layer;
        let tags = match layer.part.as_deref() {
            Some("slash") => format!("_slash trail.{}", drawing.name),
            Some("badge") => format!("_badge trail.{}", drawing.name),
            Some("enclosure") => {
                let shape = layer.shape.as_ref().map(|s| format!(" trail.shape.{s}")).unwrap_or_default();
                format!("_enclosure.stroke trail.{}{shape}", drawing.name)
            }
            _ => format!("trail.{}", drawing.base.as_ref().unwrap_or(&drawing.name)),
        };
        let mut clear =
            format!("-sfsymbols-clear-behind:true;-sfsymbols-motion-group:{};-sfsymbols-layer-tags:{tags}", part.group);
        if let Some(value) = &layer.value {
            write!(clear, ";-sfsymbols-variable-threshold:{value}").unwrap();
        }
        let hidden = format!("opacity:0.0;{clear}");
        let shown = if layer.role == Role::Cut { &hidden } else { &clear };
        // In one color the screen stays empty and still hides what is behind it.
        let mono = if layer.role == Role::Screen { &hidden } else { shown };
        writeln!(css, ".monochrome-{i} {{{mono}}}").unwrap();
        writeln!(css, ".multicolor-{i}:{} {{{shown}}}", color(layer)).unwrap();
        writeln!(css, ".hierarchical-{i}:{} {{{shown}}}", level(layer)).unwrap();
    }
    css
}

fn keyframes(guides: &[Guide]) -> String {
    let mut keys = String::from(" data-clipstroke-keyframes=\"0");
    for guide in guides {
        write!(
            keys,
            " {} {} {} {}",
            guide.kind,
            number(guide.progress, 5),
            number(guide.left, 5),
            number(guide.right, 5)
        )
        .unwrap();
    }
    keys.push('"');
    keys
}

struct Band {
    name: &'static str,
    baseline: f64,
    capline: f64,
    scale: f64,
    line: f64,
}

// At medium scale one grid unit is 5.65 points in the 100 pt template.
// The strokes grow less than the symbol, so the small scale is a little heavier.
const BANDS: [Band; 3] = [
    Band { name: "S", baseline: 696.0, capline: 625.541, scale: 0.7727, line: 1.1 },
    Band { name: "M", baseline: 1126.0, capline: 1055.54, scale: 1.0, line: 1.0 },
    Band { name: "L", baseline: 1556.0, capline: 1485.54, scale: 1.28, line: 0.9 },
];
const LEFT: f64 = 1392.0;

pub(crate) fn symbol(drawing: &Drawing) -> Result<String> {
    let mut css = String::new();
    let mut guides = String::new();
    let mut margins = String::new();
    let mut glyphs = String::new();
    let mut signature = None;
    for band in BANDS {
        let center = (band.baseline + band.capline) / 2.0;
        let scale = 5.65 * band.scale;
        for (line, y) in [("Baseline", band.baseline), ("Capline", band.capline)] {
            writeln!(guides, r#"<line id="{line}-{}" x1="263" x2="3036" y1="{y}" y2="{y}"/>"#, band.name).unwrap();
        }
        for mut weight in [Weight::ULTRALIGHT, Weight::SYMBOL, Weight::BLACK] {
            weight.line *= band.line;
            let parts = parts(drawing, weight)?;
            if band.name == "M" {
                check_cuts(&parts, weight)?;
                if css.is_empty() {
                    css = styles(drawing, &parts);
                }
            }
            let id = format!("{}-{}", weight.name, band.name);
            let rect = parts
                .iter()
                .filter(|p| p.layer.role != Role::Cut)
                .map(|p| bounds(&p.area))
                .reduce(|a, b| a.union(b))
                .ok_or("a symbol needs at least one visible layer")?;
            let place = TranslateScale::new((LEFT - rect.x0 * scale, center - 10.0 * scale).into(), scale);
            let mut layout = String::new();
            writeln!(glyphs, r#"<g id="{id}">"#).unwrap();
            for (i, part) in parts.iter().enumerate() {
                let d = commands(&(place * bezier(&part.area)), 2);
                layout.extend(d.chars().filter(char::is_ascii_alphabetic));
                layout.push('|');
                let keys =
                    if drawing.draws && !part.guides.is_empty() { keyframes(&part.guides) } else { String::new() };
                writeln!(glyphs,
                    r#"<path class="monochrome-{i} multicolor-{i}:{} hierarchical-{i}:{} SFSymbolsPreview007AFF" d="{d}"{keys}/>"#,
                    color(part.layer), level(part.layer)
                ).unwrap();
            }
            glyphs.push_str("</g>\n");
            if let Some(reference) = &signature {
                if reference != &layout {
                    return Err(format!("{id} has different points, the system could not interpolate the weights"));
                }
            } else {
                signature = Some(layout);
            }
            for (side, x) in [("left", LEFT - 3.0), ("right", LEFT + rect.width() * scale + 3.0)] {
                let x = number(x, 3);
                writeln!(
                    margins,
                    r#"<line id="{side}-margin-{id}" x1="{x}" x2="{x}" y1="{}" y2="{}"/>"#,
                    number(center - 60.0, 3),
                    number(center + 60.0, 3)
                )
                .unwrap();
            }
        }
    }
    Ok(format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!--Generated by trail-icons from Design/Icons/{}.svg. Do not edit.-->
<svg version="1.1" xmlns="http://www.w3.org/2000/svg" width="3300" height="2200">
<style>
{css}</style>
<g id="Notes"><rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/>
<text id="template-version" x="3036" y="1933">Template v.7.0</text></g>
<g id="Guides">
{guides}{margins}</g>
<g id="Symbols">
{glyphs}</g>
</svg>
"#,
        drawing.name
    ))
}

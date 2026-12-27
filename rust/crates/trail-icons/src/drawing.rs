//! A drawing is a stack of paths in paint order. Every output format uses the same
//! filled regions, including the weights a device uses on its disc.

use crate::Result;
use crate::geometry::{Guide, Outline, bounds, mix, nonzero, oriented, scaled, stroke};

mod svg;
pub(crate) use svg::read;

#[cfg(test)]
mod tests;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Role {
    Line,
    Solid,
    Screen,
    Cut,
}

pub(crate) struct Layer {
    pub(crate) role: Role,
    pub(crate) level: u8,
    pub(crate) color: String,
    pub(crate) path: Outline,
    /// Width of the regular stroke on the grid, zero for a plain fill.
    pub(crate) width: f64,
    pub(crate) filled: bool,
    pub(crate) even_odd: bool,
    pub(crate) part: Option<String>,
    pub(crate) shape: Option<String>,
    pub(crate) value: Option<String>,
}

pub(crate) struct Drawing {
    pub(crate) name: String,
    pub(crate) disc: bool,
    pub(crate) base: Option<String>,
    pub(crate) system: Option<String>,
    pub(crate) draws: bool,
    pub(crate) size: f64,
    pub(crate) regular: Vec<Layer>,
    pub(crate) thin: Option<Vec<Layer>>,
    pub(crate) black: Option<Vec<Layer>>,
}

/// Folding phones have separate drawings for different weights. Their control
/// points move towards the specified drawing, past it for amounts larger than one.
#[derive(Clone, Copy)]
enum Towards {
    Thin(f64),
    Black(f64),
}

#[derive(Clone, Copy)]
pub(crate) struct Weight {
    pub(crate) name: &'static str,
    pub(crate) line: f64,
    solid: f64,
    dot: f64,
    gap: f64,
    towards: Option<Towards>,
}

impl Weight {
    pub(crate) const REGULAR: Self = Self { name: "Regular", line: 1.0, solid: 1.0, dot: 1.0, gap: 1.0, towards: None };
    pub(crate) const THIN: Self = Self { name: "Thin", line: 0.45, towards: Some(Towards::Thin(1.4)), ..Self::REGULAR };
    /// A regular symbol sits a little larger on the grid, with a proportionately finer stroke.
    pub(crate) const SYMBOL: Self = Self { line: 0.9, towards: Some(Towards::Thin(0.3)), ..Self::REGULAR };
    /// The system draws thin 15% of the way from the ultralight master to regular.
    pub(crate) const ULTRALIGHT: Self =
        Self { name: "Ultralight", line: 0.335, towards: Some(Towards::Thin(1.7)), ..Self::REGULAR };
    pub(crate) const BLACK: Self =
        Self { name: "Black", line: 1.8, solid: 1.5, dot: 1.25, gap: 0.8, towards: Some(Towards::Black(1.0)) };
}

pub(crate) struct Region<'a> {
    pub(crate) layer: &'a Layer,
    pub(crate) area: Outline,
    pub(crate) guides: Vec<Guide>,
}

pub(crate) fn regions(drawing: &Drawing, weight: Weight) -> Result<Vec<Region<'_>>> {
    let moved = match weight.towards {
        Some(Towards::Thin(amount)) => drawing.thin.as_ref().map(|layers| (layers, amount)),
        Some(Towards::Black(amount)) => drawing.black.as_ref().map(|layers| (layers, amount)),
        None => None,
    };
    if let Some((layers, amount)) = moved {
        if layers.len() != drawing.regular.len() {
            return Err("its weights have different layers".into());
        }
        return drawing
            .regular
            .iter()
            .zip(layers)
            .map(|(layer, other)| {
                if layer.width != 0.0 || other.width != 0.0 || layer.role != other.role {
                    return Err("weights need matching layers made of filled paths".into());
                }
                let path = mix(&layer.path, &other.path, amount)?;
                let area = if layer.even_odd { nonzero(path) } else { oriented(path) };
                Ok(Region { layer, area, guides: Vec::new() })
            })
            .collect();
    }
    drawing.regular.iter().map(|layer| region(layer, weight)).collect()
}

fn region(layer: &Layer, weight: Weight) -> Result<Region<'_>> {
    let mut area = Vec::new();
    let mut guides = Vec::new();
    if layer.filled {
        area = if layer.even_odd || layer.path.len() == 1 {
            nonzero(layer.path.clone())
        } else {
            oriented(layer.path.clone())
        };
        if layer.role == Role::Solid && layer.width == 0.0 {
            let size = bounds(&area);
            if size.width().max(size.height()) <= 3.5 {
                area = scaled(&area, weight.dot, None);
            }
        }
    }
    if layer.width > 0.0 {
        // Cuts are measured relative to a regular line. Only the extra gap
        // shrinks as the stroke gets heavier.
        const LINE: f64 = 1.55;
        let width = match layer.role {
            Role::Cut => (layer.width - LINE) * weight.gap + LINE * weight.line,
            Role::Line => layer.width * weight.line,
            Role::Solid | Role::Screen => layer.width * weight.solid,
        };
        let (outline, drawn) = stroke(&layer.path, width);
        let first = outline.first().ok_or("a stroke needs a nonzero segment")?.area();
        let turned = oriented(outline);
        if !layer.filled {
            guides =
                if first * turned[0].area() > 0.0 { drawn } else { drawn.into_iter().map(Guide::flipped).collect() };
        }
        area.extend(turned);
    }
    Ok(Region { layer, area, guides })
}

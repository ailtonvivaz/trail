//! Rasterize a bounded subset of Android launcher drawables. No APK code, external
//! lookup, font, theme or host file is needed. An unsupported layer drops the icon.
use std::collections::BTreeMap;

use image::{ImageEncoder, Pixel, Rgba, RgbaImage, codecs::png::PngEncoder};
use zeno::{Angle, Command, Fill, Mask, PathData, Transform};

use super::{
    AndroidAPKPackageIdentifier, MalformedManifest, REFERENCE, ReadResult, STRING, attributes, contents, lookup, next,
    resource_string, u32_at,
};

const SIDE: u32 = 128;
const XML_LIMIT: usize = 256 * 1024;
const MAX_NODES: usize = 128;
const MAX_COMMANDS: usize = 4096;

struct Node {
    name: String,
    values: BTreeMap<String, (u8, u32)>,
    depth: usize,
}

impl Node {
    fn number(&self, key: &str, fallback: f32) -> ReadResult<f32> {
        let number = match self.values.get(key) {
            None => fallback,
            Some((4, raw)) => f32::from_bits(*raw),
            Some((16 | 17, raw)) => *raw as i32 as f32,
            _ => return Err(MalformedManifest),
        };
        if !number.is_finite() || number.abs() > 65536. {
            return Err(MalformedManifest);
        }
        Ok(number)
    }

    fn color(&self, key: &str) -> ReadResult<Rgba<u8>> {
        let Some((28..=31, raw)) = self.values.get(key) else { return Err(MalformedManifest) };
        let [alpha, red, green, blue] = raw.to_be_bytes();
        Ok(Rgba([red, green, blue, alpha]))
    }
}

fn nodes(data: &[u8]) -> ReadResult<(Vec<Node>, Option<&[u8]>)> {
    if data.len() > XML_LIMIT {
        return Err(MalformedManifest);
    }
    let mut strings = None;
    let mut cursor = contents(data)?;
    let mut items = Vec::new();
    let mut stack = Vec::new();
    while let Some((kind, chunk)) = next(&mut cursor)? {
        match kind {
            1 if strings.is_none() => strings = Some(chunk),
            0x0102 => {
                if stack.len() >= 12 || items.len() >= MAX_NODES || (!items.is_empty() && stack.is_empty()) {
                    return Err(MalformedManifest);
                }
                let id = u32_at(chunk, 20)?;
                let name = resource_string(strings, id)?;
                let mut values = BTreeMap::new();
                for (i, attr) in attributes(chunk)?.enumerate() {
                    if i >= 32 {
                        return Err(MalformedManifest);
                    }
                    let key = resource_string(strings, u32_at(attr, 4)?)?;
                    if key.len() > 64 {
                        return Err(MalformedManifest);
                    }
                    values.insert(key, (attr[15], u32_at(attr, 16)?));
                }
                items.push(Node { name, values, depth: stack.len() });
                stack.push(id);
            }
            0x0103 if stack.pop() != Some(u32_at(chunk, 20)?) => return Err(MalformedManifest),
            _ => {}
        }
    }
    if items.is_empty() || !stack.is_empty() {
        return Err(MalformedManifest);
    }
    Ok((items, strings))
}

pub(super) fn render(archive: &[u8], table: &[u8], root: &[u8]) -> ReadResult<Option<Vec<u8>>> {
    let (items, strings) = nodes(root)?;
    let mut canvas = RgbaImage::new(SIDE, SIDE);
    match items[0].name.as_str() {
        "adaptive-icon" => {
            for layer in ["background", "foreground"] {
                let item = items.iter().find(|item| item.depth == 1 && item.name == layer).ok_or(MalformedManifest)?;
                let Some((REFERENCE, id)) = item.values.get("drawable") else { return Ok(None) };
                let Some(path) = lookup(table, *id, false)? else { return Ok(None) };
                if !path.ends_with(".xml") {
                    return Ok(None);
                }
                let data = AndroidAPKPackageIdentifier::entry(archive, &path, XML_LIMIT)?;
                let (nested, pool) = nodes(&data)?;
                match nested[0].name.as_str() {
                    "vector" => vector(&mut canvas, &nested, pool, 1.5)?,
                    "shape" if layer == "background" && nested.len() == 2 => background(&mut canvas, &nested[1])?,
                    _ => return Ok(None),
                }
            }
        }
        "vector" => vector(&mut canvas, &items, strings, 1.)?,
        _ => return Ok(None),
    }
    let mut png = Vec::new();
    PngEncoder::new(&mut png)
        .write_image(canvas.as_raw(), SIDE, SIDE, image::ExtendedColorType::Rgba8)
        .map_err(|_| MalformedManifest)?;
    Ok(Some(png))
}

fn background(canvas: &mut RgbaImage, item: &Node) -> ReadResult<()> {
    let (start, end) = match item.name.as_str() {
        "solid" => (item.color("color")?, item.color("color")?),
        "gradient" if item.number("type", 0.)? == 0. && !item.values.contains_key("centerColor") => {
            (item.color("startColor")?, item.color("endColor")?)
        }
        _ => return Err(MalformedManifest),
    };
    // Android's eight gradient directions have exact endpoints, including on the diagonals.
    let (dx, dy): (f32, f32) = match item.number("angle", 0.)?.rem_euclid(360.) {
        0. => (1., 0.),
        45. => (1., -1.),
        90. => (0., -1.),
        135. => (-1., -1.),
        180. => (-1., 0.),
        225. => (-1., 1.),
        270. => (0., 1.),
        315. => (1., 1.),
        _ => return Err(MalformedManifest),
    };
    let span = (dx.abs() + dy.abs()) * (SIDE - 1) as f32;
    for (x, y, pixel) in canvas.enumerate_pixels_mut() {
        let middle = (SIDE - 1) as f32 / 2.;
        let t = (0.5 + ((x as f32 - middle) * dx + (y as f32 - middle) * dy) / span).clamp(0., 1.);
        for i in 0..4 {
            pixel[i] = (start[i] as f32 * (1. - t) + end[i] as f32 * t).round() as u8;
        }
    }
    Ok(())
}

fn vector(canvas: &mut RgbaImage, items: &[Node], pool: Option<&[u8]>, zoom: f32) -> ReadResult<()> {
    let size = SIDE as f32;
    let w = items[0].number("viewportWidth", 0.)?;
    let h = items[0].number("viewportHeight", 0.)?;
    if w <= 0. || h <= 0. {
        return Err(MalformedManifest);
    }
    // Adaptive artwork draws into a 108 dp canvas, of which the central 72 dp are visible.
    let offset = size * (1. - zoom) / 2.;
    let mut transforms = vec![Transform::scale(zoom * size / w, zoom * size / h).then_translate(offset, offset)];
    let mut remaining = MAX_COMMANDS;
    for item in &items[1..] {
        transforms.truncate(item.depth);
        let parent = transforms.last().ok_or(MalformedManifest)?;
        match item.name.as_str() {
            "group" => {
                let x = item.number("pivotX", 0.)?;
                let y = item.number("pivotY", 0.)?;
                let t = Transform::translation(-x, -y)
                    .then_scale(item.number("scaleX", 1.)?, item.number("scaleY", 1.)?)
                    .then_rotate(Angle::from_degrees(item.number("rotation", 0.)?))
                    .then_translate(x + item.number("translateX", 0.)?, y + item.number("translateY", 0.)?)
                    .then(parent);
                transforms.push(t);
            }
            "path" if !item.values.contains_key("strokeColor") => {
                let Some((STRING, index)) = item.values.get("pathData") else { return Err(MalformedManifest) };
                let path = resource_string(pool, *index)?;
                let mut color = item.color("fillColor")?;
                color[3] = (color[3] as f32 * item.number("fillAlpha", 1.)?.clamp(0., 1.)).round() as u8;
                let fill = if item.number("fillType", 0.)? == 1. { Fill::EvenOdd } else { Fill::NonZero };
                paint(canvas, &path, parent, color, fill, &mut remaining)?;
            }
            _ => return Err(MalformedManifest),
        }
    }
    if remaining == MAX_COMMANDS {
        return Err(MalformedManifest);
    }
    Ok(())
}

fn paint(
    canvas: &mut RgbaImage,
    path: &str,
    t: &Transform,
    color: Rgba<u8>,
    fill: Fill,
    budget: &mut usize,
) -> ReadResult<()> {
    zeno::validate_svg(path).map_err(|_| MalformedManifest)?;
    let mut commands = Vec::new();
    let valid = |p: zeno::Point| p.x.abs() <= 4096. && p.y.abs() <= 4096.;
    for cmd in path.commands() {
        *budget = budget.checked_sub(1).ok_or(MalformedManifest)?;
        let transformed = cmd.transform(t);
        match transformed {
            Command::LineTo(p) | Command::MoveTo(p) if valid(p) => (),
            Command::QuadTo(a, b) if valid(a) && valid(b) => (),
            Command::CurveTo(a, b, c) if valid(a) && valid(b) && valid(c) => (),
            Command::Close => (),
            _ => return Err(MalformedManifest),
        }
        commands.push(transformed);
    }
    if !matches!(commands.first(), Some(Command::MoveTo(_))) {
        return Err(MalformedManifest);
    }
    let (mask, _) = Mask::new(&commands).style(fill).size(SIDE, SIDE).render();
    for (pixel, coverage) in canvas.pixels_mut().zip(mask) {
        let mut source = color;
        source[3] = ((color[3] as u16 * coverage as u16) / 255) as u8;
        pixel.blend(&source);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn instance_presentation_renders_holes_and_rejects_unbounded_paths() {
        let mut pixels = RgbaImage::new(SIDE, SIDE);
        let red = Rgba([255, 0, 0, 255]);
        let mut budget = 40;
        let path = "M8 8 H120 V120 H8 Z M24 24 H104 V104 H24 Z";
        paint(&mut pixels, path, &Transform::IDENTITY, red, Fill::EvenOdd, &mut budget).unwrap();
        assert_eq!(*pixels.get_pixel(14, 28), red);
        assert_eq!(pixels.get_pixel(50, 50)[3], 0);
        assert!(paint(&mut pixels, path, &Transform::scale(100., 100.), red, Fill::NonZero, &mut budget).is_err());
        assert!(paint(&mut pixels, path, &Transform::IDENTITY, red, Fill::NonZero, &mut 1).is_err());
    }

    #[test]
    fn instance_presentation_gradients_follow_android_coordinates() {
        let mut pixels = RgbaImage::new(SIDE, SIDE);
        let item = Node {
            name: "gradient".to_owned(),
            depth: 1,
            values: BTreeMap::from([
                ("angle".into(), (16, 315)),
                ("startColor".into(), (28, 0xff000000)),
                ("endColor".into(), (28, 0xffffffff)),
            ]),
        };
        background(&mut pixels, &item).unwrap();
        assert_eq!(pixels.get_pixel(0, 0)[0], 0);
        assert_eq!(pixels.get_pixel(SIDE - 1, SIDE - 1)[0], 255);
        assert_eq!(pixels.get_pixel(SIDE - 1, 0)[0], 128);
    }
}

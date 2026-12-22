//! The chrome's buttons around its case: where each cap goes, where it is pressed and what the
//! client draws for it.

use std::collections::HashMap;

use trail_logging::LogValue;
use trail_runtime::{
    DeviceFrameButton, DeviceFrameButtonArtwork, DeviceFrameButtonWell, DeviceFrameInlineImage, HardwareButton,
    ScreenPixelSize, ScreenRect,
};

use crate::LOG;
use crate::chrome_manifest::{ButtonAlign, ButtonAnchor, DeviceKitButton, ManifestButton, hardware_button_named};
use crate::error::FrameResult;
use crate::geometry::{RENDER_SCALE, signed_artwork_pixels};
use crate::rendering::{IosDeviceFrameNineSlicePiece, IosDeviceFrameRaster, IosDeviceFrameRendering};

/// Chrome points a button's well reaches past the cap's travel, for the rim drawn around it.
const WELL_MARGIN_POINTS: f64 = 4.0;

/// A hardware button's HID usage, as the DeviceKit chrome declares it (`usagePage`, `usage`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosHardwareButtonUsage {
    pub page: u64,
    pub code: u64,
}

/// Only `button` inputs: a `switch` (the ringer) holds a position and a `crown` turns, neither is
/// a press. Home stays the Session's own `home` action.
pub(crate) fn hardware_button_usages(inputs: &[ManifestButton]) -> HashMap<HardwareButton, IosHardwareButtonUsage> {
    let mut usages = HashMap::new();
    for input in inputs.iter().filter(|input| input.kind.as_deref() == Some("button")) {
        if let Some(button) = input.name.as_deref().and_then(hardware_button_named)
            && let (Some(page), Some(code)) = (input.usage_page, input.usage)
            && page > 0
            && code > 0
        {
            usages.insert(button, IosHardwareButtonUsage { page, code });
        }
    }
    usages
}

pub(crate) type LoadRaster<'a> = dyn FnMut(&str) -> FrameResult<IosDeviceFrameRaster> + 'a;

/// What the buttons are placed around.
pub(crate) struct Case<'a> {
    pub raster: IosDeviceFrameRaster,
    pub frame_size: ScreenPixelSize,
    pub display_rect: ScreenRect,
    /// The composite's upscale.
    pub scale: f64,
    pub renderer: &'a dyn IosDeviceFrameRendering,
}

/// Puts the chrome's buttons around its case. A button Trail presses keeps its cap apart, as
/// artwork the client slides out under the pointer and swaps while held; the others are drawn into
/// the shell, slid out so they read. Caps behind the case show only where it is fully transparent.
/// A button whose artwork fails is left out.
pub(crate) fn place_buttons(
    buttons: &[DeviceKitButton],
    case: Case<'_>,
    load: &mut LoadRaster<'_>,
) -> FrameResult<(IosDeviceFrameRaster, Vec<DeviceFrameButton>)> {
    let mut behind = Vec::new();
    let mut over = Vec::new();
    let mut pressable = Vec::new();
    for button in buttons {
        match place(button, &case, load) {
            Ok(Placed::Pressable(button)) => pressable.push(button),
            Ok(Placed::Behind(piece)) => behind.push(piece),
            Ok(Placed::Over(piece)) => over.push(piece),
            Ok(Placed::Outside) => LOG.debug(
                "iOS DeviceKit button artwork falls outside its frame",
                &[("image", LogValue::private(&button.image))],
            ),
            Err(error) => LOG.debug(
                "iOS DeviceKit optional button artwork failed",
                &[("image", LogValue::private(&button.image)), ("error", LogValue::error(&error))],
            ),
        }
    }
    let composed = if behind.is_empty() && over.is_empty() {
        case.raster
    } else {
        case.renderer.compose_held_back(case.frame_size, &behind, &case.raster, &over)?
    };
    Ok((composed, pressable))
}

enum Placed {
    Pressable(DeviceFrameButton),
    Behind(IosDeviceFrameNineSlicePiece),
    Over(IosDeviceFrameNineSlicePiece),
    Outside,
}

fn place(button: &DeviceKitButton, case: &Case<'_>, load: &mut LoadRaster<'_>) -> FrameResult<Placed> {
    let cap = load(&button.image)?;
    if let Some(hardware_button) = button.button
        && let Some(rest) = destination(button, cap.pixel_size, case, false)?
        && let Some(hit) = hit_rect(button, cap.pixel_size, case)?
    {
        let revealed = destination(button, cap.pixel_size, case, true)?.unwrap_or(rest);
        return Ok(Placed::Pressable(DeviceFrameButton {
            button: hardware_button,
            rect: hit,
            artwork: Some(artwork(button, &cap, rest, revealed, case, load)?),
        }));
    }
    let Some(destination) = visible_destination(button, cap.pixel_size, case)? else {
        return Ok(Placed::Outside);
    };
    let piece = IosDeviceFrameNineSlicePiece { raster: cap, destination_rect: destination };
    Ok(if button.on_top { Placed::Over(piece) } else { Placed::Behind(piece) })
}

fn artwork(
    button: &DeviceKitButton,
    cap: &IosDeviceFrameRaster,
    rest: ScreenRect,
    revealed: ScreenRect,
    case: &Case<'_>,
    load: &mut LoadRaster<'_>,
) -> FrameResult<DeviceFrameButtonArtwork> {
    let inline = |raster: &IosDeviceFrameRaster| DeviceFrameInlineImage::new(raster.pixel_size, raster.png.clone());
    let pressed_image =
        button.image_down.as_deref().and_then(|name| match load(name).and_then(|down| Ok(inline(&down)?)) {
            Ok(image) => Some(image),
            Err(error) => {
                LOG.debug(
                    "iOS DeviceKit pressed button artwork failed",
                    &[("image", LogValue::private(name)), ("error", LogValue::error(&error))],
                );
                None
            }
        });
    let mut artwork = DeviceFrameButtonArtwork {
        rest_rect: rest,
        revealed_rect: revealed,
        image: inline(cap)?,
        pressed_image,
        well: None,
    };
    if !button.on_top {
        // Whole pixels, with room past the travel for the rim the client draws around the cap.
        let travel = artwork.travel_rect();
        let margin = RENDER_SCALE * WELL_MARGIN_POINTS;
        let size = case.raster.pixel_size;
        let min_x = (travel.x - margin).floor().max(0.0);
        let min_y = (travel.y - margin).floor().max(0.0);
        let max_x = (travel.x + travel.width + margin).ceil().min(size.width as f64);
        let max_y = (travel.y + travel.height + margin).ceil().min(size.height as f64);
        let rect = ScreenRect::new(min_x, min_y, max_x - min_x, max_y - min_y)?;
        if let Some(well) = case.renderer.transparent_well(&case.raster, &rect)? {
            artwork.well = Some(DeviceFrameButtonWell { rect, image: inline(&well)? });
        }
    }
    Ok(artwork)
}

/// Where a button drawn into the shell goes. At DeviceKit's resting offset a button sticks out
/// 1 pt past the casing, so it reads as absent; the Simulator slides it to `rollover` under the
/// pointer. A frame is one still image, so the button sits at `rollover` for good. Falls back to
/// the resting place when the revealed one leaves the frame.
fn visible_destination(
    button: &DeviceKitButton,
    size: ScreenPixelSize,
    case: &Case<'_>,
) -> FrameResult<Option<ScreenRect>> {
    match destination(button, size, case, true)? {
        Some(revealed) => Ok(Some(revealed)),
        None => destination(button, size, case, false),
    }
}

/// The cap's rect at rest or slid out; `None` when it leaves the frame.
fn destination(
    button: &DeviceKitButton,
    size: ScreenPixelSize,
    case: &Case<'_>,
    rollover: bool,
) -> FrameResult<Option<ScreenRect>> {
    let point_x = if rollover { button.rollover_x.unwrap_or(button.x) } else { button.x };
    let point_y = if rollover { button.rollover_y.unwrap_or(button.y) } else { button.y };
    let offset_x = signed_artwork_pixels(point_x * case.scale)? as f64;
    let offset_y = signed_artwork_pixels(point_y * case.scale)? as f64;
    let (width, height) = (size.width as f64, size.height as f64);
    let (frame_width, frame_height) = (case.frame_size.width as f64, case.frame_size.height as f64);
    let (x, y) = match button.anchor {
        ButtonAnchor::Left => (offset_x, offset_y),
        ButtonAnchor::Right => (frame_width + offset_x - width, offset_y),
        ButtonAnchor::Top => (aligned_offset(button.align, offset_x, width, frame_width), offset_y),
        ButtonAnchor::Bottom => {
            (aligned_offset(button.align, offset_x, width, frame_width), frame_height + offset_y - height)
        }
    };
    if !(x >= 0.0 && y >= 0.0 && x + width <= frame_width && y + height <= frame_height) {
        return Ok(None);
    }
    Ok(Some(ScreenRect::new(x, y, width, height)?))
}

/// Where a person presses a button: its resting place joined with where the Simulator slides it
/// out under the pointer, kept inside the frame. `None` when neither fits.
fn hit_rect(button: &DeviceKitButton, size: ScreenPixelSize, case: &Case<'_>) -> FrameResult<Option<ScreenRect>> {
    let resting = destination(button, size, case, false)?;
    let revealed = destination(button, size, case, true)?;
    let union = [resting, revealed].into_iter().flatten().fold(None, |union, rect| {
        let (right, bottom) = (rect.x + rect.width, rect.y + rect.height);
        Some(match union {
            None => (rect.x, rect.y, right, bottom),
            Some((min_x, min_y, max_x, max_y)) => {
                (f64::min(min_x, rect.x), f64::min(min_y, rect.y), f64::max(max_x, right), f64::max(max_y, bottom))
            }
        })
    });
    let Some((mut min_x, mut min_y, mut max_x, mut max_y)) = union else { return Ok(None) };
    let display = &case.display_rect;
    // Never over the screen: a press there belongs to the live surface. The button keeps only the
    // band between the frame's edge and the display, on its own side.
    match button.anchor {
        ButtonAnchor::Left => max_x = max_x.min(display.x),
        ButtonAnchor::Right => min_x = min_x.max(display.x + display.width),
        ButtonAnchor::Top => max_y = max_y.min(display.y),
        ButtonAnchor::Bottom => min_y = min_y.max(display.y + display.height),
    }
    if !(max_x - min_x >= 1.0 && max_y - min_y >= 1.0) {
        return Ok(None);
    }
    Ok(Some(ScreenRect::new(min_x, min_y, max_x - min_x, max_y - min_y)?))
}

fn aligned_offset(align: ButtonAlign, offset: f64, item: f64, container: f64) -> f64 {
    match align {
        ButtonAlign::Leading => offset,
        ButtonAlign::Trailing => container - item + offset,
        ButtonAlign::Center => (container - item) / 2.0 + offset,
    }
}

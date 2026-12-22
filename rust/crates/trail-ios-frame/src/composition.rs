//! Putting pieces, padding and buttons together into the unturned shell.

use std::collections::HashMap;

use trail_runtime::{ScreenPixelSize, ScreenRect};

use crate::button_placement::{Case, place_buttons};
use crate::chrome_manifest::{DeviceKitDevicePadding, DeviceKitNineSliceStrategy};
use crate::chrome_source::DeviceKitFrameSource;
use crate::error::{FrameResult, IosDeviceFrameResolutionError};
use crate::geometry::{NaturalFrame, NineSlicePlan, RENDER_SCALE, padding_pixels, rect};
use crate::rendering::{
    IosDeviceFrameNineSliceComposition, IosDeviceFrameNineSlicePiece, IosDeviceFrameRaster, IosDeviceFrameRendering,
};

/// Renders each piece of one chrome once.
struct Pieces<'a> {
    source: &'a DeviceKitFrameSource,
    renderer: &'a dyn IosDeviceFrameRendering,
    scale: f64,
    rendered: HashMap<String, IosDeviceFrameRaster>,
}

impl<'a> Pieces<'a> {
    fn new(source: &'a DeviceKitFrameSource, renderer: &'a dyn IosDeviceFrameRendering, scale: f64) -> Self {
        Self { source, renderer, scale, rendered: HashMap::new() }
    }

    fn raster(&mut self, name: &str) -> FrameResult<IosDeviceFrameRaster> {
        if let Some(cached) = self.rendered.get(name) {
            return Ok(cached.clone());
        }
        let rendered = self.renderer.render_pdf(&self.source.pdf_path(name)?, RENDER_SCALE * self.scale)?;
        self.rendered.insert(name.to_owned(), rendered.clone());
        Ok(rendered)
    }
}

/// The nine-slice shell of `plan` with its buttons around it.
pub(crate) fn nine_slice_frame(
    plan: NineSlicePlan,
    nine_slice: &DeviceKitNineSliceStrategy,
    source: &DeviceKitFrameSource,
    renderer: &dyn IosDeviceFrameRendering,
) -> FrameResult<NaturalFrame> {
    let assets = &nine_slice.assets;
    let mut pieces = Pieces::new(source, renderer, 1.0);

    let top_left = pieces.raster(&assets.top_left)?;
    let top = pieces.raster(&assets.top)?;
    let top_right = pieces.raster(&assets.top_right)?;
    let right = pieces.raster(&assets.right)?;
    let bottom_right = pieces.raster(&assets.bottom_right)?;
    let bottom = pieces.raster(&assets.bottom)?;
    let bottom_left = pieces.raster(&assets.bottom_left)?;
    let left = pieces.raster(&assets.left)?;

    let left_width = top_left.pixel_size.width.max(bottom_left.pixel_size.width);
    let right_width = top_right.pixel_size.width.max(bottom_right.pixel_size.width);
    let top_height = top_left.pixel_size.height.max(top_right.pixel_size.height);
    let bottom_height = bottom_left.pixel_size.height.max(bottom_right.pixel_size.height);
    // The pieces tile the body, not the whole frame: the padding around it belongs to the buttons.
    let body_x = plan.body_rect.x as i64;
    let body_y = plan.body_rect.y as i64;
    let body_width = plan.body_rect.width as i64;
    let body_height = plan.body_rect.height as i64;
    if !(body_width > left_width + right_width && body_height > top_height + bottom_height) {
        return Err(IosDeviceFrameResolutionError::InvalidNineSlice);
    }

    let middle_width = body_width - left_width - right_width;
    let middle_height = body_height - top_height - bottom_height;
    let right_x = body_x + body_width - right_width;
    let bottom_y = body_y + body_height - bottom_height;

    let piece = |raster, destination_rect| IosDeviceFrameNineSlicePiece { raster, destination_rect };
    // Edges first; corners go last to keep the DeviceKit joins exact.
    let tiles = vec![
        piece(top, rect(body_x + left_width, body_y, middle_width, top_height)?),
        piece(right, rect(right_x, body_y + top_height, right_width, middle_height)?),
        piece(bottom, rect(body_x + left_width, bottom_y, middle_width, bottom_height)?),
        piece(left, rect(body_x, body_y + top_height, left_width, middle_height)?),
        piece(top_left, rect(body_x, body_y, left_width, top_height)?),
        piece(top_right, rect(right_x, body_y, right_width, top_height)?),
        piece(bottom_right, rect(right_x, bottom_y, right_width, bottom_height)?),
        piece(bottom_left, rect(body_x, bottom_y, left_width, bottom_height)?),
    ];

    let case_raster = renderer
        .compose_nine_slice(&IosDeviceFrameNineSliceComposition { frame_size: plan.frame_size, pieces: tiles })?;
    let case = Case {
        raster: case_raster,
        frame_size: plan.frame_size,
        display_rect: plan.display_rect,
        scale: 1.0,
        renderer,
    };
    let (raster, buttons) = place_buttons(&nine_slice.buttons, case, &mut |name| pieces.raster(name))?;
    Ok(NaturalFrame {
        raster,
        frame_size: plan.frame_size,
        display_rect: plan.display_rect,
        bezel_inset: plan.bezel_inset,
        rotation: plan.rotation,
        buttons,
    })
}

/// DeviceKit draws a composite as the body alone; the Simulator sets it inside `devicePadding`,
/// the room the buttons slide out into, as the nine-slice plan does. Without it a cap's whole
/// travel lies under the opaque case and its well is empty, so the button never shows (the 17
/// Pro's `phone11`).
fn padded(
    natural: NaturalFrame,
    padding: DeviceKitDevicePadding,
    scale: f64,
    renderer: &dyn IosDeviceFrameRendering,
) -> FrameResult<NaturalFrame> {
    let left = padding_pixels(padding.left * scale)?;
    let right = padding_pixels(padding.right * scale)?;
    let top = padding_pixels(padding.top * scale)?;
    let bottom = padding_pixels(padding.bottom * scale)?;
    if left == 0 && right == 0 && top == 0 && bottom == 0 {
        return Ok(natural);
    }
    let size = natural.frame_size;
    let frame_size = ScreenPixelSize::new(
        size.width.saturating_add(left).saturating_add(right),
        size.height.saturating_add(top).saturating_add(bottom),
    )?;
    let raster = renderer.compose_nine_slice(&IosDeviceFrameNineSliceComposition {
        frame_size,
        pieces: vec![IosDeviceFrameNineSlicePiece {
            raster: natural.raster,
            destination_rect: rect(left, top, size.width, size.height)?,
        }],
    })?;
    let display = natural.display_rect;
    Ok(NaturalFrame {
        raster,
        frame_size,
        display_rect: ScreenRect::new(display.x + left as f64, display.y + top as f64, display.width, display.height)?,
        ..natural
    })
}

/// A composite inside its padding, with the chrome's buttons around it: the composite paints only
/// the body, so they are separate artwork, as on the nine-slice. `scale` is the composite's
/// upscale.
pub(crate) fn composed_composite(
    natural: NaturalFrame,
    padding: DeviceKitDevicePadding,
    source: &DeviceKitFrameSource,
    renderer: &dyn IosDeviceFrameRendering,
    scale: f64,
) -> FrameResult<NaturalFrame> {
    let natural = padded(natural, padding, scale, renderer)?;
    if source.buttons.is_empty() {
        return Ok(natural);
    }
    let mut pieces = Pieces::new(source, renderer, scale);
    let case = Case {
        raster: natural.raster.clone(),
        frame_size: natural.frame_size,
        display_rect: natural.display_rect,
        scale,
        renderer,
    };
    let (raster, buttons) = place_buttons(&source.buttons, case, &mut |name| pieces.raster(name))?;
    Ok(NaturalFrame { raster, buttons, ..natural })
}

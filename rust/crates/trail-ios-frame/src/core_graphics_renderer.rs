//! The CoreGraphics renderer. Every raster it makes is upright (the PNG's first row is the top);
//! only the rects are top-left, and drawing converts them to CoreGraphics' y-up space.

use std::f64::consts::{FRAC_PI_2, PI};
use std::path::Path;

use trail_runtime::{ScreenPixelSize, ScreenRect};

use crate::error::{FrameResult, IosDeviceFrameResolutionError};
use crate::geometry::pixel_size;
use crate::native::{Canvas, PREMULTIPLIED_LAST, PdfPage, Picture, RGBA_BIG_ENDIAN};
use crate::rendering::{
    IosDeviceFrameNineSliceComposition, IosDeviceFrameNineSlicePiece, IosDeviceFrameRaster, IosDeviceFrameRendering,
    IosDeviceFrameRotation,
};

#[derive(Debug, Clone, Copy, Default)]
pub struct CoreGraphicsIosDeviceFrameRenderer;

fn dimensions(size: ScreenPixelSize) -> FrameResult<(usize, usize)> {
    match (usize::try_from(size.width), usize::try_from(size.height)) {
        (Ok(width), Ok(height)) => Ok((width, height)),
        _ => Err(IosDeviceFrameResolutionError::RasterizationFailed),
    }
}

fn canvas(size: ScreenPixelSize) -> FrameResult<Canvas> {
    let (width, height) = dimensions(size)?;
    Canvas::new(width, height).ok_or(IosDeviceFrameResolutionError::RasterizationFailed)
}

fn raster(canvas: &Canvas, size: ScreenPixelSize) -> FrameResult<IosDeviceFrameRaster> {
    let png = canvas.png().ok_or(IosDeviceFrameResolutionError::RasterizationFailed)?;
    Ok(IosDeviceFrameRaster { png, pixel_size: size })
}

fn decode(raster: &IosDeviceFrameRaster) -> FrameResult<Picture> {
    let (width, height) = dimensions(raster.pixel_size)?;
    Picture::decode(&raster.png)
        .filter(|picture| picture.width() == width && picture.height() == height)
        .ok_or(IosDeviceFrameResolutionError::InvalidRaster)
}

/// Draws upright rasters at their top-left rects into a y-up canvas `height` pixels tall. Never by
/// flipping the canvas: an image drawn under a flipped transform comes out mirrored.
fn draw(canvas: &Canvas, pieces: &[IosDeviceFrameNineSlicePiece], height: i64) -> FrameResult<()> {
    for piece in pieces {
        let rect = &piece.destination_rect;
        if !(rect.width > 0.0 && rect.height > 0.0) {
            return Err(IosDeviceFrameResolutionError::InvalidComposition);
        }
        let y = height as f64 - rect.y - rect.height;
        canvas.draw_picture(&decode(&piece.raster)?, rect.x, y, rect.width, rect.height);
    }
    Ok(())
}

impl IosDeviceFrameRendering for CoreGraphicsIosDeviceFrameRenderer {
    fn render_pdf(&self, path: &Path, scale: f64) -> FrameResult<IosDeviceFrameRaster> {
        let invalid = || {
            let name = path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
            IosDeviceFrameResolutionError::InvalidPdf(name)
        };
        let page = Some(path).filter(|_| scale > 0.0).and_then(PdfPage::open).ok_or_else(invalid)?;
        let (_, _, width, height) = page.media_box();
        if !(width.is_finite() && height.is_finite() && width > 0.0 && height > 0.0) {
            return Err(invalid());
        }
        let size = pixel_size(width * scale, height * scale)?;
        let canvas = canvas(size)?;
        // A PDF page and a bitmap share CoreGraphics' y-up space, so the page lands upright.
        canvas.draw_page(&page, scale);
        raster(&canvas, size)
    }

    fn compose_nine_slice(
        &self,
        composition: &IosDeviceFrameNineSliceComposition,
    ) -> FrameResult<IosDeviceFrameRaster> {
        let canvas = canvas(composition.frame_size)?;
        draw(&canvas, &composition.pieces, composition.frame_size.height)?;
        raster(&canvas, composition.frame_size)
    }

    fn rotate(
        &self,
        source: &IosDeviceFrameRaster,
        rotation: IosDeviceFrameRotation,
    ) -> FrameResult<IosDeviceFrameRaster> {
        if rotation == IosDeviceFrameRotation::None {
            return Ok(source.clone());
        }
        let picture = decode(source)?;
        let output = if rotation.swaps_dimensions() {
            ScreenPixelSize::new(source.pixel_size.height, source.pixel_size.width)?
        } else {
            source.pixel_size
        };
        let canvas = canvas(output)?;
        // Y is up here, so clockwise as seen on screen is a negative angle. A flip would turn
        // every rotation into a reflection, away from the rects the geometry turns.
        let (x, y, angle) = match rotation {
            IosDeviceFrameRotation::None => (0.0, 0.0, 0.0),
            IosDeviceFrameRotation::Clockwise => (0.0, output.height as f64, -FRAC_PI_2),
            IosDeviceFrameRotation::Counterclockwise => (output.width as f64, 0.0, FRAC_PI_2),
            IosDeviceFrameRotation::UpsideDown => (output.width as f64, output.height as f64, PI),
        };
        canvas.draw_turned(&picture, x, y, angle, source.pixel_size.width as f64, source.pixel_size.height as f64);
        raster(&canvas, output)
    }

    fn compose_held_back(
        &self,
        frame_size: ScreenPixelSize,
        behind: &[IosDeviceFrameNineSlicePiece],
        case_raster: &IosDeviceFrameRaster,
        over: &[IosDeviceFrameNineSlicePiece],
    ) -> FrameResult<IosDeviceFrameRaster> {
        let canvas = canvas(frame_size)?;
        let (width, height) = (frame_size.width as f64, frame_size.height as f64);
        draw(&canvas, behind, frame_size.height)?;
        if !behind.is_empty()
            && let Some(well) = self.transparent_well(case_raster, &ScreenRect::new(0.0, 0.0, width, height)?)?
        {
            canvas.keep_inside(&decode(&well)?, width, height);
        }
        canvas.draw_picture(&decode(case_raster)?, 0.0, 0.0, width, height);
        draw(&canvas, over, frame_size.height)?;
        raster(&canvas, frame_size)
    }

    fn transparent_well(
        &self,
        case_raster: &IosDeviceFrameRaster,
        rect: &ScreenRect,
    ) -> FrameResult<Option<IosDeviceFrameRaster>> {
        let failed = || IosDeviceFrameResolutionError::RasterizationFailed;
        let case_image = decode(case_raster)?;
        let (case_width, case_height) = dimensions(case_raster.pixel_size)?;
        let case_pixels = case_image.pixels(case_width, case_height, RGBA_BIG_ENDIAN).ok_or_else(failed)?;
        let origin_x = rect.x.floor() as i64;
        let origin_y = rect.y.floor() as i64;
        let size = pixel_size(
            (rect.x + rect.width).ceil() - origin_x as f64,
            (rect.y + rect.height).ceil() - origin_y as f64,
        )?;
        let (width, height) = dimensions(size)?;
        let length = width.checked_mul(height).and_then(|count| count.checked_mul(4)).ok_or_else(failed)?;
        let mut well = vec![0u8; length];
        // Rows are top-down in both buffers: CoreGraphics fills a bitmap's memory from the image's
        // top row.
        for row in 0..height {
            let Some(case_row) = usize::try_from(origin_y + row as i64).ok().filter(|row| *row < case_height) else {
                continue;
            };
            for column in 0..width {
                let Some(case_column) =
                    usize::try_from(origin_x + column as i64).ok().filter(|column| *column < case_width)
                else {
                    continue;
                };
                if case_pixels[(case_row * case_width + case_column) * 4 + 3] != 0 {
                    continue;
                }
                let index = (row * width + column) * 4;
                well[index..index + 4].fill(255);
            }
        }
        let image = Picture::from_rgba(well, width, height).ok_or_else(failed)?;
        let canvas = canvas(size)?;
        canvas.draw_picture(&image, 0.0, 0.0, width as f64, height as f64);
        raster(&canvas, size).map(Some)
    }
}

/// True when a piece's opaque pixels are the solid red of DeviceKit's "unused" placeholder. A
/// piece that cannot be decoded is not judged: it is treated as real artwork.
pub fn is_unused_placeholder_artwork(raster: &IosDeviceFrameRaster) -> bool {
    let Some(picture) = Picture::decode(&raster.png) else { return false };
    let (width, height) = (picture.width(), picture.height());
    if width == 0 || height == 0 {
        return false;
    }
    let Some(pixels) = picture.pixels(width, height, PREMULTIPLIED_LAST) else { return false };
    let mut opaque = 0u64;
    let mut red = 0u64;
    for pixel in pixels.chunks_exact(4).filter(|pixel| pixel[3] == 255) {
        opaque += 1;
        if pixel[0] > 230 && pixel[1] < 80 && pixel[2] < 40 {
            red += 1;
        }
    }
    // The slab is red wherever its label is not; a real bezel never is.
    opaque > 0 && red * 100 >= opaque * 60
}

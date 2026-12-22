//! What the resolver asks of a rasterizer.

use std::path::Path;

use trail_runtime::{ScreenPixelSize, ScreenRect};

use crate::error::FrameResult;

/// A PNG raster that is safe to hand between threads.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceFrameRaster {
    pub png: Vec<u8>,
    pub pixel_size: ScreenPixelSize,
}

#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceFrameNineSlicePiece {
    pub raster: IosDeviceFrameRaster,
    pub destination_rect: ScreenRect,
}

#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceFrameNineSliceComposition {
    pub frame_size: ScreenPixelSize,
    pub pieces: Vec<IosDeviceFrameNineSlicePiece>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosDeviceFrameRotation {
    None,
    Clockwise,
    Counterclockwise,
    UpsideDown,
}

impl IosDeviceFrameRotation {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Clockwise => "clockwise",
            Self::Counterclockwise => "counterclockwise",
            Self::UpsideDown => "upsideDown",
        }
    }

    pub const fn swaps_dimensions(self) -> bool {
        matches!(self, Self::Clockwise | Self::Counterclockwise)
    }
}

/// Every method blocks: the resolver calls them on its render queue.
pub trait IosDeviceFrameRendering: Send + Sync {
    fn render_pdf(&self, path: &Path, scale: f64) -> FrameResult<IosDeviceFrameRaster>;

    fn compose_nine_slice(&self, composition: &IosDeviceFrameNineSliceComposition)
    -> FrameResult<IosDeviceFrameRaster>;

    fn rotate(
        &self,
        raster: &IosDeviceFrameRaster,
        rotation: IosDeviceFrameRotation,
    ) -> FrameResult<IosDeviceFrameRaster>;

    /// The case with buttons around it: `behind` shows only where `case_raster` is fully
    /// transparent, so the case's translucent edge stays a light outline over the window instead
    /// of darkening the button under it (Device Hub's rule); `over` goes on top.
    fn compose_held_back(
        &self,
        frame_size: ScreenPixelSize,
        behind: &[IosDeviceFrameNineSlicePiece],
        case_raster: &IosDeviceFrameRaster,
        over: &[IosDeviceFrameNineSlicePiece],
    ) -> FrameResult<IosDeviceFrameRaster> {
        let body = IosDeviceFrameNineSlicePiece {
            raster: case_raster.clone(),
            destination_rect: ScreenRect::new(0.0, 0.0, frame_size.width as f64, frame_size.height as f64)?,
        };
        let pieces = behind.iter().cloned().chain([body]).chain(over.iter().cloned()).collect();
        self.compose_nine_slice(&IosDeviceFrameNineSliceComposition { frame_size, pieces })
    }

    /// Opaque where `case_raster` is fully transparent, clear elsewhere, over `rect` (frame
    /// pixels, widened to whole pixels). `None` when the renderer cannot read pixels.
    fn transparent_well(
        &self,
        _case_raster: &IosDeviceFrameRaster,
        _rect: &ScreenRect,
    ) -> FrameResult<Option<IosDeviceFrameRaster>> {
        Ok(None)
    }
}

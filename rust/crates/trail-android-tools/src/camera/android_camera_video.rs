//! Prepares a video for the Emulator's `videofile:` scene the way [`AndroidCameraPng::compose`]
//! prepares an image: the Emulator draws any source into its camera frame with a center crop and
//! the app shows only the canvas safe area, so the fit has to be baked into the file Trail hands
//! over. The encoding itself belongs to the host's media frameworks, behind
//! [`AndroidCameraVideoPreparing`]; the placement is plain rect math and lives here.
//!
//! [`AndroidCameraPng::compose`]: super::AndroidCameraPng::compose

use std::path::Path;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_tools::CameraSourceFit;

use super::AndroidCameraCanvas;

#[async_trait]
pub trait AndroidCameraVideoPreparing: Send + Sync {
    /// False where this computer cannot prepare a video: the camera then offers no video source.
    fn available(&self) -> bool {
        true
    }

    /// Writes `source` fitted into `canvas` at `destination` (H.264 MP4, no audio).
    async fn compose(
        &self,
        source: &Path,
        destination: &Path,
        canvas: AndroidCameraCanvas,
        fit: CameraSourceFit,
    ) -> TrailResult<()>;

    /// The video's first frame as the Emulator frame shows it: a `canvas`-sized PNG, the picture
    /// center-cropped to fill it like the Emulator does.
    async fn poster_png(&self, video: &Path, canvas: AndroidCameraCanvas) -> TrailResult<Vec<u8>>;
}

/// A computer with no video composer.
pub struct AndroidCameraVideoUnavailable;

impl AndroidCameraVideoUnavailable {
    fn error(operation: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Preparing a video for the Android Camera is not available on this computer.",
        )
        .detail("operation", operation)
        .detail("reason", "video_composer_unavailable")
    }
}

#[async_trait]
impl AndroidCameraVideoPreparing for AndroidCameraVideoUnavailable {
    fn available(&self) -> bool {
        false
    }

    async fn compose(
        &self,
        _source: &Path,
        _destination: &Path,
        _canvas: AndroidCameraCanvas,
        _fit: CameraSourceFit,
    ) -> TrailResult<()> {
        Err(Self::error("set"))
    }

    async fn poster_png(&self, _video: &Path, _canvas: AndroidCameraCanvas) -> TrailResult<Vec<u8>> {
        Err(Self::error("preview"))
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidCameraRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl AndroidCameraRect {
    const EMPTY: Self = Self { x: 0.0, y: 0.0, width: 0.0, height: 0.0 };

    pub fn mid_x(&self) -> f64 {
        self.x + self.width / 2.0
    }

    pub fn mid_y(&self) -> f64 {
        self.y + self.height / 2.0
    }

    fn intersection(&self, other: Self) -> Self {
        let (x, y) = (self.x.max(other.x), self.y.max(other.y));
        let width = (self.x + self.width).min(other.x + other.width) - x;
        let height = (self.y + self.height).min(other.y + other.height) - y;
        if width < 0.0 || height < 0.0 { Self::EMPTY } else { Self { x, y, width, height } }
    }

    /// The smallest whole-number rectangle holding this one.
    fn integral(&self) -> Self {
        let (x, y) = (self.x.floor(), self.y.floor());
        Self { x, y, width: (self.x + self.width).ceil() - x, height: (self.y + self.height).ceil() - y }
    }
}

/// An affine map of the plane: `x' = a x + c y + tx`, `y' = b x + d y + ty`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidCameraAffine {
    pub a: f64,
    pub b: f64,
    pub c: f64,
    pub d: f64,
    pub tx: f64,
    pub ty: f64,
}

impl AndroidCameraAffine {
    pub const IDENTITY: Self = Self { a: 1.0, b: 0.0, c: 0.0, d: 1.0, tx: 0.0, ty: 0.0 };

    /// This map, then `next`.
    fn then(&self, next: Self) -> Self {
        Self {
            a: self.a * next.a + self.b * next.c,
            b: self.a * next.b + self.b * next.d,
            c: self.c * next.a + self.d * next.c,
            d: self.c * next.b + self.d * next.d,
            tx: self.tx * next.a + self.ty * next.c + next.tx,
            ty: self.tx * next.b + self.ty * next.d + next.ty,
        }
    }

    /// `None` for a map that flattens the plane.
    fn inverted(&self) -> Option<Self> {
        let determinant = self.a * self.d - self.b * self.c;
        if determinant == 0.0 {
            return None;
        }
        Some(Self {
            a: self.d / determinant,
            b: -self.b / determinant,
            c: -self.c / determinant,
            d: self.a / determinant,
            tx: (self.c * self.ty - self.d * self.tx) / determinant,
            ty: (self.b * self.tx - self.a * self.ty) / determinant,
        })
    }

    /// The bounds of the mapped rectangle.
    fn apply(&self, rect: AndroidCameraRect) -> AndroidCameraRect {
        let corners = [
            (rect.x, rect.y),
            (rect.x + rect.width, rect.y),
            (rect.x, rect.y + rect.height),
            (rect.x + rect.width, rect.y + rect.height),
        ]
        .map(|(x, y)| (self.a * x + self.c * y + self.tx, self.b * x + self.d * y + self.ty));
        let lowest = |values: [f64; 4]| values.into_iter().fold(f64::INFINITY, f64::min);
        let highest = |values: [f64; 4]| values.into_iter().fold(f64::NEG_INFINITY, f64::max);
        let (xs, ys) = (corners.map(|corner| corner.0), corners.map(|corner| corner.1));
        let (x, y) = (lowest(xs), lowest(ys));
        AndroidCameraRect { x, y, width: highest(xs) - x, height: highest(ys) - y }
    }
}

/// Where a video lands in the canvas: oriented upright, scaled by `fit` against the safe area (the
/// part the app shows) and centered in it, the same rule as the image composition. Anything
/// outside the safe area is cropped away, so the rest of the canvas stays background.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidCameraVideoPlacement {
    /// Natural track coordinates to canvas coordinates (top-left origin).
    pub transform: AndroidCameraAffine,
    /// The part of the natural frame that reaches the safe area.
    pub source_crop: AndroidCameraRect,
    /// Where the picture lands in the canvas, before the crop.
    pub drawn_rect: AndroidCameraRect,
}

impl AndroidCameraVideoPlacement {
    pub fn new(
        natural_width: f64,
        natural_height: f64,
        preferred_transform: AndroidCameraAffine,
        canvas: AndroidCameraCanvas,
        fit: CameraSourceFit,
    ) -> Self {
        let natural = AndroidCameraRect { x: 0.0, y: 0.0, width: natural_width, height: natural_height };
        let oriented = preferred_transform.apply(natural);
        let upright = preferred_transform.then(AndroidCameraAffine {
            tx: -oriented.x,
            ty: -oriented.y,
            ..AndroidCameraAffine::IDENTITY
        });
        let area = canvas.safe_area();
        let safe = AndroidCameraRect {
            x: area.x as f64,
            y: area.y as f64,
            width: area.width as f64,
            height: area.height as f64,
        };
        let (horizontal, vertical) = (safe.width / oriented.width, safe.height / oriented.height);
        let scale = match fit {
            CameraSourceFit::Contain => horizontal.min(vertical),
            CameraSourceFit::Cover => horizontal.max(vertical),
        };
        let (width, height) = (oriented.width * scale, oriented.height * scale);
        let drawn_rect =
            AndroidCameraRect { x: safe.mid_x() - width / 2.0, y: safe.mid_y() - height / 2.0, width, height };
        let transform = upright
            .then(AndroidCameraAffine { a: scale, d: scale, ..AndroidCameraAffine::IDENTITY })
            .then(AndroidCameraAffine { tx: drawn_rect.x, ty: drawn_rect.y, ..AndroidCameraAffine::IDENTITY });
        let visible = drawn_rect.intersection(safe);
        let source_crop = transform.inverted().map_or(AndroidCameraRect::EMPTY, |inverse| {
            inverse.apply(visible).intersection(natural).integral().intersection(natural)
        });
        Self { transform, source_crop, drawn_rect }
    }
}

/// The reason of a source whose encoding only the Mac decodes.
pub const ANDROID_CAMERA_VIDEO_IS_HEVC: &str = "source_is_hevc";

pub fn android_camera_video_invalid_source(path: &str, reason: &str) -> TrailError {
    let message = if reason == ANDROID_CAMERA_VIDEO_IS_HEVC {
        "The Android Camera video source is in HEVC, which this computer does not decode; convert it to H.264."
    } else if cfg!(target_os = "macos") {
        "The Android Camera video source is not a video the Mac can read."
    } else {
        "The Android Camera video source is not a video this computer can read: it takes H.264 in an MP4 or MOV file."
    };
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("path", path).detail("reason", reason)
}

pub fn android_camera_video_export_failed(reason: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "The Android Camera video could not be prepared for the Emulator.",
    )
    .retryable(true)
    .detail("reason", reason)
}

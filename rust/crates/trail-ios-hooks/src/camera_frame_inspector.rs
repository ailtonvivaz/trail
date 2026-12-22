use std::fmt;

use trail_tools::{
    CameraCodeSymbology, CameraFrameCode, CameraFrameRect, CameraPreviewFormat, CameraPreviewFrame,
    CameraPreviewOrigin, CameraPreviewRequest, camera_tool_limits,
};

use crate::camera_frame_arena::CameraArenaFrame;
use crate::camera_frame_composer::{CameraFrameComposer, CameraPixelGeometry};
use crate::camera_runtime_error::IosCameraRuntimeError;
use crate::native::image::CameraImage;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CameraFrameInspectorError {
    InvalidFrame,
    ImageCreationFailed,
    EncodingFailed(CameraPreviewFormat),
}

impl fmt::Display for CameraFrameInspectorError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidFrame => f.write_str("invalidFrame"),
            Self::ImageCreationFailed => f.write_str("imageCreationFailed"),
            Self::EncodingFailed(format) => write!(f, "encodingFailed({})", format.as_str()),
        }
    }
}

impl std::error::Error for CameraFrameInspectorError {}

pub(crate) struct CameraFrameInspector;

impl CameraFrameInspector {
    pub(crate) fn preview(
        frame: &CameraArenaFrame,
        geometry: CameraPixelGeometry,
        request: CameraPreviewRequest,
    ) -> Result<CameraPreviewFrame, CameraFrameInspectorError> {
        let (source_width, source_height) = (frame.header.width, frame.header.height);
        if !matches_geometry(frame, geometry) {
            return Err(CameraFrameInspectorError::InvalidFrame);
        }
        let width = request
            .max_width
            .and_then(|width| usize::try_from(width).ok())
            .map_or(source_width, |width| width.min(source_width));
        let height = ((source_height as f64 * width as f64 / source_width as f64).round() as usize).max(1);
        let pixels = scaled_bgra(frame, width, height)?;
        let image = CameraImage::from_bgra(&pixels, width, height, width * 4)
            .ok_or(CameraFrameInspectorError::ImageCreationFailed)?;
        let data = image
            .encode(request.format == CameraPreviewFormat::Jpeg)
            .ok_or(CameraFrameInspectorError::EncodingFailed(request.format))?;

        let scale_x = width as f64 / source_width as f64;
        let scale_y = height as f64 / source_height as f64;
        let safe = geometry.safe_area;
        let scaled = |value: i64, scale: f64| (value as f64 * scale).round() as i64;
        Ok(CameraPreviewFrame {
            format: request.format,
            data,
            width: width as i64,
            height: height as i64,
            origin: CameraPreviewOrigin::InjectedSource,
            safe_area: CameraFrameRect {
                x: scaled(safe.x, scale_x),
                y: scaled(safe.y, scale_y),
                width: scaled(safe.width, scale_x),
                height: scaled(safe.height, scale_y),
            },
        })
    }

    /// The QR codes of the frame, read with the same CoreImage detector as the injected hook.
    pub(crate) fn codes(
        frame: &CameraArenaFrame,
        geometry: CameraPixelGeometry,
    ) -> Result<Vec<CameraFrameCode>, IosCameraRuntimeError> {
        let image = matches_geometry(frame, geometry)
            .then(|| {
                CameraImage::from_bgra(&frame.bgra, frame.header.width, frame.header.height, frame.header.bytes_per_row)
            })
            .flatten()
            .ok_or(CameraFrameInspectorError::InvalidFrame)?;
        let messages = image.qr_messages().unwrap_or_default();
        let mut codes = Vec::new();
        for message in messages.into_iter().take(camera_tool_limits::MAXIMUM_DETECTED_CODES) {
            let Some(payload) = message else { continue };
            if payload.is_empty() || payload.len() > camera_tool_limits::MAXIMUM_CODE_PAYLOAD_BYTES {
                continue;
            }
            codes.push(CameraFrameCode::new(payload, CameraCodeSymbology::Qr)?);
        }
        Ok(codes)
    }
}

fn matches_geometry(frame: &CameraArenaFrame, geometry: CameraPixelGeometry) -> bool {
    CameraFrameComposer::dimension(geometry.width) == frame.header.width
        && CameraFrameComposer::dimension(geometry.height) == frame.header.height
}

/// Nearest-neighbor scaling of the frame into a tight BGRA buffer.
fn scaled_bgra(frame: &CameraArenaFrame, width: usize, height: usize) -> Result<Vec<u8>, CameraFrameInspectorError> {
    let (source_width, source_height) = (frame.header.width, frame.header.height);
    let row = frame.header.bytes_per_row;
    if source_width == 0 || source_height == 0 || row < source_width * 4 || frame.bgra.len() < row * source_height {
        return Err(CameraFrameInspectorError::InvalidFrame);
    }
    if width == source_width && height == source_height && row == width * 4 {
        return Ok(frame.bgra.clone());
    }
    let mut output = vec![0_u8; width * height * 4];
    for y in 0..height {
        let source_y = (source_height - 1).min(y * source_height / height);
        for x in 0..width {
            let source_x = (source_width - 1).min(x * source_width / width);
            let from = source_y * row + source_x * 4;
            let to = (y * width + x) * 4;
            output[to..to + 4].copy_from_slice(&frame.bgra[from..from + 4]);
        }
    }
    Ok(output)
}

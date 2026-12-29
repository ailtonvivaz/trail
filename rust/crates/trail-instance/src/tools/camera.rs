//! Sources belong to the launched app. No host capture session, preview producer,
//! saved settings or hardware permission is involved.
use super::{Connection, Feature, Provider, unavailable};
use async_trait::async_trait;
use trail_base::TrailResult;
use trail_tools::{
    CameraActivationConfirmationPayload, CameraCapabilityDescription, CameraCodesPayload, CameraFrameRect,
    CameraMutationOperation as Op, CameraMutationPayload, CameraPreviewFormat, CameraPreviewFrame, CameraPreviewOrigin,
    CameraPreviewPayload, CameraPreviewRequest, CameraRuntimeHealthPayload, CameraRuntimeSnapshot as Snapshot,
    CameraRuntimeState as State, CameraSource, CameraSourceFit, CameraSourceKind, CameraSourceSelection,
    CameraToolProvider, CameraTransactionDisposition, CameraTransactionReport, ToolSessionContext,
};

#[derive(Clone, Copy)]
pub enum Action<'a> {
    Read,
    Set(&'a CameraSourceSelection),
    Clear,
}

/// Both observations of a mutation come from one engine generation under its control lock.
pub struct Observation {
    pub previous: Option<Snapshot>,
    pub current: Snapshot,
}

impl Observation {
    pub fn read(current: Snapshot) -> Self {
        Self { previous: None, current }
    }

    pub fn changed(previous: Snapshot, current: Snapshot) -> Self {
        Self { previous: Some(previous), current }
    }

    fn receipt(self, operation: Op) -> TrailResult<CameraMutationPayload> {
        let previous = self.previous.ok_or_else(|| crate::invalid_reply("camera_change"))?;
        Ok(CameraMutationPayload {
            report: CameraTransactionReport {
                operation,
                disposition: CameraTransactionDisposition::Committed,
                previous,
                current: self.current,
                failure: None,
                rollback_failure: None,
            },
        })
    }
}

pub fn active(
    app: &str,
    kind: CameraSourceKind,
    path: Option<String>,
    has_qr_code: Option<bool>,
) -> TrailResult<Snapshot> {
    Ok(showing(app, CameraSource::new(kind, path, None, CameraSourceFit::Contain, None)?, has_qr_code))
}

pub fn showing(app: &str, source: CameraSource, has_qr_code: Option<bool>) -> Snapshot {
    let mut state = Snapshot::new(State::Active);
    state.application_id = Some(app.into());
    state.active_source = Some(source);
    state.has_qr_code = has_qr_code;
    state
}

impl Connection {
    async fn camera_change(&self, selection: Option<&CameraSourceSelection>) -> TrailResult<CameraMutationPayload> {
        let provider = self.service(Feature::Camera)?;
        let (operation, action) = if let Some(selection) = selection {
            self.require_app(&selection.application_id)?;
            let source = &selection.source;
            let shaped = source.fit != CameraSourceFit::Contain || source.mirror;
            if !provider.camera_sources().contains(&source.kind)
                || shaped && !provider.camera_shaped_sources().contains(&source.kind)
            {
                return Err(unavailable("instance_camera_source"));
            }
            if selection.qr.is_some() {
                self.require_feature(Feature::CameraQr)?;
            }
            (Op::SetSource, Action::Set(selection))
        } else {
            self.require_feature(Feature::CameraClear)?;
            (Op::Clear, Action::Clear)
        };
        let receipt = provider.camera(action).await?.receipt(operation)?;
        self.events.input();
        Ok(receipt)
    }
}

#[async_trait]
impl CameraToolProvider for Provider {
    async fn describe_camera(&self, context: &ToolSessionContext) -> TrailResult<CameraCapabilityDescription> {
        self.with(context, |c| async move {
            let provider = c.service(Feature::Camera)?;
            let state = provider.camera(Action::Read).await?.current;
            let mut description = CameraCapabilityDescription::new(provider.camera_sources().to_vec(), state);
            description.fit_sources = provider.camera_shaped_sources().to_vec();
            description.mirror_sources = provider.camera_shaped_sources().to_vec();
            if c.control.supports(Feature::CameraPreview) {
                description.preview_origin = Some(CameraPreviewOrigin::InjectedSource);
            }
            Ok(description)
        })
        .await
    }

    async fn set_camera_source(
        &self,
        selection: &CameraSourceSelection,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraMutationPayload> {
        let selection = selection.clone();
        self.with(context, |c| async move { c.camera_change(Some(&selection)).await }).await
    }

    async fn clear_camera(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        self.with(context, |c| async move { c.camera_change(None).await }).await
    }

    async fn camera_runtime_health(&self, context: &ToolSessionContext) -> TrailResult<CameraRuntimeHealthPayload> {
        self.with(context, |c| async move {
            let runtime = c.service(Feature::Camera)?.camera(Action::Read).await?.current;
            Ok(CameraRuntimeHealthPayload { healthy: runtime.state != State::Failed, runtime })
        })
        .await
    }

    async fn confirm_camera_active(&self, _: &ToolSessionContext) -> TrailResult<CameraActivationConfirmationPayload> {
        Err(unavailable("confirm_camera_active"))
    }
    async fn restart_camera_runtime(&self, _: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Err(unavailable("restart_camera_runtime"))
    }
    async fn release_camera_runtime(&self, _: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Err(unavailable("release_camera_runtime"))
    }
    async fn camera_preview(
        &self,
        request: &CameraPreviewRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraPreviewPayload> {
        let request = *request;
        self.with(context, |c| async move {
            let picture = c.service(Feature::CameraPreview)?.camera_picture().await?;
            let Some(picture) = picture else { return Ok(CameraPreviewPayload { frame: None }) };
            let frame = tokio::task::spawn_blocking(move || preview(&picture, request))
                .await
                .map_err(|_| crate::disconnected())??;
            Ok(CameraPreviewPayload { frame: Some(frame) })
        })
        .await
    }
    async fn read_camera_codes(&self, _: &ToolSessionContext) -> TrailResult<CameraCodesPayload> {
        Err(unavailable("get_camera_codes"))
    }
}

pub fn invalid_image() -> trail_base::TrailError {
    trail_base::TrailError::new(
        trail_base::TrailErrorCode::InvalidArgument,
        "Choose a readable PNG or JPEG image within the app camera size limit.",
    )
    .detail("field", "path")
    .detail("reason", "instance_camera_image")
}

/// The whole picture, before the app's own session crops it to the size it asked for.
fn preview(picture: &[u8], request: CameraPreviewRequest) -> TrailResult<CameraPreviewFrame> {
    use image::{ImageFormat, imageops::FilterType};
    let invalid = |_| crate::invalid_reply("camera_preview");
    let mut pixels = image::load_from_memory_with_format(picture, ImageFormat::Png).map_err(invalid)?;
    let limit = request.max_width.and_then(|width| u32::try_from(width).ok()).unwrap_or(PREVIEW_SIDE);
    if pixels.width() > limit {
        pixels = pixels.resize(limit, u32::MAX, FilterType::Triangle);
    }
    let (width, height) = (i64::from(pixels.width()), i64::from(pixels.height()));
    let mut data = std::io::Cursor::new(Vec::new());
    match request.format {
        CameraPreviewFormat::Png => pixels.write_to(&mut data, ImageFormat::Png),
        CameraPreviewFormat::Jpeg => pixels.to_rgb8().write_to(&mut data, ImageFormat::Jpeg),
    }
    .map_err(invalid)?;
    Ok(CameraPreviewFrame {
        format: request.format,
        data: data.into_inner(),
        width,
        height,
        origin: CameraPreviewOrigin::InjectedSource,
        safe_area: CameraFrameRect { x: 0, y: 0, width, height },
    })
}

const PREVIEW_SIDE: u32 = 1280;

/// A copy small enough to keep while the source is in use.
pub fn preview_picture(picture: &[u8]) -> TrailResult<Vec<u8>> {
    use image::{ImageFormat, imageops::FilterType};
    let pixels = image::load_from_memory_with_format(picture, ImageFormat::Png).map_err(|_| invalid_image())?;
    if pixels.width().max(pixels.height()) <= PREVIEW_SIDE {
        return Ok(picture.to_vec());
    }
    let mut small = std::io::Cursor::new(Vec::new());
    pixels
        .resize(PREVIEW_SIDE, PREVIEW_SIDE, FilterType::Triangle)
        .write_to(&mut small, ImageFormat::Png)
        .map_err(|_| invalid_image())?;
    Ok(small.into_inner())
}

/// A prepared picture as a camera with frames of `frame` pixels shows it. `Cover` fills the frame
/// and cuts what is left over; `Contain` keeps the whole picture, and the engine places it.
pub fn frame_picture(picture: &[u8], source: &CameraSource, frame: (u32, u32)) -> TrailResult<Vec<u8>> {
    use image::{ImageFormat, imageops::FilterType};
    let mut pixels = image::load_from_memory_with_format(picture, ImageFormat::Png).map_err(|_| invalid_image())?;
    if source.fit == CameraSourceFit::Cover {
        // Cut first: scaling a very thin picture up before the cut would need gigabytes.
        let (width, height) = (u64::from(pixels.width()), u64::from(pixels.height()));
        let (across, down) = (u64::from(frame.0), u64::from(frame.1));
        let side = |length: u64, limit: u64| u32::try_from(length.clamp(1, limit)).map_err(|_| invalid_image());
        let (kept_width, kept_height) = (side(height * across / down, width)?, side(width * down / across, height)?);
        let left = (pixels.width() - kept_width) / 2;
        let top = (pixels.height() - kept_height) / 2;
        pixels =
            pixels.crop_imm(left, top, kept_width, kept_height).resize_exact(frame.0, frame.1, FilterType::Triangle);
    } else if pixels.width().max(pixels.height()) > PREVIEW_SIDE {
        pixels = pixels.resize(PREVIEW_SIDE, PREVIEW_SIDE, FilterType::Triangle);
    }
    if source.mirror {
        pixels = pixels.fliph();
    }
    let mut shown = std::io::Cursor::new(Vec::new());
    pixels.write_to(&mut shown, ImageFormat::Png).map_err(|_| invalid_image())?;
    Ok(shown.into_inner())
}

/// Only decoded pixels may cross into a guest. Metadata, trailing bytes and the
/// original host path stay outside its sandbox.
pub fn prepare_image(bytes: &[u8]) -> TrailResult<Vec<u8>> {
    use image::{DynamicImage, ImageDecoder, ImageFormat, ImageReader, Limits};
    use std::io::Cursor;
    let format = image::guess_format(bytes).map_err(|_| invalid_image())?;
    if !matches!(format, ImageFormat::Png | ImageFormat::Jpeg) {
        return Err(invalid_image());
    }
    let mut limits = Limits::default();
    limits.max_alloc = Some(96 * 1024 * 1024);
    limits.max_image_width = Some(8192);
    limits.max_image_height = Some(8192);
    let mut reader = ImageReader::with_format(Cursor::new(bytes), format);
    reader.limits(limits);
    let mut decoder = reader.into_decoder().map_err(|_| invalid_image())?;
    let (w, h) = decoder.dimensions();
    if w == 0 || h == 0 || u64::from(w) * u64::from(h) > 16 * 1024 * 1024 {
        return Err(invalid_image());
    }
    let orientation = decoder.orientation().map_err(|_| invalid_image())?;
    let mut pixels = DynamicImage::from_decoder(decoder).map_err(|_| invalid_image())?;
    pixels.apply_orientation(orientation);
    let mut result = Cursor::new(Vec::new());
    DynamicImage::ImageRgba8(pixels.into_rgba8())
        .write_to(&mut result, ImageFormat::Png)
        .map_err(|_| invalid_image())?;
    Ok(result.into_inner())
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use image::{DynamicImage, ImageFormat};
    use std::io::Cursor;

    #[test]
    fn a_preview_keeps_the_whole_picture_within_the_asked_width() {
        let mut image = Cursor::new(Vec::new());
        DynamicImage::new_rgb8(2560, 1440).write_to(&mut image, ImageFormat::Png).unwrap();
        let kept = preview_picture(&image.into_inner()).unwrap();
        for (max, format, size) in [
            (Some(640), CameraPreviewFormat::Jpeg, (640, 360)),
            (None, CameraPreviewFormat::Png, (1280, 720)),
            (Some(4096), CameraPreviewFormat::Png, (1280, 720)),
        ] {
            let frame = preview(&kept, CameraPreviewRequest::new(max, format).unwrap()).unwrap();
            let decoded = image::load_from_memory(&frame.data).unwrap();
            assert_eq!((frame.width, frame.height), size);
            assert_eq!((i64::from(decoded.width()), i64::from(decoded.height())), size);
            assert_eq!(frame.format, format);
        }
    }

    #[test]
    fn a_picture_fills_the_frame_or_stays_whole_and_mirrors_only_when_asked() {
        // Left to right: red, green, blue, white, each 100 pixels wide.
        let colors = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255]];
        let picture = image::RgbImage::from_fn(400, 100, |x, _| image::Rgb(colors[(x / 100) as usize]));
        let mut data = Cursor::new(Vec::new());
        DynamicImage::ImageRgb8(picture).write_to(&mut data, ImageFormat::Png).unwrap();
        let data = data.into_inner();
        let shown = |fit, mirror| {
            let source =
                CameraSource::new(CameraSourceKind::Image, Some("/input/a.png".into()), None, fit, Some(mirror));
            let bytes = frame_picture(&data, &source.unwrap(), (200, 100)).unwrap();
            let pixels = image::load_from_memory(&bytes).unwrap().to_rgb8();
            let (width, height) = pixels.dimensions();
            (width, height, pixels.get_pixel(5, 50).0, pixels.get_pixel(width - 6, 50).0)
        };
        let [red, green, blue, white] = colors;
        assert_eq!(shown(CameraSourceFit::Contain, false), (400, 100, red, white));
        assert_eq!(shown(CameraSourceFit::Contain, true), (400, 100, white, red));
        assert_eq!(shown(CameraSourceFit::Cover, false), (200, 100, green, blue));
        assert_eq!(shown(CameraSourceFit::Cover, true), (200, 100, blue, green));
    }

    #[test]
    fn a_very_thin_picture_fills_the_frame_without_growing_past_it() {
        let source =
            CameraSource::new(CameraSourceKind::Image, Some("/input/a.png".into()), None, CameraSourceFit::Cover, None)
                .unwrap();
        for (width, height) in [(8192, 1), (1, 8192), (1, 1)] {
            let mut data = Cursor::new(Vec::new());
            DynamicImage::new_rgb8(width, height).write_to(&mut data, ImageFormat::Png).unwrap();
            let shown = frame_picture(&data.into_inner(), &source, (720, 1280)).unwrap();
            let pixels = image::load_from_memory(&shown).unwrap();
            assert_eq!((pixels.width(), pixels.height()), (720, 1280));
        }
    }

    #[test]
    fn camera_input_carries_pixels_only_and_rejects_unreadable_media() {
        for format in [ImageFormat::Png, ImageFormat::Jpeg] {
            let mut image = Cursor::new(Vec::new());
            DynamicImage::new_rgb8(17, 9).write_to(&mut image, format).unwrap();
            let mut data = image.into_inner();
            data.extend_from_slice(b"trailing-private-data");
            let encoded = prepare_image(&data).unwrap();
            assert_eq!(image::guess_format(&encoded).unwrap(), ImageFormat::Png);
            assert_eq!(image::load_from_memory(&encoded).unwrap().width(), 17);
            assert!(!encoded.windows(21).any(|part| part == b"trailing-private-data"));
        }
        assert!(prepare_image(b"not an image").is_err());
        assert!(prepare_image(b"\x89PNG\r\n\x1a\n").is_err());
    }
}

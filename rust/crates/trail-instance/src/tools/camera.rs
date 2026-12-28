//! Sources belong to the launched app. No host capture session, preview producer,
//! saved settings or hardware permission is involved.
use super::{Connection, Feature, Provider, unavailable};
use async_trait::async_trait;
use trail_base::TrailResult;
use trail_tools::{
    CameraActivationConfirmationPayload, CameraCapabilityDescription, CameraCodesPayload,
    CameraMutationOperation as Op, CameraMutationPayload, CameraPreviewPayload, CameraPreviewRequest,
    CameraRuntimeHealthPayload, CameraRuntimeSnapshot as Snapshot, CameraRuntimeState as State, CameraSource,
    CameraSourceFit, CameraSourceKind, CameraSourceSelection, CameraToolProvider, CameraTransactionDisposition,
    CameraTransactionReport, ToolSessionContext,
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
    let mut state = Snapshot::new(State::Active);
    state.application_id = Some(app.into());
    state.active_source = Some(CameraSource::new(kind, path, None, CameraSourceFit::Contain, None)?);
    state.has_qr_code = has_qr_code;
    Ok(state)
}

impl Connection {
    async fn camera_change(&self, selection: Option<&CameraSourceSelection>) -> TrailResult<CameraMutationPayload> {
        let provider = self.service(Feature::Camera)?;
        let (operation, action) = if let Some(selection) = selection {
            self.require_app(&selection.application_id)?;
            if !provider.camera_sources().contains(&selection.source.kind)
                || selection.source.fit != CameraSourceFit::Contain
                || selection.source.mirror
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
            description.fit_sources.clear();
            description.mirror_sources.clear();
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
        _: &CameraPreviewRequest,
        _: &ToolSessionContext,
    ) -> TrailResult<CameraPreviewPayload> {
        Err(unavailable("get_camera_preview"))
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

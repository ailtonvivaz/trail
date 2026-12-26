//! One frame from one chrome and one screen geometry.

use std::sync::Arc;

use trail_runtime::{
    DeviceFrameButton, DeviceFrameButtonArtwork, DeviceFrameButtonWell, DeviceFrameInlineImage, DeviceFrameLayer,
    DeviceFrameLayerRole, HardwareButton, PlatformDeviceFrame, PlatformDeviceFrameFields, ScreenGeometry,
    ScreenPixelSize, ScreenRect,
};

use crate::LOG;
use crate::chrome_manifest::{DeviceKitNineSliceStrategy, DeviceKitRenderStrategy};
use crate::chrome_source::DeviceKitFrameSource;
use crate::composition::{composed_composite, nine_slice_frame};
use crate::core_graphics_renderer::is_unused_placeholder_artwork;
use crate::error::{FrameResult, IosDeviceFrameResolutionError};
use crate::geometry::{
    DeviceFrameNativeRadii, NaturalFrame, RENDER_SCALE, chrome_volume_jobs_swapped, composite_upscale,
    derived_corner_radii, natural_composite_frame, nine_slice_plan, rotated_rect,
};
use crate::rendering::{IosDeviceFrameRaster, IosDeviceFrameRendering, IosDeviceFrameRotation};
use crate::resolver::on_render_queue;
use trail_logging::LogValue;

pub(crate) struct FrameRequest {
    pub source: Arc<DeviceKitFrameSource>,
    pub geometry: ScreenGeometry,
    pub panel_radii: Option<DeviceFrameNativeRadii>,
    pub volume_follows_orientation: bool,
    pub renderer: Arc<dyn IosDeviceFrameRendering>,
    pub device_udid: String,
}

/// Runs `body` on the render queue with the request.
async fn render<T: Send + 'static>(
    request: &Arc<FrameRequest>,
    body: impl FnOnce(&FrameRequest) -> FrameResult<T> + Send + 'static,
) -> FrameResult<T> {
    let request = request.clone();
    on_render_queue(move || body(&request)).await.unwrap_or(Err(IosDeviceFrameResolutionError::RasterizationFailed))
}

pub(crate) async fn build_frame(request: FrameRequest) -> FrameResult<PlatformDeviceFrame> {
    let request = Arc::new(request);
    let natural = match &request.source.strategy {
        DeviceKitRenderStrategy::Composite { name, sizing, padding, nine_slice } => {
            let path = request.source.pdf_path(name)?;
            let raster = {
                let path = path.clone();
                render(&request, move |request| request.renderer.render_pdf(&path, RENDER_SCALE)).await?
            };
            let padding = *padding;
            match fitted_composite(&request, raster.clone(), nine_slice.clone(), move |request, fitted| {
                composed_composite(fitted, padding, &request.source, &*request.renderer, 1.0)
            })
            .await
            {
                Err(IosDeviceFrameResolutionError::GeometryDoesNotFitArtwork) => {
                    let scale = match sizing {
                        Some(sizing) => composite_upscale(raster.pixel_size, sizing, &request.geometry)?,
                        None => None,
                    };
                    let Some(scale) = scale else {
                        return Err(IosDeviceFrameResolutionError::GeometryDoesNotFitArtwork);
                    };
                    render(&request, move |request| {
                        let scaled = request.renderer.render_pdf(&path, RENDER_SCALE * scale)?;
                        let fitted = natural_composite_frame(scaled, &request.geometry)?;
                        composed_composite(fitted, padding, &request.source, &*request.renderer, scale)
                    })
                    .await?
                }
                result => result?,
            }
        }
        DeviceKitRenderStrategy::NineSlice(nine_slice) => natural_nine_slice(&request, nine_slice.clone()).await?,
    };

    let (raster, rotation, frame_size) = (natural.raster, natural.rotation, natural.frame_size);
    let rotated_raster = render(&request, move |request| request.renderer.rotate(&raster, rotation)).await?;
    let display_rect = rotated_rect(&natural.display_rect, frame_size, rotation)?;
    let display = request.geometry.display;
    let corner_radii = match &request.panel_radii {
        Some(radii) => {
            radii.upright_corner_radii(display.map_or(0, |display| display.content_rotation), RENDER_SCALE)?
        }
        None => derived_corner_radii(&request.source, natural.bezel_inset)?,
    };
    // A multi-panel device swaps shell and radii when the lit panel changes. The chrome identifier
    // already differs between panels, but the screen ID keeps two panels that share artwork
    // distinct as well.
    let panel_revision = display
        .filter(|display| display.panel_count > 1)
        .map(|display| format!("-display{}", display.identifier))
        .unwrap_or_default();
    let source_revision = format!(
        "devicekit-{}{panel_revision}-{:x}-{}",
        request.source.chrome_identifier,
        fnv1a(&rotated_raster.png),
        rotation.as_str(),
    );
    let size = rotated_raster.pixel_size;
    // DeviceKit's composite artwork paints the display opening opaque black. It is the shell under
    // the live surface, not an overlay: drawn above the video layer it hides every frame.
    // CoreSimulator already includes display occlusions (the Dynamic Island) in the captured
    // screen, so the live surface sits on top of this raster.
    let layer = DeviceFrameLayer::new(
        DeviceFrameLayerRole::ShellUnderlay,
        None,
        size,
        None,
        ScreenRect::new(0.0, 0.0, size.width as f64, size.height as f64)?,
        "image/png",
        rotated_raster.png,
    )?;
    let natural_buttons = natural.buttons;
    let mut buttons = render(&request, move |request| {
        natural_buttons
            .into_iter()
            .map(|button| rotated_button(button, frame_size, rotation, &*request.renderer))
            .collect::<FrameResult<Vec<_>>>()
    })
    .await?;
    if request.volume_follows_orientation && chrome_volume_jobs_swapped(&request.source.buttons, rotation) {
        for button in &mut buttons {
            button.button = match button.button {
                HardwareButton::VolumeUp => HardwareButton::VolumeDown,
                HardwareButton::VolumeDown => HardwareButton::VolumeUp,
                other => other,
            };
        }
    }
    Ok(PlatformDeviceFrame::new(PlatformDeviceFrameFields {
        screen_geometry: request.geometry,
        frame_size: size,
        display_rect,
        corner_radii,
        source_revision,
        layers: vec![layer],
        buttons,
    })?)
}

/// The composite framing the screen, or the chrome's nine-slice when the composite leaves an
/// uneven bezel.
async fn fitted_composite(
    request: &Arc<FrameRequest>,
    raster: IosDeviceFrameRaster,
    nine_slice: Option<DeviceKitNineSliceStrategy>,
    compose: impl Fn(&FrameRequest, NaturalFrame) -> FrameResult<NaturalFrame> + Send + 'static,
) -> FrameResult<NaturalFrame> {
    let fitted = natural_composite_frame(raster, &request.geometry)?;
    if let Some(nine_slice) = nine_slice
        && !fitted.is_evenly_framed()
        && has_real_artwork(request, &nine_slice).await?
    {
        match natural_nine_slice(request, nine_slice).await {
            Ok(natural) => return Ok(natural),
            // The uneven composite still frames the screen; losing the shell altogether would be
            // worse than a thick bezel.
            Err(error) => LOG.debug(
                "iOS DeviceKit nine-slice fallback failed; keeping the composite",
                &[("udid", LogValue::id(&request.device_udid)), ("error", LogValue::error(&error))],
            ),
        }
    }
    render(request, move |request| compose(request, fitted)).await
}

async fn natural_nine_slice(
    request: &Arc<FrameRequest>,
    nine_slice: DeviceKitNineSliceStrategy,
) -> FrameResult<NaturalFrame> {
    let plan = nine_slice_plan(&request.geometry, &nine_slice)?;
    render(request, move |request| nine_slice_frame(plan, &nine_slice, &request.source, &*request.renderer)).await
}

/// Whether the chrome's edge-and-corner pieces are real artwork. DeviceKit ships `phone14` and
/// `phone15` (the iPhone Duo's) with pieces that are a solid red slab labelled "unused": a
/// placeholder for a chrome that is drawn only from its composite. Stretching it around the screen
/// puts that slab on the device, so such a chrome keeps its composite whatever the aspect.
async fn has_real_artwork(request: &Arc<FrameRequest>, nine_slice: &DeviceKitNineSliceStrategy) -> FrameResult<bool> {
    let path = request.source.pdf_path(&nine_slice.assets.top_left)?;
    render(request, move |request| {
        let raster = request.renderer.render_pdf(&path, RENDER_SCALE)?;
        Ok(!is_unused_placeholder_artwork(&raster))
    })
    .await
}

fn rotated_button(
    button: DeviceFrameButton,
    frame_size: ScreenPixelSize,
    rotation: IosDeviceFrameRotation,
    renderer: &dyn IosDeviceFrameRendering,
) -> FrameResult<DeviceFrameButton> {
    let turned_rect = |rect: &ScreenRect| rotated_rect(rect, frame_size, rotation);
    let rect = turned_rect(&button.rect)?;
    let artwork = match button.artwork {
        Some(artwork) if rotation != IosDeviceFrameRotation::None => {
            let turned = |image: &DeviceFrameInlineImage| -> FrameResult<DeviceFrameInlineImage> {
                let source = IosDeviceFrameRaster { png: image.data.clone(), pixel_size: image.pixel_size };
                let raster = renderer.rotate(&source, rotation)?;
                Ok(DeviceFrameInlineImage::new(raster.pixel_size, raster.png)?)
            };
            Some(DeviceFrameButtonArtwork {
                rest_rect: turned_rect(&artwork.rest_rect)?,
                revealed_rect: turned_rect(&artwork.revealed_rect)?,
                image: turned(&artwork.image)?,
                pressed_image: artwork.pressed_image.as_ref().map(turned).transpose()?,
                well: artwork
                    .well
                    .as_ref()
                    .map(|well| {
                        FrameResult::Ok(DeviceFrameButtonWell {
                            rect: turned_rect(&well.rect)?,
                            image: turned(&well.image)?,
                        })
                    })
                    .transpose()?,
            })
        }
        unturned => unturned,
    };
    Ok(DeviceFrameButton { button: button.button, rect, artwork })
}

/// FNV-1a.
fn fnv1a(data: &[u8]) -> u64 {
    data.iter().fold(0xcbf2_9ce4_8422_2325, |hash, byte| (hash ^ u64::from(*byte)).wrapping_mul(0x0100_0000_01b3))
}

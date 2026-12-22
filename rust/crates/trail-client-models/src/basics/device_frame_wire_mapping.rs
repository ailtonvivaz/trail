//! The device frame descriptor and its layer assets, validated.

use base64::Engine as _;

use super::*;

const MAXIMUM_LAYERS: usize = 8;
const MAXIMUM_ASSET_BYTES: i64 = 32 * 1_024 * 1_024;
const MAXIMUM_TOTAL_ASSET_BYTES: i64 = 64 * 1_024 * 1_024;

/// A validated frame layer whose bytes are still to be read.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrameLayerReference {
    pub role: DeviceFrameLayerRole,
    pub mask_polarity: Option<DeviceFrameMaskPolarity>,
    pub pixel_size: ScreenPixelSize,
    pub source_rect: ScreenRect,
    pub destination_rect: ScreenRect,
    pub content_type: String,
    pub sha256: String,
    pub byte_count: i64,
}

/// A validated frame description, held until every content-addressed layer is read; then
/// [`DeviceFrameReference::materialize`].
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrameReference {
    pub device_id: String,
    pub session_id: Option<String>,
    pub generation: Option<u64>,
    pub resolved_at_monotonic_nanoseconds: u64,
    pub source_revision: String,
    pub revision: String,
    pub screen_geometry: ScreenGeometry,
    pub frame_size: ScreenPixelSize,
    pub display_rect: ScreenRect,
    pub corner_radii: DeviceFrameCornerRadii,
    pub layers: Vec<DeviceFrameLayerReference>,
    pub buttons: Vec<DeviceFrameButton>,
    pub metadata: ResponseMetadata,
}

fn invalid(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned an invalid device frame response.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

impl TryFrom<trail_api::DeviceFrameDescriptor> for DeviceFrameReference {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceFrameDescriptor) -> Result<Self, Self::Error> {
        let provenance = || invalid("descriptor.provenance");
        // A live frame names its Session and generation together; a Session-less shell names
        // neither.
        let generation = match (&source.session_id, source.generation) {
            (Some(session_id), Some(raw)) => Some(
                positive(raw)
                    .filter(|_| is_canonical_identifier(session_id))
                    .ok_or_else(provenance)?,
            ),
            (None, None) => None,
            _ => return Err(provenance()),
        };
        let resolved_at = u64::try_from(source.resolved_at_monotonic_nanoseconds)
            .map_err(|_| provenance())?;
        if !is_canonical_identifier(&source.device_id)
            || !is_canonical_identifier(&source.source_revision)
            || source.source_revision.len() > 256
            || !is_canonical_fingerprint(&source.revision)
            || source.layers.is_empty()
            || source.layers.len() > MAXIMUM_LAYERS
        {
            return Err(provenance());
        }

        let screen_geometry = ScreenGeometry::try_from(source.screen_geometry)?;
        let frame_size = pixel_size(source.frame_size, "descriptor.frameSize")?;
        let display_rect = rect(source.display_rect, "descriptor.displayRect", frame_size)?;
        let corner_radii = radii(source.corner_radii, display_rect)?;
        let mut total = 0_i64;
        let layers = source
            .layers
            .into_iter()
            .map(|layer| layer_reference(layer, frame_size, &mut total))
            .collect::<Result<Vec<_>, _>>()?;
        if layers
            .iter()
            .all(|layer| layer.role == DeviceFrameLayerRole::DisplayMask)
        {
            return Err(invalid("descriptor.layers.shell"));
        }
        let buttons = source
            .buttons
            .unwrap_or_default()
            .into_iter()
            .map(|button| {
                let mapped = HardwareButton::from_raw(button.button.as_str())
                    .ok_or_else(|| invalid("descriptor.buttons.button"))?;
                Ok::<_, TrailClientError>(DeviceFrameButton {
                    button: mapped,
                    rect: rect(button.rect, "descriptor.buttons.rect", frame_size)?,
                    artwork: button
                        .artwork
                        .map(|source| artwork(source, frame_size))
                        .transpose()?,
                })
            })
            .collect::<Result<_, _>>()?;

        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            resolved_at_monotonic_nanoseconds: resolved_at,
            source_revision: source.source_revision,
            revision: source.revision,
            screen_geometry,
            frame_size,
            display_rect,
            corner_radii,
            layers,
            buttons,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl DeviceFrameReference {
    /// The frame with its bytes: one asset per layer, in order, each matching its size and digest.
    pub fn materialize(self, assets: Vec<Vec<u8>>) -> Result<DeviceFrame, TrailClientError> {
        if assets.len() != self.layers.len() {
            return Err(invalid("materialize.layerCount"));
        }
        let layers = self
            .layers
            .into_iter()
            .zip(assets)
            .map(|(layer, data)| {
                if i64::try_from(data.len()) != Ok(layer.byte_count)
                    || sha256_hex(&data) != layer.sha256
                {
                    return Err(invalid("materialize.asset"));
                }
                Ok(DeviceFrameLayer {
                    role: layer.role,
                    mask_polarity: layer.mask_polarity,
                    pixel_size: layer.pixel_size,
                    source_rect: layer.source_rect,
                    destination_rect: layer.destination_rect,
                    content_type: layer.content_type,
                    data,
                    sha256: layer.sha256,
                })
            })
            .collect::<Result<_, _>>()?;
        Ok(DeviceFrame {
            device_id: self.device_id,
            session_id: self.session_id,
            generation: self.generation,
            resolved_at_monotonic_nanoseconds: self.resolved_at_monotonic_nanoseconds,
            source_revision: self.source_revision,
            revision: self.revision,
            screen_geometry: self.screen_geometry,
            frame_size: self.frame_size,
            display_rect: self.display_rect,
            corner_radii: self.corner_radii,
            layers,
            buttons: self.buttons,
            metadata: self.metadata,
        })
    }

    /// Checks one layer asset response. `header` reads a response header by name.
    pub fn check_asset(
        &self,
        layer: &DeviceFrameLayerReference,
        header: impl Fn(&str) -> Option<String>,
        data: &[u8],
    ) -> Result<(), TrailClientError> {
        let required =
            |name: &str, field: &str| header(name).ok_or_else(|| invalid(field));
        let device_id = required("X-Trail-Device-ID", "asset.deviceId")?;
        let revision = required("X-Trail-Frame-Revision", "asset.revision")?;
        let digest = required("X-Trail-Asset-SHA256", "asset.sha256")?;
        let content_type = required("X-Trail-Asset-Content-Type", "asset.contentType")?;
        let length = required("Content-Length", "asset.contentLength")?
            .parse::<i64>()
            .map_err(|_| invalid("asset.contentLength"))?;
        if device_id != self.device_id
            || revision != self.revision
            || digest != layer.sha256
            || content_type != layer.content_type
            || length != layer.byte_count
            || length <= 0
            || length > MAXIMUM_ASSET_BYTES
        {
            return Err(invalid("asset.headers"));
        }
        if i64::try_from(data.len()) != Ok(layer.byte_count) || sha256_hex(data) != layer.sha256 {
            return Err(invalid("asset.integrity"));
        }
        Ok(())
    }
}

fn layer_reference(
    source: trail_api::DeviceFrameLayerDescriptor,
    frame_size: ScreenPixelSize,
    total: &mut i64,
) -> Result<DeviceFrameLayerReference, TrailClientError> {
    let role = DeviceFrameLayerRole::from_raw(source.role.as_str())
        .filter(|_| {
            source.byte_count > 0
                && source.byte_count <= MAXIMUM_ASSET_BYTES
                && is_canonical_fingerprint(&source.sha256)
        })
        .ok_or_else(|| invalid("descriptor.layer"))?;
    let mask_polarity = source
        .mask_polarity
        .and_then(|polarity| DeviceFrameMaskPolarity::from_raw(polarity.as_str()));
    if (role == DeviceFrameLayerRole::DisplayMask) != mask_polarity.is_some() {
        return Err(invalid("descriptor.layer.maskPolarity"));
    }
    let size = pixel_size(source.pixel_size, "descriptor.layer.pixelSize")?;
    let source_rect = rect(source.source_rect, "descriptor.layer.sourceRect", size)?;
    let destination_rect = rect(
        source.destination_rect,
        "descriptor.layer.destinationRect",
        frame_size,
    )?;
    *total = total
        .checked_add(source.byte_count)
        .filter(|sum| *sum <= MAXIMUM_TOTAL_ASSET_BYTES)
        .ok_or_else(|| invalid("descriptor.layer.totalByteCount"))?;
    Ok(DeviceFrameLayerReference {
        role,
        mask_polarity,
        pixel_size: size,
        source_rect,
        destination_rect,
        content_type: source.content_type.as_str().to_owned(),
        sha256: source.sha256,
        byte_count: source.byte_count,
    })
}

fn radii(
    source: trail_api::DeviceFrameCornerRadii,
    display_rect: ScreenRect,
) -> Result<DeviceFrameCornerRadii, TrailClientError> {
    let maximum = display_rect.width.min(display_rect.height) / 2.0;
    let values = [
        source.top_left,
        source.top_right,
        source.bottom_right,
        source.bottom_left,
    ];
    if !values
        .iter()
        .all(|value| value.is_finite() && *value >= 0.0 && *value <= maximum)
    {
        return Err(invalid("descriptor.cornerRadii"));
    }
    Ok(DeviceFrameCornerRadii {
        top_left: source.top_left,
        top_right: source.top_right,
        bottom_right: source.bottom_right,
        bottom_left: source.bottom_left,
    })
}

fn artwork(
    source: trail_api::DeviceFrameButtonArtwork,
    frame_size: ScreenPixelSize,
) -> Result<DeviceFrameButtonArtwork, TrailClientError> {
    let image = |value: trail_api::DeviceFrameInlineImage, field: &str| {
        let png = base64::engine::general_purpose::STANDARD
            .decode(&value.png)
            .ok()
            .filter(|png| !png.is_empty())
            .ok_or_else(|| invalid(field))?;
        Ok::<_, TrailClientError>(DeviceFrameInlineImage {
            pixel_size: pixel_size(value.pixel_size, field)?,
            png,
        })
    };
    Ok(DeviceFrameButtonArtwork {
        rest_rect: rect(
            source.rest_rect,
            "descriptor.buttons.artwork.restRect",
            frame_size,
        )?,
        revealed_rect: rect(
            source.revealed_rect,
            "descriptor.buttons.artwork.revealedRect",
            frame_size,
        )?,
        image: image(source.image, "descriptor.buttons.artwork.image")?,
        pressed_image: source
            .pressed_image
            .map(|value| image(value, "descriptor.buttons.artwork.pressedImage"))
            .transpose()?,
        well: source
            .well
            .map(|well| {
                Ok::<_, TrailClientError>(DeviceFrameButtonWell {
                    rect: rect(
                        well.rect,
                        "descriptor.buttons.artwork.well.rect",
                        frame_size,
                    )?,
                    image: image(well.image, "descriptor.buttons.artwork.well.image")?,
                })
            })
            .transpose()?,
    })
}

fn pixel_size(
    source: trail_api::ScreenPixelSize,
    field: &str,
) -> Result<ScreenPixelSize, TrailClientError> {
    if source.width <= 0 || source.height <= 0 {
        return Err(invalid(field));
    }
    Ok(ScreenPixelSize {
        width: source.width,
        height: source.height,
    })
}

/// A rectangle with area that lies inside an image of `bounds` pixels.
fn rect(
    source: trail_api::ScreenRect,
    field: &str,
    bounds: ScreenPixelSize,
) -> Result<ScreenRect, TrailClientError> {
    let finite = [source.x, source.y, source.width, source.height]
        .iter()
        .all(|value| value.is_finite());
    if !finite
        || source.x < 0.0
        || source.y < 0.0
        || source.width <= 0.0
        || source.height <= 0.0
        || source.x + source.width > bounds.width as f64
        || source.y + source.height > bounds.height as f64
    {
        return Err(invalid(field));
    }
    Ok(ScreenRect {
        x: source.x,
        y: source.y,
        width: source.width,
        height: source.height,
    })
}

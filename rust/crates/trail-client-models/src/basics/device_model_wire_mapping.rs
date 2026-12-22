//! The device model descriptor and its chunks, validated.

use super::*;

pub const MAXIMUM_DEVICE_MODEL_CHUNK_BYTES: i64 = 4 * 1_024 * 1_024;
const MAXIMUM_SOURCE_REVISION_BYTES: usize = 256;
const MAXIMUM_VARIANTS: usize = 8;

/// The error for a device model answer that does not hold together.
pub fn invalid_device_model(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned an invalid device model response.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

impl TryFrom<trail_api::DeviceModelDescriptor> for DeviceModelDescriptor {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceModelDescriptor) -> Result<Self, Self::Error> {
        let invalid = invalid_device_model;
        if !is_canonical_identifier(&source.device_id) {
            return Err(invalid("descriptor.deviceId"));
        }
        let kind = DeviceModelKind::from_raw(source.kind.as_str())
            .ok_or_else(|| invalid("descriptor.kind"))?;
        let format = DeviceModelFormat::from_raw(source.format.as_str())
            .ok_or_else(|| invalid("descriptor.format"))?;
        if !is_canonical_fingerprint(&source.sha256) {
            return Err(invalid("descriptor.sha256"));
        }
        if !(1..=Self::MAXIMUM_BYTE_COUNT).contains(&source.byte_count) {
            return Err(invalid("descriptor.byteCount"));
        }
        // A revision that looks like an absolute path is a daemon leaking a host path.
        if !is_canonical_identifier(&source.source_revision)
            || source.source_revision.len() > MAXIMUM_SOURCE_REVISION_BYTES
            || source.source_revision.starts_with('/')
        {
            return Err(invalid("descriptor.sourceRevision"));
        }
        let distinct: std::collections::BTreeSet<_> = source.variants.iter().collect();
        if source.variants.len() > MAXIMUM_VARIANTS
            || !source
                .variants
                .iter()
                .all(|variant| is_canonical_identifier(variant) && variant.len() <= 64)
            || distinct.len() != source.variants.len()
        {
            return Err(invalid("descriptor.variants"));
        }
        Ok(Self {
            device_id: source.device_id,
            kind,
            format,
            sha256: source.sha256,
            byte_count: source.byte_count,
            source_revision: source.source_revision,
            variants: source.variants,
            metadata: wire_metadata(source.metadata),
        })
    }
}

/// Checks one chunk against the descriptor and the range asked for. `header` reads a response
/// header by name.
pub fn check_device_model_chunk(
    header: impl Fn(&str) -> Option<String>,
    data: &[u8],
    descriptor: &DeviceModelDescriptor,
    offset: i64,
    length: i64,
) -> Result<(), TrailClientError> {
    let expected = length.min(descriptor.byte_count.saturating_sub(offset));
    let last = offset.saturating_add(expected).saturating_sub(1);
    let is = |name: &str, value: &str| header(name).as_deref() == Some(value);
    if !(is("X-Trail-Device-ID", &descriptor.device_id)
        && is("X-Trail-Asset-SHA256", &descriptor.sha256)
        && is("X-Trail-Asset-Byte-Count", &descriptor.byte_count.to_string())
        && is(
            "Content-Range",
            &format!("bytes {offset}-{last}/{}", descriptor.byte_count),
        )
        && is("Content-Length", &expected.to_string()))
    {
        return Err(invalid_device_model("asset.headers"));
    }
    if i64::try_from(data.len()) != Ok(expected) {
        return Err(invalid_device_model("asset.body.length"));
    }
    Ok(())
}

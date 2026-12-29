//! A screenshot response (headers and PNG) as a [`ScreenCapture`].

use sha2::{Digest, Sha256};

use super::*;

/// Lowercase hexadecimal SHA-256 of `data`.
pub fn sha256_hex(data: &[u8]) -> String {
    Sha256::digest(data).iter().map(|byte| format!("{byte:02x}")).collect()
}

fn invalid(field: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "The daemon returned an invalid screenshot response.")
        .with_details(vec![TrailErrorDetail::new("field", field)])
}

fn png_pixel_size(data: &[u8]) -> Result<ScreenPixelSize, TrailClientError> {
    const SIGNATURE: [u8; 8] = [137, 80, 78, 71, 13, 10, 26, 10];
    let read =
        |start: usize| data.get(start..start + 4).and_then(|bytes| bytes.try_into().ok()).map(u32::from_be_bytes);
    let header = data.len() >= 33
        && data.starts_with(&SIGNATURE)
        && read(8) == Some(13)
        && data.get(12..16) == Some(b"IHDR".as_slice());
    match (header, read(16), read(20)) {
        (true, Some(width), Some(height)) if width > 0 && height > 0 => {
            Ok(ScreenPixelSize { width: i64::from(width), height: i64::from(height) })
        }
        _ => Err(invalid("screenshot.png.IHDR")),
    }
}

/// Read the verified region of a full page. A missing edge is not a zero-height claim.
pub fn full_page_capture(
    header: impl Fn(&str) -> Option<String>,
    png: Vec<u8>,
    max_pages: i64,
) -> Result<FullPageScreenshot, TrailClientError> {
    let size = png_pixel_size(&png)?;
    let positive = |name: &str| {
        header(name).map(|value| value.parse::<u32>().ok().filter(|&n| n > 0).ok_or_else(|| invalid(name))).transpose()
    };
    let pages = positive("X-Trail-Page-Count")?
        .filter(|&n| i64::from(n) <= max_pages)
        .ok_or_else(|| invalid("X-Trail-Page-Count"))?;
    let stop = header("X-Trail-Page-Stop")
        .filter(|stop| matches!(stop.as_str(), "end" | "maxPages" | "timeout" | "size"))
        .ok_or_else(|| invalid("X-Trail-Page-Stop"))?;
    let viewport_height = positive("X-Trail-Viewport-Height")?
        .filter(|&n| (i64::from(n) == size.height && pages == 1) || (i64::from(n) < size.height && pages > 1))
        .ok_or_else(|| invalid("X-Trail-Viewport-Height"))?;
    let fixed_top_height = positive("X-Trail-Fixed-Top-Height")?;
    let fixed_bottom_height = positive("X-Trail-Fixed-Bottom-Height")?;
    let fixed = fixed_top_height.unwrap_or_default().saturating_add(fixed_bottom_height.unwrap_or_default());
    if fixed >= viewport_height || (pages == 1 && fixed > 0) {
        return Err(invalid("screenshot.fixedHeight"));
    }
    Ok(FullPageScreenshot { png, pages, stop, viewport_height, fixed_top_height, fixed_bottom_height })
}

/// Reads a screenshot response. `header` reads a response header by name; every provenance header
/// must be there, and the PNG must match the declared size and digest.
pub fn screen_capture(
    header: impl Fn(&str) -> Option<String>,
    png: Vec<u8>,
    protocol_version: TrailProtocolVersion,
) -> Result<ScreenCapture, TrailClientError> {
    fn parsed<T: std::str::FromStr>(
        header: &impl Fn(&str) -> Option<String>,
        name: &str,
    ) -> Result<T, TrailClientError> {
        header(name).and_then(|value| value.parse().ok()).ok_or_else(|| invalid(name))
    }
    let correlation_id: String = parsed(&header, "X-Trail-Correlation-ID")?;
    let device_id: String = parsed(&header, "X-Trail-Device-ID")?;
    let session_id: String = parsed(&header, "X-Trail-Session-ID")?;
    let generation: i64 = parsed(&header, "X-Trail-Session-Generation")?;
    let captured_at: i64 = parsed(&header, "X-Trail-Captured-At-Nanoseconds")?;
    let viewport = trail_api::ScreenRect {
        x: parsed(&header, "X-Trail-Viewport-X")?,
        y: parsed(&header, "X-Trail-Viewport-Y")?,
        width: parsed(&header, "X-Trail-Viewport-Width")?,
        height: parsed(&header, "X-Trail-Viewport-Height")?,
    };
    let pixel_size = trail_api::ScreenPixelSize {
        width: parsed(&header, "X-Trail-Pixel-Width")?,
        height: parsed(&header, "X-Trail-Pixel-Height")?,
    };
    let scale: f64 = parsed(&header, "X-Trail-Screen-Scale")?;
    let orientation = header("X-Trail-Screen-Orientation")
        .and_then(|value| wire_value(&value))
        .ok_or_else(|| invalid("X-Trail-Screen-Orientation"))?;
    let declared_sha256: String = parsed(&header, "X-Trail-Content-SHA256")?;
    let physical_orientation = header("X-Trail-Device-Physical-Orientation")
        .map(|value| wire_value(&value).ok_or_else(|| invalid("X-Trail-Device-Physical-Orientation")))
        .transpose()?;

    let digest_is_canonical = declared_sha256.len() == 64 && is_canonical_fingerprint(&declared_sha256);
    let (Some(generation), Ok(captured_at)) = (positive(generation), u64::try_from(captured_at)) else {
        return Err(invalid("screenshot.provenance"));
    };
    if correlation_id.is_empty() || device_id.is_empty() || session_id.is_empty() || !digest_is_canonical {
        return Err(invalid("screenshot.provenance"));
    }

    let geometry = ScreenGeometry::try_from(trail_api::ScreenGeometry {
        viewport_in_screen_points: viewport,
        pixel_size: Some(pixel_size),
        scale,
        orientation,
        device_physical_orientation: physical_orientation,
        display: None,
        corner_radii: None,
    })?;

    if png.is_empty() || png.len() > ScreenOutputLimits::MAXIMUM_SCREENSHOT_BYTES {
        return Err(invalid("screenshot.body"));
    }
    if geometry.pixel_size != Some(png_pixel_size(&png)?) {
        return Err(invalid("screenshot.png.IHDR"));
    }
    let computed = sha256_hex(&png);
    if computed != declared_sha256 {
        return Err(invalid("screenshot.sha256"));
    }
    Ok(ScreenCapture {
        device_id,
        png,
        geometry,
        sha256: computed,
        session_id,
        generation,
        captured_at_monotonic_nanoseconds: captured_at,
        metadata: ResponseMetadata { protocol_version, correlation_id },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn full_page_edges_must_leave_room_for_moving_content() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/122
        let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".to_vec();
        png.extend(400u32.to_be_bytes());
        png.extend(1200u32.to_be_bytes());
        png.resize(33, 0);
        let read = |bottom: &str| {
            full_page_capture(
                |key| {
                    Some(
                        match key {
                            "X-Trail-Page-Count" => "2",
                            "X-Trail-Page-Stop" => "maxPages",
                            "X-Trail-Viewport-Height" => "800",
                            "X-Trail-Fixed-Top-Height" => "100",
                            "X-Trail-Fixed-Bottom-Height" => bottom,
                            _ => return None,
                        }
                        .to_owned(),
                    )
                },
                png.clone(),
                2,
            )
        };
        assert_eq!(read("80").unwrap().fixed_bottom_height, Some(80));
        for invalid in ["0", "700", "-20", "4294967295"] {
            assert!(read(invalid).is_err());
        }
    }
}

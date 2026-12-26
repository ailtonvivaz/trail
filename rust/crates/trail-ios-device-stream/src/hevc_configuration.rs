use bytes::Bytes;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_device_contracts::IosDevicePixelSize;

#[cfg(target_os = "macos")]
use crate::native::hevc_format;
#[cfg(not(target_os = "macos"))]
use crate::portable::hevc_format;

/// What a decoder needs to start on a physical iPhone's HEVC stream: the `hvcC` record built by
/// CoreMedia from the stream's VPS/SPS/PPS (NAL unit header length 4, the AVCC framing the access
/// units use), and the size of the encoded picture.
///
/// The device encodes a picture padded to the encoder's block size (1216x2656 decoded); the
/// screen's own geometry (1206x2622) comes from lockdown, and the padding is at the right and
/// bottom.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceHevcConfiguration {
    /// The `hvcC` (HEVCDecoderConfigurationRecord) payload of the configuration chunk.
    pub hvc_c: Bytes,
    /// Visible picture size in pixels, conformance window applied.
    pub visible_pixels: IosDevicePixelSize,
}

impl IosDeviceHevcConfiguration {
    pub fn with_record(hvc_c: Bytes, visible_pixels: IosDevicePixelSize) -> Self {
        Self { hvc_c, visible_pixels }
    }

    /// `visible_pixels` is the size the sender computed from the SPS conformance window; without it
    /// the clean aperture CoreMedia derived from the SPS is used, then the coded dimensions.
    pub fn new(vps: &[u8], sps: &[u8], pps: &[u8], visible_pixels: Option<IosDevicePixelSize>) -> TrailResult<Self> {
        if [vps, sps, pps].iter().any(|set| set.is_empty()) {
            return Err(invalid("An HEVC parameter set is empty.".to_owned()));
        }
        let format = hevc_format(vps, sps, pps)
            .map_err(|status| invalid(format!("CoreMedia rejected the HEVC parameter sets (status {status}).")))?;
        let Some(record) = format.record else {
            return Err(invalid("CoreMedia produced no hvcC record for the HEVC parameter sets.".to_owned()));
        };
        let size = match visible_pixels.filter(|size| size.width > 0 && size.height > 0) {
            Some(size) => size,
            None => {
                let (width, height) = format.clean_aperture;
                if width >= 1.0 && height >= 1.0 {
                    IosDevicePixelSize { width: width.round() as i64, height: height.round() as i64 }
                } else {
                    let (width, height) = format.dimensions;
                    IosDevicePixelSize { width: width.into(), height: height.into() }
                }
            }
        };
        if !(size.width > 0 && size.height > 0) {
            return Err(invalid("The HEVC parameter sets describe an empty picture.".to_owned()));
        }
        Ok(Self::with_record(Bytes::from(record), size))
    }
}

fn invalid(message: String) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true)
}

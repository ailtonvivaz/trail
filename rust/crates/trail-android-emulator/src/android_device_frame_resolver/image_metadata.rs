//! The pixel size and content type of a skin image, read from its header alone.

use trail_runtime::ScreenPixelSize;

use super::{AndroidDeviceFrameResolutionError as Error, FrameFailure};

pub(super) struct AndroidFrameImageMetadata;

impl AndroidFrameImageMetadata {
    pub(super) fn pixel_size(data: &[u8]) -> Result<ScreenPixelSize, FrameFailure> {
        if Self::is_png(data) {
            return Self::png_pixel_size(data);
        }
        if Self::is_webp(data) {
            return Self::webp_pixel_size(data);
        }
        if Self::is_jpeg(data) {
            return Self::jpeg_pixel_size(data);
        }
        Err(Error::UnsupportedImageFormat.into())
    }

    pub(super) fn content_type(data: &[u8]) -> Result<&'static str, FrameFailure> {
        if Self::is_png(data) {
            return Ok("image/png");
        }
        if Self::is_webp(data) {
            return Ok("image/webp");
        }
        if Self::is_jpeg(data) {
            return Ok("image/jpeg");
        }
        Err(Error::UnsupportedImageFormat.into())
    }

    fn is_png(data: &[u8]) -> bool {
        data.starts_with(&[137, 80, 78, 71, 13, 10, 26, 10])
    }

    fn is_webp(data: &[u8]) -> bool {
        data.len() >= 12 && &data[0..4] == b"RIFF" && &data[8..12] == b"WEBP"
    }

    fn is_jpeg(data: &[u8]) -> bool {
        data.len() >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF
    }

    fn png_pixel_size(data: &[u8]) -> Result<ScreenPixelSize, FrameFailure> {
        if !(data.len() >= 24 && &data[12..16] == b"IHDR") {
            return Err(Error::MalformedImage.into());
        }
        Ok(ScreenPixelSize::new(i64::from(Self::big_endian_u32(data, 16)), i64::from(Self::big_endian_u32(data, 20)))?)
    }

    fn webp_pixel_size(data: &[u8]) -> Result<ScreenPixelSize, FrameFailure> {
        let mut offset = 12;
        while offset + 8 <= data.len() {
            let tag = &data[offset..offset + 4];
            let payload_length = Self::little_endian_u32(data, offset + 4) as usize;
            let payload_start = offset + 8;
            if !(payload_start <= data.len() && payload_length <= data.len() - payload_start) {
                return Err(Error::MalformedImage.into());
            }
            let payload = &data[payload_start..payload_start + payload_length];
            if tag == b"VP8X" {
                if payload.len() < 10 {
                    return Err(Error::MalformedImage.into());
                }
                let width = i64::from(payload[4]) | i64::from(payload[5]) << 8 | i64::from(payload[6]) << 16;
                let height = i64::from(payload[7]) | i64::from(payload[8]) << 8 | i64::from(payload[9]) << 16;
                return Ok(ScreenPixelSize::new(width + 1, height + 1)?);
            }
            if tag == b"VP8 " {
                if !(payload.len() >= 10 && payload[3] == 0x9D && payload[4] == 0x01 && payload[5] == 0x2A) {
                    return Err(Error::MalformedImage.into());
                }
                let width = i64::from(payload[6]) | (i64::from(payload[7]) & 0x3F) << 8;
                let height = i64::from(payload[8]) | (i64::from(payload[9]) & 0x3F) << 8;
                return Ok(ScreenPixelSize::new(width, height)?);
            }
            if tag == b"VP8L" {
                if !(payload.len() >= 5 && payload[0] == 0x2F) {
                    return Err(Error::MalformedImage.into());
                }
                let bits = u32::from(payload[1])
                    | u32::from(payload[2]) << 8
                    | u32::from(payload[3]) << 16
                    | u32::from(payload[4]) << 24;
                let width = i64::from(bits & 0x3FFF) + 1;
                let height = i64::from((bits >> 14) & 0x3FFF) + 1;
                return Ok(ScreenPixelSize::new(width, height)?);
            }
            offset = payload_start + payload_length + payload_length % 2;
        }
        Err(Error::MalformedImage.into())
    }

    fn jpeg_pixel_size(data: &[u8]) -> Result<ScreenPixelSize, FrameFailure> {
        let mut index = 2;
        while index + 9 <= data.len() {
            if data[index] != 0xFF {
                return Err(Error::MalformedImage.into());
            }
            while index < data.len() && data[index] == 0xFF {
                index += 1;
            }
            if index >= data.len() {
                break;
            }
            let marker = data[index];
            index += 1;
            if marker == 0xD8 || marker == 0xD9 {
                continue;
            }
            if index + 2 > data.len() {
                break;
            }
            let length = usize::from(data[index]) << 8 | usize::from(data[index + 1]);
            if !(length >= 2 && index + length <= data.len()) {
                break;
            }
            let is_start_of_frame = (0xC0..=0xC3).contains(&marker)
                || (0xC5..=0xC7).contains(&marker)
                || (0xC9..=0xCB).contains(&marker)
                || (0xCD..=0xCF).contains(&marker);
            if is_start_of_frame {
                if length < 8 {
                    break;
                }
                return Ok(ScreenPixelSize::new(
                    i64::from(data[index + 5]) << 8 | i64::from(data[index + 6]),
                    i64::from(data[index + 3]) << 8 | i64::from(data[index + 4]),
                )?);
            }
            index += length;
        }
        Err(Error::MalformedImage.into())
    }

    fn big_endian_u32(data: &[u8], offset: usize) -> u32 {
        u32::from_be_bytes([data[offset], data[offset + 1], data[offset + 2], data[offset + 3]])
    }

    fn little_endian_u32(data: &[u8], offset: usize) -> u32 {
        u32::from_le_bytes([data[offset], data[offset + 1], data[offset + 2], data[offset + 3]])
    }
}

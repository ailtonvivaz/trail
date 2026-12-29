//! A viewer can replay the scroll with the original viewport and pin each verified edge.
//! A seam is inside moving content. It cannot tell us how tall a header or footer was.

use super::Frame;
use image::RgbaImage;
use std::ops::Range;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

/// Heights in upright PNG pixels. An absent edge must scroll with the rest of the image.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PageViewport {
    pub height: u32,
    pub fixed_top_height: Option<u32>,
    pub fixed_bottom_height: Option<u32>,
}

impl PageViewport {
    pub(super) fn single(height: u32) -> Self {
        Self { height, fixed_top_height: None, fixed_bottom_height: None }
    }

    // Start with just the space outside the scroll container. In particular, do not
    // pin a floating tab bar with rows visible underneath it, or padding inside a list.
    pub(super) fn candidates(height: u32, rows: Range<usize>) -> Self {
        if rows.is_empty() || rows.end > height as usize {
            return Self::single(height);
        }
        Self {
            height,
            fixed_top_height: (rows.start > 0).then_some(rows.start as u32),
            fixed_bottom_height: (rows.end < height as usize).then_some(height - rows.end as u32),
        }
    }

    // A collapsing header can change the top boundary without affecting the footer.
    // An edge dropped at any verified step cannot come back on a later frame.
    pub(super) fn verify(&mut self, first: &Frame, next: &Frame, rows: Range<usize>) {
        let candidate = Self::candidates(self.height, rows.clone());
        if self.fixed_top_height != candidate.fixed_top_height
            || (self.fixed_top_height.is_some() && !first.matches_in(next, 0..rows.start))
        {
            self.fixed_top_height = None;
        }
        if self.fixed_bottom_height != candidate.fixed_bottom_height
            || (self.fixed_bottom_height.is_some() && !first.matches_in(next, rows.end..self.height as usize))
        {
            self.fixed_bottom_height = None;
        }
    }

    pub(super) fn encode(self, image: &RgbaImage) -> TrailResult<Vec<u8>> {
        let mut bytes = Vec::new();
        self.write_png(image, &mut bytes)
            .map_err(|_| TrailError::new(TrailErrorCode::Internal, "Couldn’t encode the full-page PNG."))?;
        Ok(bytes)
    }

    fn write_png(self, image: &RgbaImage, bytes: &mut Vec<u8>) -> Result<(), png::EncodingError> {
        let mut encoder = png::Encoder::new(bytes, image.width(), image.height());
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::Fast);
        encoder.set_filter(png::Filter::Adaptive);
        for (key, height) in [
            ("viewportHeight", Some(self.height)),
            ("fixedTopHeight", self.fixed_top_height),
            ("fixedBottomHeight", self.fixed_bottom_height),
        ] {
            if let Some(height) = height {
                encoder.add_text_chunk(key.to_owned(), height.to_string())?;
            }
        }
        let mut writer = encoder.write_header()?;
        writer.write_image_data(image.as_raw())?;
        writer.finish()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgba;

    fn frame(offset: u8, top: u8, bottom: u8) -> Frame {
        Frame::new(RgbaImage::from_fn(80, 120, |x, y| {
            let value = match y {
                0..16 => top,
                106.. => bottom,
                _ => y as u8 + offset,
            };
            Rgba([value, x as u8, 0, 255])
        }))
    }

    #[test]
    fn a_collapsing_header_does_not_discard_a_verified_footer() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/122
        let first = frame(0, 1, 2);
        let mut viewport = PageViewport::candidates(120, 16..106);
        viewport.verify(&first, &frame(40, 1, 2), 10..106);
        viewport.verify(&first, &frame(80, 1, 2), 16..106);
        assert_eq!(viewport.fixed_top_height, None);
        assert_eq!(viewport.fixed_bottom_height, Some(14));
        viewport.verify(&first, &frame(90, 1, 3), 16..106);
        assert_eq!(viewport, PageViewport::single(120));
    }

    #[test]
    fn a_full_bleed_list_never_pins_rows_just_because_they_look_alike() {
        let first = frame(0, 1, 2);
        let mut viewport = PageViewport::candidates(120, 0..120);
        viewport.verify(&first, &frame(60, 1, 2), 0..120);
        assert_eq!(viewport, PageViewport::single(120));
    }

    #[test]
    fn a_joined_png_keeps_native_pixels_and_only_verified_heights() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/122
        let first = frame(0, 1, 2);
        for (bottom, expected) in [(2, Some("14")), (3, None)] {
            let next = frame(40, 1, bottom);
            let mut viewport = PageViewport::candidates(120, 16..106);
            viewport.verify(&first, &next, 16..106);
            let mut output = first.image.clone();
            assert!(first.overlap(&next).unwrap().append(&mut output, &next.image));
            let png = viewport.encode(&output).unwrap();
            let reader = png::Decoder::new(std::io::Cursor::new(&png)).read_info().unwrap();
            let field = |key: &str| {
                reader
                    .info()
                    .uncompressed_latin1_text
                    .iter()
                    .find(|chunk| chunk.keyword == key)
                    .map(|chunk| chunk.text.as_str())
            };
            assert_eq!(field("viewportHeight"), Some("120"));
            assert_eq!(field("fixedTopHeight"), Some("16"));
            assert_eq!(field("fixedBottomHeight"), expected);
            assert_eq!(image::load_from_memory(&png).unwrap().into_rgba8(), output);
        }
    }
}

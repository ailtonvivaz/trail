//! A picture in plain memory, with padded rows as an encoder's may have.

use trail_base::TrailResult;

use super::h264_encoder::H264Picture;

const PADDING: usize = 8;
const UNTOUCHED: u8 = 0xA5;

pub(super) struct TestPicture {
    width: usize,
    height: usize,
    bytes: Vec<u8>,
}

impl TestPicture {
    pub(super) fn new(width: usize, height: usize) -> Self {
        Self { width, height, bytes: vec![UNTOUCHED; (width * 4 + PADDING) * height] }
    }

    fn stride(&self) -> usize {
        self.width * 4 + PADDING
    }

    pub(super) fn rows(&self) -> impl Iterator<Item = &[u8]> {
        self.bytes.chunks_exact(self.stride()).map(|row| &row[..self.width * 4])
    }

    pub(super) fn padding_untouched(&self) -> bool {
        self.bytes.chunks_exact(self.stride()).all(|row| row[self.width * 4..].iter().all(|byte| *byte == UNTOUCHED))
    }
}

impl H264Picture for TestPicture {
    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn write(&mut self, fill: &mut dyn FnMut(&mut [u8], usize)) -> TrailResult<()> {
        let stride = self.stride();
        fill(&mut self.bytes, stride);
        Ok(())
    }

    fn read(&self, look: &mut dyn FnMut(&[u8], usize)) -> TrailResult<()> {
        look(&self.bytes, self.stride());
        Ok(())
    }
}

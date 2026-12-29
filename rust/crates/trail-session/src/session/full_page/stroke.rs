//! Sample the native display while a swipe is running. The settled frame decides how
//! far the list actually moved, even when the last few frames are an elastic rebound.

use super::overlap::Motion;
use super::{Frame, LiveScreenFrameConnection, RgbaImage, Run, unreliable};
use std::sync::Arc;
use trail_base::{TrailResult, runtime_deadline};

impl Run<'_> {
    pub(super) async fn live_frame(&self) -> TrailResult<Frame> {
        let geometry = self.snapshot.geometry;
        let frame = self
            .access
            .with_platform_connection::<dyn LiveScreenFrameConnection, _, _, _>(|connection| async move {
                connection.live_screen_frame(geometry).await
            })
            .await?;
        let pixels = RgbaImage::from_raw(frame.width, frame.height, frame.rgba).ok_or_else(unreliable)?;
        if pixels.dimensions() != self.frame.image.dimensions() {
            return Err(unreliable());
        }
        Ok(Frame::new(pixels))
    }
}

#[derive(Default)]
pub(super) struct Stroke {
    pub frames: Vec<(Motion, Arc<Frame>)>,
}

impl Stroke {
    pub fn is_empty(&self) -> bool {
        self.frames.is_empty()
    }

    pub async fn sample(&mut self, run: &Run<'_>) -> TrailResult<()> {
        let clock = run.access.runtime_clock();
        // Do not keep a video in memory. Bound intermediate frames independently of
        // the output image and keep only frames that advance by a quarter of a screen.
        let capacity = (96 * 1024 * 1024 / run.frame.image.len()).min(8);
        while self.frames.len() < capacity {
            let next = runtime_deadline(65_000_000, clock.as_ref());
            run.focus.check()?;
            self.consider(&run.frame, run.live_frame().await?);
            clock.sleep_until(next).await;
        }
        Ok(())
    }

    fn consider(&mut self, first: &Frame, candidate: Frame) {
        let previous = self.frames.last().map_or(first, |(_, frame)| frame.as_ref());
        if let Some(motion) = previous.overlap(&candidate)
            && motion.distance >= first.image.height() / 4
        {
            self.frames.push((motion, Arc::new(candidate)));
        }
    }

    /// A direct match needs no intermediate frames. Otherwise use the shortest
    /// verified prefix that reaches the final screen and discard the overshoot.
    pub fn finish(&mut self, first: &Frame, last: Arc<Frame>) -> TrailResult<()> {
        if self.frames.is_empty() {
            let motion = first.motion(&last)?.ok_or_else(unreliable)?;
            self.frames.push((motion, last));
            return Ok(());
        }
        let (count, motion) = std::iter::once(first)
            .chain(self.frames.iter().map(|(_, frame)| frame.as_ref()))
            .enumerate()
            .find_map(|(count, frame)| frame.overlap(&last).map(|motion| (count, motion)))
            .ok_or_else(unreliable)?;
        self.frames.truncate(count);
        self.frames.push((motion, last));
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgba;

    fn page(offset: u32) -> Frame {
        Frame::new(RgbaImage::from_fn(48, 120, |x, y| Rgba([(y + offset) as u8, x as u8, 0, 255])))
    }

    #[test]
    fn a_continuous_pass_keeps_the_rows_before_the_bounce_once() {
        let first = page(0);
        let mut stroke = Stroke::default();
        for offset in [0, 22, 58, 128, 206] {
            stroke.consider(&first, page(offset));
        }
        stroke.finish(&first, Arc::new(page(188))).unwrap();
        let mut output = first.image;
        for (motion, frame) in stroke.frames {
            assert!(motion.append(&mut output, &frame.image));
        }
        assert_eq!(output.height(), 308);
        for (y, row) in output.rows().enumerate() {
            assert!(row.into_iter().all(|pixel| pixel[0] == y as u8));
        }
    }

    #[test]
    fn a_missing_section_in_the_middle_of_a_swipe_fails() {
        let first = page(0);
        let mut stroke = Stroke::default();
        stroke.consider(&first, page(40));
        assert!(stroke.finish(&first, Arc::new(page(190))).is_err());
    }
}

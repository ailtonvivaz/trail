use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{PlatformVisualSample, ScreenGeometry, ScreenStreamEpoch, visual_observation_limits};

use super::framebuffer::IosSimulatorFramebuffer;

pub struct IosSimulatorVisualSampler;

impl IosSimulatorVisualSampler {
    pub fn sample(
        frame: &IosSimulatorFramebuffer,
        geometry: ScreenGeometry,
        epoch: ScreenStreamEpoch,
        sequence: u64,
    ) -> TrailResult<PlatformVisualSample> {
        let unsupported = || {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS Simulator framebuffer is not a supported BGRA surface.",
            )
        };
        if frame.surface.bytes_per_element() < 4 {
            return Err(unsupported());
        }
        let luma = frame
            .surface
            .read(|bytes, row_bytes| {
                let (width, height) =
                    (visual_observation_limits::SAMPLE_WIDTH, visual_observation_limits::SAMPLE_HEIGHT);
                let mut output = vec![0u8; visual_observation_limits::SAMPLE_BYTE_COUNT];
                for sample_y in 0..height {
                    let source_y = frame.height.saturating_sub(1).min((sample_y * 2 + 1) * frame.height / (height * 2));
                    for sample_x in 0..width {
                        let source_x =
                            frame.width.saturating_sub(1).min((sample_x * 2 + 1) * frame.width / (width * 2));
                        let offset = source_y * row_bytes + source_x * 4;
                        let pixel = bytes.get(offset..offset + 3)?;
                        let (blue, green, red) = (u16::from(pixel[0]), u16::from(pixel[1]), u16::from(pixel[2]));
                        output[sample_y * width + sample_x] = ((54 * red + 183 * green + 19 * blue) >> 8) as u8;
                    }
                }
                Some(output)
            })
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The iOS Simulator framebuffer could not be locked for visual sampling.",
                )
                .retryable(true)
            })?
            .ok_or_else(unsupported)?;
        PlatformVisualSample::new(epoch, sequence, frame.captured_at_monotonic_nanoseconds, geometry, luma)
    }
}

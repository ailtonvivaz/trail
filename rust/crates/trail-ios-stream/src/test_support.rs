//! Framebuffers and geometries the tests share.

use trail_runtime::{DevicePhysicalOrientation, ScreenGeometry, ScreenPixelSize, ScreenRect};

use crate::stream::{IosSimulatorFramebuffer, IosSimulatorFramebufferDescriptor, Surface};

/// A BGRA surface filled with one pixel.
pub fn surface(width: usize, height: usize, bgra: [u8; 4]) -> Surface {
    let surface = Surface::new_bgra(width, height).expect("a surface");
    fill(&surface, bgra);
    surface
}

pub fn fill(surface: &Surface, bgra: [u8; 4]) {
    let width = surface.width();
    surface
        .write(|bytes, stride| {
            for row in bytes.chunks_mut(stride) {
                for pixel in row[..width * 4].chunks_exact_mut(4) {
                    pixel.copy_from_slice(&bgra);
                }
            }
        })
        .expect("a lockable surface");
}

pub fn frame_of(identifier: &str, surface: Surface, seed: u32, captured_at: u64) -> IosSimulatorFramebuffer {
    IosSimulatorFramebuffer {
        descriptor: IosSimulatorFramebufferDescriptor { identifier: identifier.to_owned() },
        width: surface.width(),
        height: surface.height(),
        surface,
        seed,
        captured_at_monotonic_nanoseconds: captured_at,
    }
}

pub fn pixel_size(width: i64, height: i64) -> ScreenPixelSize {
    ScreenPixelSize::new(width, height).expect("a pixel size")
}

/// Geometry of `width`×`height` points at `scale`, held in `orientation`.
pub fn geometry(width: f64, height: f64, scale: f64, orientation: DevicePhysicalOrientation) -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width, height).expect("a viewport"),
        Some(pixel_size((width * scale).round() as i64, (height * scale).round() as i64)),
        scale,
        Some(orientation),
        None,
        None,
    )
    .expect("a geometry")
}

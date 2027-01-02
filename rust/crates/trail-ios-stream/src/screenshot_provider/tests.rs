use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use sha2::{Digest, Sha256};
use tokio::sync::mpsc as async_mpsc;
use trail_base::TrailErrorCode;
use trail_runtime::{
    DevicePhysicalOrientation, DevicePosture, ScreenDisplay, ScreenGeometry, ScreenOrientation, ScreenRect,
};

use super::*;
use crate::stream::Surface;
use crate::test_support::{frame_of, geometry, pixel_size};

/// Pixels in BGRA, over rows `bytes_per_row` apart.
fn frame(width: usize, height: usize, bytes_per_row: usize, pixels: &[[u8; 4]]) -> IosSimulatorFramebuffer {
    assert_eq!(pixels.len(), width * height);
    let surface = Surface::with_stride(width, height, bytes_per_row).expect("a surface");
    surface
        .write(|bytes, stride| {
            for (row, source) in bytes.chunks_mut(stride).zip(pixels.chunks(width)) {
                for (into, from) in row.chunks_exact_mut(4).zip(source) {
                    into.copy_from_slice(from);
                }
            }
        })
        .expect("a lockable surface");
    frame_of("screenshot-test", surface, 1, 123_456_789)
}

fn seed_geometry(width: f64, height: f64) -> ScreenGeometry {
    let orientation =
        if width > height { DevicePhysicalOrientation::LandscapeLeft } else { DevicePhysicalOrientation::Portrait };
    geometry(width, height, 1.0, orientation)
}

fn decoded(png: &[u8]) -> (u32, u32, Vec<u8>) {
    let mut reader = png::Decoder::new(png).read_info().expect("a PNG header");
    let mut bytes = vec![0; reader.output_buffer_size()];
    let info = reader.next_frame(&mut bytes).expect("a PNG frame");
    bytes.truncate(info.buffer_size());
    (info.width, info.height, bytes)
}

#[test]
fn padded_bgra_rows_become_a_lossless_full_resolution_png() {
    let frame = frame(2, 1, 16, &[[0, 0, 255, 255], [0, 0, 0, 255]]);
    let seed = seed_geometry(2.0, 1.0);
    let screenshot = IosSimulatorScreenshotPngEncoder.encode(&frame, &seed).unwrap();
    assert_eq!(screenshot.geometry, seed);
    assert_eq!(screenshot.geometry.pixel_size, Some(pixel_size(2, 1)));
    let (width, height, bytes) = decoded(&screenshot.png);
    assert_eq!((width, height), (2, 1));
    assert_eq!(bytes, [255, 0, 0, 255, 0, 0, 0, 255]);
    let digest: String = Sha256::digest(&screenshot.png).iter().map(|byte| format!("{byte:02x}")).collect();
    assert_eq!(screenshot.sha256, digest);
    // A second lock proves the encoder balanced its read-only lock and unlock.
    assert!(frame.surface.read(|_, _| ()).is_some());
}

#[test]
fn surface_dimensions_drive_visual_orientation_without_inventing_physical_orientation() {
    let frame = frame(3, 2, 12, &[[0, 255, 0, 255]; 6]);
    let seed = seed_geometry(2.0, 3.0);
    let screenshot = IosSimulatorScreenshotPngEncoder.encode(&frame, &seed).unwrap();
    assert_eq!(screenshot.geometry.pixel_size, Some(pixel_size(3, 2)));
    assert_eq!(screenshot.geometry.viewport_in_screen_points, ScreenRect::new(0.0, 0.0, 3.0, 2.0).unwrap());
    assert_eq!(screenshot.geometry.orientation, ScreenOrientation::Landscape);
    assert_eq!(screenshot.geometry.device_physical_orientation, None);
}

#[derive(Default)]
struct Calls {
    /// The panel each read asked for.
    reads: Vec<Option<ScreenPixelSize>>,
    closes: u32,
}

struct FakeReader {
    frame: IosSimulatorFramebuffer,
    calls: Mutex<Calls>,
    /// When present, a read reports its entry and waits to be released.
    gate: Option<(async_mpsc::UnboundedSender<()>, Mutex<mpsc::Receiver<()>>)>,
}

impl FakeReader {
    fn of(frame: IosSimulatorFramebuffer) -> Arc<Self> {
        Arc::new(Self { frame, calls: Mutex::default(), gate: None })
    }

    fn reads(&self) -> Vec<Option<ScreenPixelSize>> {
        self.calls.lock().unwrap().reads.clone()
    }

    fn closes(&self) -> u32 {
        self.calls.lock().unwrap().closes
    }
}

impl IosSimulatorFramebufferReading for FakeReader {
    fn read(&self, native_pixel_size: Option<ScreenPixelSize>) -> TrailResult<IosSimulatorFramebuffer> {
        self.calls.lock().unwrap().reads.push(native_pixel_size);
        if let Some((entered, release)) = &self.gate {
            entered.send(()).unwrap();
            release.lock().unwrap().recv_timeout(Duration::from_secs(30)).unwrap();
        }
        Ok(self.frame.clone())
    }

    fn close(&self) {
        self.calls.lock().unwrap().closes += 1;
    }
}

fn provider(reader: Arc<FakeReader>) -> IosSimulatorScreenshotProvider {
    IosSimulatorScreenshotProvider::with_reader(media_queue("screenshot-provider-test"), reader)
}

#[tokio::test]
async fn each_screenshot_reads_the_screen_until_session_teardown() {
    let reader = FakeReader::of(frame(2, 2, 8, &[[255, 0, 0, 255]; 4]));
    let provider = provider(reader.clone());
    let seed = seed_geometry(2.0, 2.0);
    provider.prepare().await.unwrap();
    let first = provider.capture(seed).await.unwrap();
    let second = provider.capture(seed).await.unwrap();
    assert_eq!(first.geometry, second.geometry);
    assert_eq!(first.sha256, second.sha256);
    assert_eq!((reader.reads(), reader.closes()), (vec![None; 3], 0));
    provider.shutdown().await;
    assert_eq!(provider.capture(seed).await.unwrap_err().code, TrailErrorCode::Cancelled);
    assert_eq!((reader.reads().len(), reader.closes()), (3, 1));
}

#[tokio::test]
async fn a_caller_leaves_while_the_setup_is_still_blocked() {
    let (entered, mut entry) = async_mpsc::unbounded_channel();
    let (release, released) = mpsc::channel();
    let reader = Arc::new(FakeReader {
        frame: frame(1, 1, 4, &[[0, 0, 0, 255]]),
        calls: Mutex::default(),
        gate: Some((entered, Mutex::new(released))),
    });
    let provider = Arc::new(provider(reader.clone()));
    let preparing = provider.clone();
    let task = tokio::spawn(async move { preparing.prepare().await });
    entry.recv().await.unwrap();
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    release.send(()).unwrap();
    provider.shutdown().await;
    assert_eq!(reader.closes(), 1);
}

#[test]
fn a_quarter_turn_moves_the_top_left_pixel_to_the_top_right() {
    // 2×1: red then blue. One clockwise turn gives 1×2: red on top, blue below.
    let image = Pixels { width: 2, height: 1, bytes: vec![0, 0, 255, 255, 255, 0, 0, 255] };
    let turned = image.clone().rotated(1);
    assert_eq!((turned.width, turned.height), (1, 2));
    assert_eq!(turned.bytes, [0, 0, 255, 255, 255, 0, 0, 255]);
    assert_eq!(image.clone().rotated(0), image);
}

#[test]
fn only_a_native_shaped_frame_of_a_quarter_turned_panel_is_turned_upright() {
    let geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 2853.0 / 3.0, 2007.0 / 3.0).unwrap(),
        Some(pixel_size(2853, 2007)),
        3.0,
        None,
        Some(ScreenDisplay::new(3, 2, Some(DevicePosture::Unfolded), pixel_size(2007, 2853), 1).unwrap()),
        None,
    )
    .unwrap();
    let shaped = |width, height| frame_of("panel", Surface::new_bgra(width, height).expect("a surface"), 1, 1);
    assert_eq!(IosSimulatorScreenshotPngEncoder::upright_quarter_turns(&shaped(2853, 2007), &geometry), 0);
    assert_eq!(IosSimulatorScreenshotPngEncoder::upright_quarter_turns(&shaped(2007, 2853), &geometry), 1);
}

#[tokio::test]
async fn a_live_frame_preserves_the_native_pixels_without_row_padding() {
    let provider = provider(FakeReader::of(frame(2, 1, 16, &[[35, 25, 0, 255], [0, 0, 64, 128]])));
    let live = provider.live_frame(seed_geometry(2.0, 1.0)).await.unwrap();
    assert_eq!((live.width, live.height), (2, 1));
    assert_eq!(live.rgba, [0, 25, 35, 255, 128, 0, 0, 128]);
    provider.shutdown().await;
}

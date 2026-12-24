//! The first picture of the Emulator's mirror when its notice comes without the picture.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::FutureExt as _;
use tokio::sync::mpsc;
use trail_android_control::{
    AndroidEmulatorScreenCapturing, AndroidEmulatorScreenFrame, AndroidEmulatorScreenPixelFormat,
    AndroidEmulatorScreenRotation,
};
use trail_android_stream::{
    AndroidDisplayRotationChanges, AndroidDisplayRotationSignaling, AndroidEmulatorScreenStreamConfiguration,
    AndroidEmulatorScreenStreamDependencies, AndroidEmulatorScreenStreamSource, AndroidScreenStreamSourceEvent,
    AndroidScreenStreamSourcing, H264CompressionOutcome, H264CompressionOutput, H264Encoder, H264EncoderConfiguration,
    H264EncoderFactory, H264Picture,
};
use trail_base::{
    Buffering, ContinuousRuntimeClock, ThrowingEventSender, ThrowingEventStream, TrailError, TrailResult,
    throwing_event_stream,
};
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect};

const WIDTH: u32 = 32;
const HEIGHT: u32 = 64;

fn frame(pixels: Bytes) -> AndroidEmulatorScreenFrame {
    AndroidEmulatorScreenFrame {
        format: AndroidEmulatorScreenPixelFormat::Rgb888,
        width: WIDTH,
        height: HEIGHT,
        pixels,
        sequence: 1,
        produced_at_microseconds: 0,
        rotation: AndroidEmulatorScreenRotation::Portrait,
        received_at: std::time::SystemTime::UNIX_EPOCH,
    }
}

/// Announces one frame, writes nothing in the frames file and then goes still.
#[derive(Default)]
struct StillEmulator(Mutex<Option<ThrowingEventSender<AndroidEmulatorScreenFrame, TrailError>>>);

#[async_trait]
impl AndroidEmulatorScreenCapturing for StillEmulator {
    async fn screenshot(
        &self,
        _format: AndroidEmulatorScreenPixelFormat,
        _maximum_width: i64,
        _maximum_height: i64,
        _display: i64,
    ) -> TrailResult<AndroidEmulatorScreenFrame> {
        Ok(frame(vec![0xff; (WIDTH * HEIGHT * 3) as usize].into()))
    }

    fn screen_frames(
        &self,
        _format: AndroidEmulatorScreenPixelFormat,
        _maximum_width: i64,
        _maximum_height: i64,
        _display: i64,
        _shared_memory_handle: Option<&str>,
        buffering: Buffering,
    ) -> ThrowingEventStream<AndroidEmulatorScreenFrame, TrailError> {
        let (sender, stream) = throwing_event_stream(buffering);
        sender.send(frame(Bytes::new()));
        *self.0.lock().unwrap() = Some(sender);
        stream
    }
}

struct NeverTurns;

#[async_trait]
impl AndroidDisplayRotationSignaling for NeverTurns {
    async fn changes(&self) -> TrailResult<Box<dyn AndroidDisplayRotationChanges>> {
        Ok(Box::new(Self))
    }
}

#[async_trait]
impl AndroidDisplayRotationChanges for NeverTurns {
    async fn next(&mut self) -> TrailResult<Option<()>> {
        std::future::pending().await
    }

    async fn close(&mut self) {}
}

struct Picture {
    width: usize,
    height: usize,
    rows: Vec<u8>,
}

impl H264Picture for Picture {
    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn write(&mut self, fill: &mut dyn FnMut(&mut [u8], usize)) -> TrailResult<()> {
        fill(&mut self.rows, self.width * 4);
        Ok(())
    }

    fn read(&self, look: &mut dyn FnMut(&[u8], usize)) -> TrailResult<()> {
        look(&self.rows, self.width * 4);
        Ok(())
    }
}

/// "Encodes" a picture as its own rows.
struct RawEncoder(usize, usize);

#[async_trait]
impl H264Encoder for RawEncoder {
    fn make_picture(&self) -> TrailResult<Box<dyn H264Picture>> {
        Ok(Box::new(Picture { width: self.0, height: self.1, rows: vec![0; self.0 * self.1 * 4] }))
    }

    async fn encode(
        &self,
        picture: &dyn H264Picture,
        _frame_index: u64,
        force_keyframe: bool,
    ) -> TrailResult<H264CompressionOutcome> {
        let mut payload = Bytes::new();
        picture.read(&mut |rows, _| payload = Bytes::copy_from_slice(rows))?;
        Ok(H264CompressionOutcome::Encoded(H264CompressionOutput {
            is_keyframe: force_keyframe,
            decoder_configuration: None,
            payload,
        }))
    }

    fn change_bit_rate(&self, _average_bit_rate: u32) -> TrailResult<()> {
        Ok(())
    }

    fn close(&self) {}
}

struct RawEncoders;

impl H264EncoderFactory for RawEncoders {
    fn make_encoder(
        &self,
        width: i64,
        height: i64,
        _configuration: &H264EncoderConfiguration,
    ) -> TrailResult<Box<dyn H264Encoder>> {
        Ok(Box::new(RawEncoder(width as usize, height as usize)))
    }
}

#[tokio::test]
async fn a_still_screen_whose_first_notice_has_no_picture_is_shown_from_a_screenshot() {
    let folder = tempfile::tempdir().unwrap();
    let emulator: Arc<dyn AndroidEmulatorScreenCapturing> = Arc::new(StillEmulator::default());
    let source = AndroidEmulatorScreenStreamSource::new(AndroidEmulatorScreenStreamDependencies {
        serial: "emulator-5554".into(),
        connection: Arc::new(move || Ok(emulator.clone())),
        mapping_path: folder.path().join("frames").join("screen.frames"),
        rotation_signal: Arc::new(NeverTurns),
        read_rotation: Arc::new(|| async { Ok(0) }.boxed()),
        live_geometry: None,
        encoder_factory: Arc::new(RawEncoders),
        configuration: AndroidEmulatorScreenStreamConfiguration {
            maximum_size: i64::from(HEIGHT),
            ..Default::default()
        },
        clock: ContinuousRuntimeClock::shared(),
    });
    let (events, mut received) = mpsc::unbounded_channel();
    let geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, f64::from(WIDTH), f64::from(HEIGHT)).unwrap(),
        Some(ScreenPixelSize::new(i64::from(WIDTH), i64::from(HEIGHT)).unwrap()),
        1.0,
        None,
        None,
        None,
    )
    .unwrap();
    source
        .start(
            geometry,
            Arc::new(move |event| {
                if let AndroidScreenStreamSourceEvent::Packet(packet) = event {
                    // The test may be over.
                    let _ = events.send(packet.payload);
                }
            }),
            Arc::new(|error| panic!("the stream ended: {error}")),
        )
        .unwrap();
    let first = received.recv().await.unwrap();
    source.stop().await;
    assert!(first.iter().all(|byte| *byte == 0xff), "the first picture is not the screenshot");
}

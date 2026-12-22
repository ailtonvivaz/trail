use std::sync::{Arc, Mutex};

use bytes::Bytes;
use trail_android_stream::{H264CompressionOutcome, H264CompressionOutput, H264EncoderConfiguration, H264Picture};
use trail_base::{ContinuousRuntimeClock, TrailResult};
use trail_runtime::{DevicePhysicalOrientation, ScreenGeometry, ScreenStreamEpoch};
use trail_stream::ScreenStreamProducerMetricsRecorder;

use crate::stream::*;
use crate::test_support::{fill, frame_of, geometry, surface};

struct Picture {
    width: usize,
    height: usize,
    bytes: Vec<u8>,
}

impl H264Picture for Picture {
    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn write(&mut self, fill: &mut dyn FnMut(&mut [u8], usize)) -> TrailResult<()> {
        fill(&mut self.bytes, self.width * 4);
        Ok(())
    }

    fn read(&self, look: &mut dyn FnMut(&[u8], usize)) -> TrailResult<()> {
        look(&self.bytes, self.width * 4);
        Ok(())
    }
}

#[derive(Default)]
struct Session {
    size: Mutex<(usize, usize)>,
    pending: Mutex<Vec<IosH264CompressionCompletion>>,
    first_pictures: Mutex<Vec<Arc<dyn H264Picture>>>,
    forced: Mutex<Vec<bool>>,
    indexes: Mutex<Vec<u64>>,
    closes: Mutex<usize>,
    configuration: Mutex<Option<H264EncoderConfiguration>>,
}

impl Session {
    fn pending(&self) -> usize {
        self.pending.lock().unwrap().len()
    }

    fn first_pixel(&self) -> Vec<u8> {
        let mut pixel = Vec::new();
        self.first_pictures.lock().unwrap()[0].read(&mut |bytes, _| pixel = bytes[..4].to_vec()).unwrap();
        pixel
    }

    fn complete(&self, outcome: H264CompressionOutcome) {
        let completion = self.pending.lock().unwrap().remove(0);
        completion(Ok(outcome));
    }
}

struct SessionHandle(Arc<Session>);

impl IosH264CompressionSession for SessionHandle {
    fn make_picture(&self) -> TrailResult<Box<dyn H264Picture>> {
        let (width, height) = *self.0.size.lock().unwrap();
        Ok(Box::new(Picture { width, height, bytes: vec![0; width * height * 4] }))
    }

    fn encode(
        &self,
        picture: Arc<dyn H264Picture>,
        frame_index: u64,
        force_keyframe: bool,
        completion: IosH264CompressionCompletion,
    ) {
        self.0.first_pictures.lock().unwrap().push(picture);
        self.0.forced.lock().unwrap().push(force_keyframe);
        self.0.indexes.lock().unwrap().push(frame_index);
        self.0.pending.lock().unwrap().push(completion);
    }

    fn close(&self) {
        *self.0.closes.lock().unwrap() += 1;
    }
}

struct Sessions(Arc<Session>);

impl IosH264CompressionSessionFactory for Sessions {
    fn make_session(
        &self,
        width: usize,
        height: usize,
        configuration: &H264EncoderConfiguration,
        _: &CallbackQueue,
    ) -> TrailResult<Box<dyn IosH264CompressionSession>> {
        *self.0.size.lock().unwrap() = (width, height);
        *self.0.configuration.lock().unwrap() = Some(*configuration);
        Ok(Box::new(SessionHandle(self.0.clone())))
    }
}

struct Fixture {
    session: Arc<Session>,
    metrics: Arc<ScreenStreamProducerMetricsRecorder>,
    encoder: IosSimulatorH264Encoder,
    outcomes: Arc<Mutex<Vec<IosSimulatorH264EncodingOutcome>>>,
}

fn epoch(value: u64) -> ScreenStreamEpoch {
    ScreenStreamEpoch::new(value).unwrap()
}

fn portrait(width: usize, height: usize) -> ScreenGeometry {
    geometry(width as f64, height as f64, 1.0, DevicePhysicalOrientation::Portrait)
}

fn frame(width: usize, height: usize, bgra: [u8; 4]) -> IosSimulatorFramebuffer {
    frame_of("encoder-test", surface(width, height, bgra), 1, 123_456_789)
}

fn fixture(width: usize, height: usize, configuration: H264EncoderConfiguration) -> Fixture {
    let session = Arc::new(Session::default());
    let metrics = Arc::new(ScreenStreamProducerMetricsRecorder::new());
    metrics.begin_epoch(epoch(1));
    let encoder = IosSimulatorH264Encoder::new(
        &media_queue("h264-test"),
        width,
        height,
        0,
        &configuration,
        metrics.clone(),
        ContinuousRuntimeClock::shared(),
        &Sessions(session.clone()),
    )
    .unwrap();
    Fixture { session, metrics, encoder, outcomes: Arc::default() }
}

impl Fixture {
    fn encode(&self, frame: &IosSimulatorFramebuffer, epoch_value: u64, sequence: u64, force: bool) {
        let outcomes = self.outcomes.clone();
        self.encoder.encode(
            frame,
            portrait(frame.width, frame.height),
            epoch(epoch_value),
            sequence,
            force,
            Box::new(move |result| outcomes.lock().unwrap().push(result.expect("an outcome"))),
        );
    }

    fn outcomes(&self) -> Vec<IosSimulatorH264EncodingOutcome> {
        self.outcomes.lock().unwrap().clone()
    }
}

fn keyframe(configuration: &[u8], payload: &[u8]) -> H264CompressionOutcome {
    H264CompressionOutcome::Encoded(H264CompressionOutput {
        is_keyframe: true,
        decoder_configuration: Some(Bytes::copy_from_slice(configuration)),
        payload: Bytes::copy_from_slice(payload),
    })
}

const AVCC: [u8; 4] = [1, 66, 0, 31];

fn encoded(outcome: &IosSimulatorH264EncodingOutcome) -> &IosSimulatorH264EncodedFrame {
    match outcome {
        IosSimulatorH264EncodingOutcome::Encoded(frame) => frame,
        other => panic!("expected an encoded frame, got {other:?}"),
    }
}

#[test]
fn pixels_are_copied_into_stable_storage_before_the_asynchronous_encode() {
    let fixture = fixture(4, 3, H264EncoderConfiguration::default());
    let frame = frame(4, 3, [7, 11, 19, 255]);
    fixture.encode(&frame, 1, 1, true);
    assert_eq!(fixture.session.pending(), 1);
    assert_eq!(fixture.session.first_pixel(), [7, 11, 19, 255]);
    let statistics = fixture.metrics.snapshot(epoch(1));
    assert_eq!(statistics.stable_pixel_copy_count, 1);
    assert_eq!(statistics.stable_pixel_copied_byte_count, 48);

    fill(&frame.surface, [31, 37, 41, 255]);
    assert_eq!(fixture.session.first_pixel(), [7, 11, 19, 255]);
    fixture.session.complete(keyframe(&[1, 100, 0, 31], &[0, 0, 0, 2, 0x65, 0x80]));
    fixture.encoder.invalidate();
    fixture.encoder.invalidate();

    let outcomes = fixture.outcomes();
    let output = encoded(&outcomes[0]);
    assert_eq!(output.decoder_configuration.as_deref(), Some(&[1, 100, 0, 31][..]));
    assert!(output.is_keyframe);
    assert_eq!(*fixture.session.closes.lock().unwrap(), 1);
    assert_eq!(
        *fixture.session.configuration.lock().unwrap(),
        Some(H264EncoderConfiguration {
            target_frame_rate: 60,
            average_bit_rate: 6_000_000,
            maximum_key_frame_interval: 600
        })
    );
    assert_eq!(*fixture.session.forced.lock().unwrap(), [true]);
    assert_eq!(*fixture.session.indexes.lock().unwrap(), [1]);
}

#[test]
fn a_backpressure_drop_is_not_terminal_and_is_counted() {
    let fixture = fixture(2, 2, H264EncoderConfiguration::default());
    fixture.encode(&frame(2, 2, [1, 2, 3, 255]), 1, 1, true);
    fixture.session.complete(H264CompressionOutcome::Dropped);
    assert_eq!(fixture.outcomes(), [IosSimulatorH264EncodingOutcome::Dropped]);
    let statistics = fixture.metrics.snapshot(epoch(1));
    assert_eq!(statistics.producer_dropped_frame_count, 1);
    assert_eq!(statistics.encoded_frame_count, 0);
}

#[test]
fn the_decoder_configuration_is_emitted_once_per_epoch() {
    let fixture = fixture(2, 2, H264EncoderConfiguration::default());
    let frame = frame(2, 2, [1, 2, 3, 255]);
    for (sequence, epoch) in [(1, 1), (2, 1), (3, 2)] {
        fixture.encode(&frame, epoch, sequence, true);
        fixture.session.complete(keyframe(&AVCC, &[0, 0, 0, 1, sequence as u8]));
    }
    fixture.encoder.invalidate();
    let outcomes = fixture.outcomes();
    let frames: Vec<_> = outcomes.iter().map(encoded).collect();
    assert_eq!(frames.iter().map(|frame| frame.sequence).collect::<Vec<_>>(), [1, 2, 3]);
    assert_eq!(frames.iter().map(|frame| frame.epoch).collect::<Vec<_>>(), [epoch(1), epoch(1), epoch(2)]);
    let configurations: Vec<_> = frames.iter().map(|frame| frame.decoder_configuration.as_deref()).collect();
    assert_eq!(configurations, [Some(&AVCC[..]), None, Some(&AVCC[..])]);
    assert!(frames.iter().all(|frame| frame.geometry == portrait(2, 2)));
    assert_eq!(*fixture.session.forced.lock().unwrap(), [true, true, true]);
}

#[test]
fn an_identical_frame_that_is_not_forced_is_neither_copied_nor_encoded() {
    let fixture = fixture(3, 2, H264EncoderConfiguration::default());
    let frame = frame(3, 2, [1, 2, 3, 255]);
    fixture.encode(&frame, 1, 1, true);
    fixture.session.complete(keyframe(&AVCC, &[0, 0, 0, 1, 0x65]));
    fixture.encode(&frame, 1, 2, false);
    assert_eq!(fixture.session.pending(), 0);
    assert_eq!(*fixture.session.forced.lock().unwrap(), [true]);
    let outcomes = fixture.outcomes();
    assert_eq!(outcomes.len(), 2);
    assert_eq!(outcomes[1], IosSimulatorH264EncodingOutcome::Unchanged);
    let statistics = fixture.metrics.snapshot(epoch(1));
    assert_eq!(statistics.stable_pixel_copy_count, 1);
    assert_eq!(statistics.stable_pixel_copied_byte_count, 24);
}

#[test]
fn a_one_byte_change_is_encoded_despite_the_same_surface_and_seed() {
    let fixture = fixture(3, 2, H264EncoderConfiguration::default());
    let frame = frame(3, 2, [1, 2, 3, 255]);
    fixture.encode(&frame, 1, 1, true);
    fixture.session.complete(keyframe(&AVCC, &[0, 0, 0, 1, 0x65]));
    frame.surface.write(|bytes, stride| bytes[stride + 2 * 4 + 3] ^= 0x01).unwrap();
    fixture.encode(&frame, 1, 2, false);
    assert_eq!(fixture.session.pending(), 1);
    assert_eq!(*fixture.session.forced.lock().unwrap(), [true, false]);
    assert_eq!(fixture.metrics.snapshot(epoch(1)).stable_pixel_copy_count, 2);
    fixture.session.complete(H264CompressionOutcome::Encoded(H264CompressionOutput {
        is_keyframe: false,
        decoder_configuration: None,
        payload: Bytes::from_static(&[0, 0, 0, 1, 0x41]),
    }));
    encoded(&fixture.outcomes()[1]);
}

#[test]
fn a_forced_keyframe_bypasses_the_content_comparison() {
    let fixture = fixture(2, 2, H264EncoderConfiguration::default());
    let frame = frame(2, 2, [4, 5, 6, 255]);
    for sequence in 1..=2 {
        fixture.encode(&frame, 1, sequence, true);
        assert_eq!(fixture.session.pending(), 1);
        fixture.session.complete(keyframe(&AVCC, &[0, 0, 0, 1, 0x65]));
    }
    assert_eq!(*fixture.session.forced.lock().unwrap(), [true, true]);
    assert_eq!(fixture.metrics.snapshot(epoch(1)).stable_pixel_copy_count, 2);
}

#[test]
fn the_encoder_is_fed_a_regular_presentation_timeline() {
    let configuration = H264EncoderConfiguration { target_frame_rate: 24, ..Default::default() };
    let fixture = fixture(2, 2, configuration);
    let frame = frame(2, 2, [1, 2, 3, 255]);
    for sequence in 1..=3 {
        fixture.encode(&frame, 1, sequence, true);
        fixture.session.complete(keyframe(&AVCC, &[0, 0, 0, 2, 0x65, 0x80]));
    }
    assert_eq!(*fixture.session.indexes.lock().unwrap(), [1, 2, 3]);
    assert_eq!(fixture.session.configuration.lock().unwrap().map(|c| c.target_frame_rate), Some(24));
}

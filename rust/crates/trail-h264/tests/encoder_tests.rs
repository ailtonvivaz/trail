//! The encoders against real frames. The system's runs where it opens; OpenH264's always.
#![cfg(any(target_os = "linux", windows))]

use std::time::Instant;

use openh264::OpenH264API;
use openh264::decoder::{Decoder, DecoderConfig, Flush};
use openh264::formats::YUVSource;
use trail_android_stream::{H264CompressionOutcome, H264CompressionOutput, H264Encoder, H264EncoderConfiguration};
use trail_base::TrailErrorCode;
use trail_h264::{H264Backend, SystemH264EncoderFactory};

const WIDTH: usize = 322;
const HEIGHT: usize = 640;

fn configuration() -> H264EncoderConfiguration {
    H264EncoderConfiguration { target_frame_rate: 60, average_bit_rate: 4_000_000, maximum_key_frame_interval: 600 }
}

/// The encoders this computer has.
fn encoders(width: usize, height: usize) -> Vec<(H264Backend, Box<dyn H264Encoder>)> {
    let factory = SystemH264EncoderFactory::default();
    let make = |backend| factory.make_encoder_with(backend, width as i64, height as i64, &configuration());
    let mut encoders = vec![(H264Backend::OpenH264, make(H264Backend::OpenH264).unwrap())];
    match make(H264Backend::SYSTEM) {
        Ok(encoder) => encoders.push((H264Backend::SYSTEM, encoder)),
        Err(error) => eprintln!("the system's encoder is not covered here: {error:?}"),
    }
    encoders
}

/// A white square that moves over a red screen.
fn draw(step: usize, width: usize) -> impl FnMut(&mut [u8], usize) {
    move |rows, stride| {
        for (y, row) in rows.chunks_mut(stride).enumerate() {
            for (x, pixel) in row[..width * 4].chunks_exact_mut(4).enumerate() {
                let square = (step * 8..step * 8 + 64).contains(&x) && (100..164).contains(&y);
                pixel.copy_from_slice(if square { &[255, 255, 255, 255] } else { &[0, 0, 255, 255] });
            }
        }
    }
}

async fn encode(encoder: &dyn H264Encoder, step: usize, width: usize, force: bool) -> H264CompressionOutput {
    let mut picture = encoder.make_picture().unwrap();
    picture.write(&mut draw(step, width)).unwrap();
    match encoder.encode(&*picture, step as u64, force).await.unwrap() {
        H264CompressionOutcome::Encoded(output) => output,
        H264CompressionOutcome::Dropped => panic!("frame {step} was dropped"),
    }
}

fn start_codes(units: &mut Vec<u8>, bytes: &[u8]) {
    units.extend_from_slice(&[0, 0, 0, 1]);
    units.extend_from_slice(bytes);
}

/// The stream as Annex B, which OpenH264's decoder reads.
fn annex_b(output: &H264CompressionOutput) -> Vec<u8> {
    let mut stream = Vec::new();
    if let Some(record) = &output.decoder_configuration {
        let length = |at: usize| usize::from(u16::from_be_bytes([record[at], record[at + 1]]));
        assert_eq!((record[0], record[4], record[5]), (1, 0xFF, 0xE1));
        let sps = length(6);
        start_codes(&mut stream, &record[8..8 + sps]);
        assert_eq!(record[8 + sps], 1);
        let pps = length(9 + sps);
        start_codes(&mut stream, &record[11 + sps..11 + sps + pps]);
    }
    let mut rest = &output.payload[..];
    while let Some((length, after)) = rest.split_first_chunk::<4>() {
        let (unit, next) = after.split_at(u32::from_be_bytes(*length) as usize);
        start_codes(&mut stream, unit);
        rest = next;
    }
    assert!(rest.is_empty());
    stream
}

/// Luma of the middle of the square and of a point outside of it.
fn square_and_background(decoded: &impl YUVSource, step: usize) -> (u8, u8) {
    assert_eq!(decoded.dimensions(), (WIDTH, HEIGHT));
    let at = |x: usize, y: usize| decoded.y()[y * decoded.strides().0 + x];
    (at(step * 8 + 32, 132), at(300, 500))
}

#[tokio::test]
async fn frames_decode_to_what_was_drawn_and_key_frames_come_when_asked() {
    const FRAMES: usize = 20;
    for (backend, encoder) in encoders(WIDTH, HEIGHT) {
        // The decoder keeps pictures of the Main profile back; they come out in order.
        let settings = DecoderConfig::new().flush_after_decode(Flush::NoFlush);
        let mut decoder = Decoder::with_api_config(OpenH264API::from_source(), settings).unwrap();
        let mut seen = Vec::new();
        for step in 0..FRAMES {
            if step == 12 {
                encoder.change_bit_rate(1_000_000).unwrap();
            }
            let output = encode(&*encoder, step, WIDTH, step == 7).await;
            let keyframe = step == 0 || step == 7;
            assert_eq!(output.is_keyframe, keyframe, "{backend:?} {step}");
            assert_eq!(output.decoder_configuration.is_some(), keyframe, "{backend:?} {step}");
            if let Some(decoded) = decoder.decode(&annex_b(&output)).unwrap() {
                seen.push(square_and_background(&decoded, seen.len()));
            }
        }
        for decoded in decoder.flush_remaining().unwrap() {
            seen.push(square_and_background(&decoded, seen.len()));
        }
        assert_eq!(seen.len(), FRAMES, "{backend:?}");
        for (step, (square, background)) in seen.into_iter().enumerate() {
            let near = square.abs_diff(235) < 8 && background.abs_diff(63) < 8;
            assert!(near, "{backend:?} {step}: {square} {background}");
        }
    }
}

#[tokio::test]
async fn a_picture_is_sealed_once_encoded_and_encodes_again() {
    for (_, encoder) in encoders(WIDTH, HEIGHT) {
        let mut picture = encoder.make_picture().unwrap();
        picture.write(&mut draw(0, WIDTH)).unwrap();
        encoder.encode(&*picture, 0, false).await.unwrap();
        let error = picture.write(&mut |_, _| panic!("lent after it was sealed")).unwrap_err();
        assert!(error.details.iter().any(|detail| detail.value == "pixel_buffer_already_submitted"));
        encoder.encode(&*picture, 1, true).await.unwrap();
    }
}

#[tokio::test]
async fn a_closed_encoder_refuses_everything_and_a_foreign_picture_is_refused() {
    let mut encoders = encoders(WIDTH, HEIGHT);
    let (_, other) = self::encoders(64, 64).remove(0);
    for (_, encoder) in &mut encoders {
        let foreign = other.make_picture().unwrap();
        let error = encoder.encode(&*foreign, 0, false).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);

        let picture = encoder.make_picture().unwrap();
        encoder.close();
        encoder.close();
        assert_eq!(encoder.encode(&*picture, 0, false).await.unwrap_err().code, TrailErrorCode::Cancelled);
        assert_eq!(encoder.change_bit_rate(1).unwrap_err().code, TrailErrorCode::Cancelled);
        assert_eq!(encoder.make_picture().err().unwrap().code, TrailErrorCode::Cancelled);
    }
}

#[test]
fn a_size_or_a_rate_of_zero_is_refused() {
    let factory = SystemH264EncoderFactory::default();
    for backend in [H264Backend::OpenH264, H264Backend::SYSTEM] {
        let error = factory.make_encoder_with(backend, 0, 64, &configuration()).err().unwrap();
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        let still = H264EncoderConfiguration { average_bit_rate: 0, ..configuration() };
        let error = factory.make_encoder_with(backend, 64, 64, &still).err().unwrap();
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    }
}

/// `cargo test --release -p trail-h264 -- --ignored --nocapture` prints the time per frame.
#[tokio::test]
#[ignore = "a measurement"]
async fn time_per_phone_sized_frame() {
    const FRAMES: usize = 300;
    for (backend, encoder) in encoders(720, 1_600) {
        let (mut bytes, started) = (0, Instant::now());
        for step in 0..FRAMES {
            bytes += encode(&*encoder, step % 80, 720, false).await.payload.len();
        }
        let each = started.elapsed() / FRAMES as u32;
        println!("{}: {each:?} per 720x1600 frame, drawing included, {bytes} bytes", backend.name());
    }
}

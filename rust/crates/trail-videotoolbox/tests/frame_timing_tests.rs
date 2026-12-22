//! Timings of one Emulator frame, run by hand:
//! `cargo test -p trail-videotoolbox --release --test frame_timing_tests -- --ignored --nocapture`
#![cfg(target_os = "macos")]

use std::time::{Duration, Instant};

use trail_android_control::AndroidEmulatorScreenPixelFormat;
use trail_android_stream::{AndroidEmulatorFrameConverter, H264EncoderConfiguration, H264EncoderFactory};
use trail_videotoolbox::VideoToolboxH264EncoderFactory;

const WIDTH: i64 = 1_080;
const HEIGHT: i64 = 2_400;
const SAMPLES: usize = 300;

fn report(what: &str, mut times: Vec<Duration>) {
    times.sort();
    let at = |percent: usize| times[(times.len() - 1) * percent / 100].as_secs_f64() * 1_000.0;
    println!("{what}: p50 {:.2} ms, p95 {:.2} ms, {} samples", at(50), at(95), times.len());
}

#[tokio::test]
#[ignore = "a measurement, not a check"]
async fn times_one_frame() {
    let configuration = H264EncoderConfiguration { average_bit_rate: 8_000_000, ..Default::default() };
    for (format, bytes) in
        [(AndroidEmulatorScreenPixelFormat::Rgb888, 3), (AndroidEmulatorScreenPixelFormat::Rgba8888, 4)]
    {
        // Two different screens of text-like detail, so the encoder has something to do.
        let frames = [1usize, 2].map(|seed| {
            (0..(WIDTH * HEIGHT) as usize * bytes)
                .map(|at| {
                    if (at / bytes / 9 + at / bytes / WIDTH as usize / 17 * seed).is_multiple_of(3) { 20 } else { 235 }
                })
                .collect::<Vec<u8>>()
        });
        for turns in 0..4 {
            let (width, height) = AndroidEmulatorFrameConverter::upright_size(WIDTH, HEIGHT, turns);
            let encoder = VideoToolboxH264EncoderFactory.make_encoder(width, height, &configuration).unwrap();
            let [mut convert, mut luma, mut encode] = [(); 3].map(|()| Vec::with_capacity(SAMPLES));
            for index in 0..SAMPLES {
                let started = Instant::now();
                let mut picture = encoder.make_picture().unwrap();
                let frame = &frames[index / 30 % 2];
                AndroidEmulatorFrameConverter::upright(picture.as_mut(), frame, format, WIDTH, HEIGHT, turns).unwrap();
                convert.push(started.elapsed());

                let started = Instant::now();
                AndroidEmulatorFrameConverter::luma(picture.as_ref()).unwrap();
                luma.push(started.elapsed());

                let started = Instant::now();
                encoder.encode(picture.as_ref(), index as u64, false).await.unwrap();
                encode.push(started.elapsed());

                // The mirror's 60 Hz, so the encoder is not measured saturated.
                std::thread::sleep(Duration::from_millis(16));
            }
            report(&format!("{format:?} turns {turns} convert"), convert);
            report(&format!("{format:?} turns {turns} luma"), luma);
            report(&format!("{format:?} turns {turns} encode {width}x{height}"), encode);
        }
    }
}

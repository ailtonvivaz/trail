//! The real encoder on synthetic pictures: no device, window or permission.
#![cfg(target_os = "macos")]

use trail_android_stream::{
    H264CompressionOutcome, H264CompressionOutput, H264Encoder, H264EncoderConfiguration, H264EncoderFactory,
    H264Picture,
};
use trail_base::TrailErrorCode;
use trail_videotoolbox::{H264AVCCAccessUnit, VideoToolboxH264EncoderFactory};

const WIDTH: i64 = 320;
const HEIGHT: i64 = 640;

fn encoder() -> Box<dyn H264Encoder> {
    VideoToolboxH264EncoderFactory.make_encoder(WIDTH, HEIGHT, &H264EncoderConfiguration::default()).unwrap()
}

/// A picture with a band that moves with `step`.
fn picture(encoder: &dyn H264Encoder, step: usize) -> Box<dyn H264Picture> {
    let mut picture = encoder.make_picture().unwrap();
    picture
        .write(&mut |rows, stride| {
            for (y, row) in rows.chunks_exact_mut(stride).enumerate() {
                let value = if (y + step * 16) % 128 < 32 { 230 } else { 30 };
                for (x, pixel) in row.chunks_exact_mut(4).enumerate() {
                    pixel.copy_from_slice(&[value, (x % 256) as u8, value, 255]);
                }
            }
        })
        .unwrap();
    picture
}

/// The NAL unit types of an access unit with four-byte lengths, which must cover it exactly.
fn nal_types(payload: &[u8]) -> Vec<u8> {
    let mut rest = payload;
    let mut types = Vec::new();
    while !rest.is_empty() {
        let (length, body) = rest.split_at(4);
        let length = u32::from_be_bytes(length.try_into().unwrap()) as usize;
        assert!(length > 0 && length <= body.len(), "NAL length {length} of {}", body.len());
        types.push(body[0] & 0x1F);
        rest = &body[length..];
    }
    types
}

async fn encoded(encoder: &dyn H264Encoder, index: u64, force: bool) -> H264CompressionOutput {
    let picture = picture(encoder, index as usize);
    match encoder.encode(picture.as_ref(), index, force).await.unwrap() {
        H264CompressionOutcome::Encoded(output) => output,
        H264CompressionOutcome::Dropped => panic!("frame {index} was dropped"),
    }
}

/// The record carries an SPS and a PPS behind four-byte NAL lengths.
fn assert_decoder_configuration(record: &[u8]) {
    assert_eq!(record[0], 1);
    assert_eq!(record[4] & 0x03, 3);
    let sps_length = usize::from(u16::from_be_bytes([record[6], record[7]]));
    assert_eq!(record[5] & 0x1F, 1);
    assert_eq!(record[8] & 0x1F, 7);
    let pps = 8 + sps_length;
    assert_eq!(record[pps], 1);
    assert_eq!(record[pps + 3] & 0x1F, 8);
}

#[tokio::test]
async fn encodes_an_idr_with_its_record_then_deltas_and_an_idr_when_asked() {
    let encoder = encoder();
    let mut outputs = Vec::new();
    for index in 0..6 {
        if index == 4 {
            encoder.change_bit_rate(2_000_000).unwrap();
        }
        outputs.push(encoded(encoder.as_ref(), index, index == 3).await);
    }

    for (index, output) in outputs.iter().enumerate() {
        let is_idr = index == 0 || index == 3;
        assert_eq!(output.is_keyframe, is_idr, "frame {index}");
        assert_eq!(nal_types(&output.payload).contains(&5), is_idr, "frame {index}");
        assert_eq!(H264AVCCAccessUnit::contains_idr(&output.payload, 4), is_idr, "frame {index}");
        assert_eq!(output.decoder_configuration.is_some(), is_idr, "frame {index}");
        if let Some(record) = &output.decoder_configuration {
            assert_decoder_configuration(record);
        }
    }
}

#[tokio::test]
async fn encodes_the_same_picture_again_and_seals_it_against_writes() {
    let encoder = encoder();
    let mut picture = picture(encoder.as_ref(), 0);

    encoder.encode(picture.as_ref(), 0, true).await.unwrap();
    let again = encoder.encode(picture.as_ref(), 1, true).await.unwrap();

    assert!(matches!(again, H264CompressionOutcome::Encoded(output) if output.is_keyframe));
    let refused = picture.write(&mut |_, _| unreachable!("a submitted picture is not lent")).unwrap_err();
    assert_eq!(refused.detail_value("reason"), Some("pixel_buffer_already_submitted"));
}

#[tokio::test]
async fn closing_answers_frames_in_flight_and_refuses_later_ones() {
    let encoder = encoder();
    let pictures: Vec<_> = (0..3).map(|step| picture(encoder.as_ref(), step)).collect();

    let (first, second, third, ()) = tokio::join!(
        biased;
        encoder.encode(pictures[0].as_ref(), 0, false),
        encoder.encode(pictures[1].as_ref(), 1, false),
        encoder.encode(pictures[2].as_ref(), 2, false),
        async { encoder.close() },
    );
    encoder.close();

    // Closing flushes, so every accepted frame has its answer.
    for outcome in [first, second, third] {
        outcome.unwrap();
    }
    let late = encoder.encode(pictures[0].as_ref(), 3, false).await.unwrap_err();
    assert_eq!(late.code, TrailErrorCode::Cancelled);
    assert_eq!(encoder.make_picture().err().map(|error| error.code), Some(TrailErrorCode::Cancelled));
    assert_eq!(encoder.change_bit_rate(1_000_000).unwrap_err().code, TrailErrorCode::Cancelled);
}

#[tokio::test]
async fn dropping_the_encoder_with_abandoned_frames_is_safe() {
    for round in 0..8 {
        let encoder = encoder();
        let picture = picture(encoder.as_ref(), round);
        let abandoned = tokio::time::timeout(std::time::Duration::ZERO, encoder.encode(picture.as_ref(), 0, false));
        // Either outcome is fine: the frame is submitted and nobody waits for it.
        let _ = abandoned.await;
    }
}

#[test]
fn refuses_a_size_and_a_configuration_no_encoder_takes() {
    let factory = VideoToolboxH264EncoderFactory;
    let configuration = H264EncoderConfiguration::default();

    let empty = factory.make_encoder(0, HEIGHT, &configuration).err().unwrap();
    let silent = H264EncoderConfiguration { average_bit_rate: 0, ..configuration };
    let silent = factory.make_encoder(WIDTH, HEIGHT, &silent).err().unwrap();

    assert_eq!(empty.code, TrailErrorCode::CapabilityUnavailable);
    assert!(!empty.retryable);
    assert_eq!(empty.detail_value("osStatus"), Some("-12902"));
    assert_eq!(silent.code, TrailErrorCode::InvalidArgument);
}

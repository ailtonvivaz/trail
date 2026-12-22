use super::*;
use crate::stream::screen_stream_mapping::is_valid_duration_histogram;

use ScreenStreamChunkKind::{Configuration, Delta, Keyframe};

const PAYLOAD: [u8; 5] = [0x01, 0x64, 0x00, 0x29, 0xAA];

fn sample(kind: ScreenStreamChunkKind, codec: ScreenStreamCodec, format: ScreenStreamFormat) -> EncodedScreenChunk {
    EncodedScreenChunk::new(
        kind,
        codec,
        format,
        ScreenStreamEpoch::new(9).unwrap(),
        42,
        1_234_567,
        ScreenStreamGeometry::new(1_290, 2_796, None).unwrap(),
        PAYLOAD.to_vec(),
    )
    .unwrap()
}

fn keyframe() -> EncodedScreenChunk {
    sample(Keyframe, ScreenStreamCodec::H264, ScreenStreamFormat::Avcc)
}

fn encode(chunk: &EncodedScreenChunk) -> Vec<u8> {
    ScreenStreamBinaryCodec::encode(chunk).unwrap().to_vec()
}

fn decode(bytes: Vec<u8>) -> TrailClientResult<EncodedScreenChunk> {
    ScreenStreamBinaryCodec::decode(bytes.into())
}

#[test]
fn every_v1_chunk_kind_round_trips() {
    for kind in [Configuration, Keyframe, Delta] {
        let chunk = sample(kind, ScreenStreamCodec::H264, ScreenStreamFormat::Avcc);
        let encoded = encode(&chunk);
        assert_eq!(encoded.len(), ScreenStreamBinaryLimits::HEADER_BYTES + chunk.payload.len());
        assert_eq!(decode(encoded).unwrap(), chunk);
    }
}

#[test]
fn flag_two_carries_the_content_rotation_of_the_epoch() {
    for turns in 0..=3 {
        let mut chunk = keyframe();
        chunk.geometry = ScreenStreamGeometry::new(2_796, 1_290, Some(turns)).unwrap();
        let encoded = encode(&chunk);
        assert_eq!(encoded[7], 0x02 | (turns << 2));
        let decoded = decode(encoded).unwrap();
        assert_eq!(decoded, chunk);
        assert_eq!(decoded.geometry.content_rotation, Some(turns));
        // Without the flag the epoch declares nothing.
        assert_eq!(decode(encode(&keyframe())).unwrap().geometry.content_rotation, None);
    }
}

#[test]
fn hevc_chunks_round_trip_and_keep_the_codec_byte() {
    for kind in [Configuration, Keyframe, Delta] {
        let chunk = sample(kind, ScreenStreamCodec::Hevc, ScreenStreamFormat::Avcc);
        let encoded = encode(&chunk);
        assert_eq!(encoded[5], 2);
        assert_eq!(decode(encoded).unwrap(), chunk);
    }
}

#[test]
fn annex_b_is_rejected_on_encode_and_wire_format_two_on_decode() {
    for codec in ScreenStreamCodec::ALL {
        let annex_b = sample(Delta, *codec, ScreenStreamFormat::AnnexB);
        let error = ScreenStreamBinaryCodec::encode(&annex_b).unwrap_err();
        assert_eq!(error.code, TrailClientErrorCode::InvalidArgument);
    }
    let mut wire_format_two = encode(&keyframe());
    wire_format_two[6] = 2;
    assert_eq!(decode(wire_format_two).unwrap_err().code, TrailClientErrorCode::ProtocolMismatch);
}

#[test]
fn the_header_is_44_big_endian_bytes() {
    let chunk = EncodedScreenChunk::new(
        Keyframe,
        ScreenStreamCodec::H264,
        ScreenStreamFormat::Avcc,
        ScreenStreamEpoch::new(0x0102_0304_0506_0708).unwrap(),
        0x1112_1314_1516_1718,
        0x2122_2324_2526_2728,
        ScreenStreamGeometry::new(0x0102_0304, 0x0506_0708, None).unwrap(),
        vec![0xAA, 0xBB, 0xCC],
    )
    .unwrap();

    let encoded = encode(&chunk);

    assert_eq!(encoded[0..8], [0x54, 0x52, 0x53, 0x31, 2, 1, 1, 0]);
    assert_eq!(encoded[8..16], [1, 2, 3, 4, 5, 6, 7, 8]);
    assert_eq!(encoded[16..24], [0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18]);
    assert_eq!(encoded[24..32], [0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28]);
    assert_eq!(encoded[32..36], [1, 2, 3, 4]);
    assert_eq!(encoded[36..40], [5, 6, 7, 8]);
    assert_eq!(encoded[40..44], [0, 0, 0, 3]);
    assert_eq!(encoded[44..], [0xAA, 0xBB, 0xCC]);
}

#[test]
fn malformed_envelopes_are_rejected() {
    type Corruption = (&'static str, fn(&mut Vec<u8>));
    let oversized = |data: &mut Vec<u8>| {
        let length = ScreenStreamBinaryLimits::MAXIMUM_PAYLOAD_BYTES as u32 + 1;
        data[40..44].copy_from_slice(&length.to_be_bytes());
    };
    let corruptions: [Corruption; 16] = [
        ("short header", |data| data.truncate(ScreenStreamBinaryLimits::HEADER_BYTES - 1)),
        ("magic", |data| data[0] = 0),
        ("kind", |data| data[4] = 0xFF),
        ("codec", |data| data[5] = 0xFF),
        ("format", |data| data[6] = 0xFF),
        ("unsupported flags", |data| data[7] = 1),
        ("undefined flag bit", |data| data[7] = 0x10),
        ("turns without the rotation flag", |data| data[7] = 0x04),
        ("zero epoch", |data| data[8..16].fill(0)),
        ("zero sequence", |data| data[16..24].fill(0)),
        ("zero width", |data| data[32..36].fill(0)),
        ("zero height", |data| data[36..40].fill(0)),
        ("empty payload", |data| {
            data[40..44].fill(0);
            data.truncate(ScreenStreamBinaryLimits::HEADER_BYTES);
        }),
        ("oversized payload declaration", oversized),
        ("truncated payload", |data| {
            data.pop();
        }),
        ("trailing bytes", |data| data.push(0)),
    ];
    for (name, corrupt) in corruptions {
        let mut data = encode(&keyframe());
        corrupt(&mut data);
        let error = decode(data).expect_err(name);
        assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch, "{name}");
    }
}

#[test]
fn public_models_reject_zero_identities_invalid_geometry_and_unbounded_payloads() {
    assert!(ScreenStreamEpoch::new(0).is_err());
    assert!(ScreenStreamGeometry::new(0, 1, None).is_err());
    let with = |sequence: u64, payload: Vec<u8>| {
        EncodedScreenChunk::new(
            Delta,
            ScreenStreamCodec::H264,
            ScreenStreamFormat::Avcc,
            ScreenStreamEpoch::new(1).unwrap(),
            sequence,
            0,
            ScreenStreamGeometry::new(1, 1, None).unwrap(),
            payload,
        )
    };
    assert!(with(0, vec![1]).is_err());
    assert!(with(1, Vec::new()).is_err());
    assert!(with(1, vec![0; ScreenStreamBinaryLimits::MAXIMUM_PAYLOAD_BYTES + 1]).is_err());
    let histogram = trail_api::ScreenStreamDurationHistogram {
        sample_count: 0,
        total_nanoseconds: 0,
        maximum_nanoseconds: 0,
        cumulative_bucket_counts: vec![0; 14],
    };
    assert!(!is_valid_duration_histogram(&histogram));
}

//! The screen stream's binary frame: its stable header, every mapping, and each refusal.

use hyper::body::Bytes;
use trail_daemon::wire::{ScreenStreamWireCodec, ScreenStreamWireCodecError};
use trail_runtime::{ScreenDisplay, ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenStreamEpoch};
use trail_stream::{
    EncodedScreenChunk, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamFormat, ScreenStreamLimits,
};

struct ChunkShape {
    kind: ScreenStreamChunkKind,
    format: ScreenStreamFormat,
    epoch: u64,
    sequence: u64,
    captured_at: u64,
    width: i64,
    height: i64,
    payload: Vec<u8>,
    content_rotation: Option<i64>,
}

impl Default for ChunkShape {
    fn default() -> Self {
        Self {
            kind: ScreenStreamChunkKind::Delta,
            format: ScreenStreamFormat::Avcc,
            epoch: 7,
            sequence: 11,
            captured_at: 13,
            width: 320,
            height: 640,
            payload: vec![1, 2, 3],
            content_rotation: None,
        }
    }
}

fn chunk(shape: ChunkShape) -> EncodedScreenChunk {
    let display = shape.content_rotation.map(|turns| {
        let native = if turns % 2 == 1 {
            ScreenPixelSize::new(shape.height, shape.width).unwrap()
        } else {
            ScreenPixelSize::new(shape.width, shape.height).unwrap()
        };
        ScreenDisplay::new(0, 1, None, native, turns).unwrap()
    });
    let geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, shape.width as f64 / 2.0, shape.height as f64 / 2.0).unwrap(),
        Some(ScreenPixelSize::new(shape.width, shape.height).unwrap()),
        2.0,
        None,
        display,
        None,
    )
    .unwrap();
    EncodedScreenChunk::new(
        shape.kind,
        ScreenStreamCodec::H264,
        shape.format,
        ScreenStreamEpoch::new(shape.epoch).unwrap(),
        shape.sequence,
        shape.captured_at,
        geometry,
        Bytes::from(shape.payload),
    )
    .unwrap()
}

fn plain_chunk() -> EncodedScreenChunk {
    chunk(ChunkShape::default())
}

#[test]
fn encodes_the_stable_44_byte_big_endian_header() {
    let encoded = ScreenStreamWireCodec::encode(&chunk(ChunkShape {
        kind: ScreenStreamChunkKind::Keyframe,
        epoch: 0x0102_0304_0506_0708,
        sequence: 0x1112_1314_1516_1718,
        captured_at: 0x2122_2324_2526_2728,
        payload: vec![0xAA, 0xBB, 0xCC],
        ..ChunkShape::default()
    }))
    .unwrap();
    assert_eq!(
        encoded,
        vec![
            0x54, 0x52, 0x53, 0x31, //
            0x02, 0x01, 0x01, 0x00, //
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, //
            0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, //
            0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, //
            0x00, 0x00, 0x01, 0x40, //
            0x00, 0x00, 0x02, 0x80, //
            0x00, 0x00, 0x00, 0x03, //
            0xAA, 0xBB, 0xCC,
        ]
    );
}

#[test]
fn round_trips_every_stable_kind_and_format_mapping() {
    for kind in ScreenStreamChunkKind::ALL {
        for format in ScreenStreamFormat::ALL {
            let source = chunk(ChunkShape { kind, format, ..ChunkShape::default() });
            let decoded = ScreenStreamWireCodec::decode(&ScreenStreamWireCodec::encode(&source).unwrap()).unwrap();
            assert_eq!(decoded.kind, kind);
            assert_eq!(decoded.codec, ScreenStreamCodec::H264);
            assert_eq!(decoded.format, format);
            assert_eq!(decoded.epoch, source.epoch);
            assert_eq!(decoded.sequence, source.sequence);
            assert_eq!(decoded.captured_at_monotonic_nanoseconds, source.captured_at_monotonic_nanoseconds);
            assert_eq!(decoded.geometry.pixel_size, source.geometry.pixel_size);
            assert_eq!(decoded.payload, source.payload);
        }
    }
}

#[test]
fn refuses_a_frame_shorter_than_the_fixed_header() {
    assert_eq!(
        ScreenStreamWireCodec::decode(&[0; 43]),
        Err(ScreenStreamWireCodecError::HeaderTooShort { actual_bytes: 43 })
    );
}

#[test]
fn refuses_an_invalid_magic_and_unsupported_flags() {
    let valid = ScreenStreamWireCodec::encode(&plain_chunk()).unwrap();

    let mut bad_magic = valid.clone();
    bad_magic[0] = 0;
    assert_eq!(ScreenStreamWireCodec::decode(&bad_magic), Err(ScreenStreamWireCodecError::InvalidMagic));

    // 0x01 companion panel, 0x02 plus bits 2-3 content rotation; 0x10 is undefined.
    let mut bad_flags = valid.clone();
    bad_flags[7] = 0x10;
    assert_eq!(ScreenStreamWireCodec::decode(&bad_flags), Err(ScreenStreamWireCodecError::UnsupportedFlags(0x10)));

    // Rotation bits without the rotation flag are not a declaration.
    let mut stray_turns = valid;
    stray_turns[7] = 0x04;
    assert_eq!(ScreenStreamWireCodec::decode(&stray_turns), Err(ScreenStreamWireCodecError::UnsupportedFlags(0x04)));
}

#[test]
fn declares_the_content_rotation_only_when_asked_and_the_geometry_has_a_display() {
    for turns in 0..=3_i64 {
        let rotated = chunk(ChunkShape { content_rotation: Some(turns), ..ChunkShape::default() });
        let declared = ScreenStreamWireCodec::encode_segments(&rotated, false, true).unwrap().materialized();
        assert_eq!(declared[7], 0x02 | ((turns as u8) << 2));
        assert_eq!(ScreenStreamWireCodec::decode_tagged(&declared).unwrap().content_rotation, Some(turns));

        let undeclared = ScreenStreamWireCodec::encode(&rotated).unwrap();
        assert_eq!(undeclared[7], 0x00);
        assert_eq!(ScreenStreamWireCodec::decode_tagged(&undeclared).unwrap().content_rotation, None);
    }
    // A geometry without a display (a panel mid-switch) declares nothing.
    let bare = ScreenStreamWireCodec::encode_segments(&plain_chunk(), false, true).unwrap().materialized();
    assert_eq!(bare[7], 0x00);

    let companion = ScreenStreamWireCodec::encode_segments(
        &chunk(ChunkShape { content_rotation: Some(3), ..ChunkShape::default() }),
        true,
        true,
    )
    .unwrap()
    .materialized();
    let decoded = ScreenStreamWireCodec::decode_tagged(&companion).unwrap();
    assert!(decoded.companion);
    assert_eq!(decoded.content_rotation, Some(3));
}

#[test]
fn refuses_unknown_and_reserved_enum_codes() {
    let cases = [
        (4, 0, ScreenStreamWireCodecError::UnknownChunkKind(0)),
        (4, 0xFF, ScreenStreamWireCodecError::UnknownChunkKind(0xFF)),
        (5, 0, ScreenStreamWireCodecError::UnknownCodec(0)),
        (5, 0xFF, ScreenStreamWireCodecError::UnknownCodec(0xFF)),
        (6, 0, ScreenStreamWireCodecError::UnknownFormat(0)),
        (6, 0xFF, ScreenStreamWireCodecError::UnknownFormat(0xFF)),
    ];
    for (offset, value, expected) in cases {
        let mut frame = ScreenStreamWireCodec::encode(&plain_chunk()).unwrap();
        frame[offset] = value;
        assert_eq!(ScreenStreamWireCodec::decode(&frame), Err(expected), "offset={offset}, value={value}");
    }
}

#[test]
fn refuses_a_zero_epoch_and_sequence_before_building_the_chunk() {
    let valid = ScreenStreamWireCodec::encode(&plain_chunk()).unwrap();

    let mut zero_epoch = valid.clone();
    zero_epoch[8..16].fill(0);
    assert_eq!(ScreenStreamWireCodec::decode(&zero_epoch), Err(ScreenStreamWireCodecError::InvalidEpoch));

    let mut zero_sequence = valid;
    zero_sequence[16..24].fill(0);
    assert_eq!(ScreenStreamWireCodec::decode(&zero_sequence), Err(ScreenStreamWireCodecError::InvalidSequence));
}

#[test]
fn refuses_a_zero_width_and_height_before_building_the_chunk() {
    let valid = ScreenStreamWireCodec::encode(&plain_chunk()).unwrap();

    let mut zero_width = valid.clone();
    zero_width[32..36].fill(0);
    assert_eq!(
        ScreenStreamWireCodec::decode(&zero_width),
        Err(ScreenStreamWireCodecError::InvalidGeometry { width: 0, height: 640 })
    );

    let mut zero_height = valid;
    zero_height[36..40].fill(0);
    assert_eq!(
        ScreenStreamWireCodec::decode(&zero_height),
        Err(ScreenStreamWireCodecError::InvalidGeometry { width: 320, height: 0 })
    );
}

#[test]
fn refuses_empty_oversized_truncated_and_trailing_payloads() {
    let valid = ScreenStreamWireCodec::encode(&plain_chunk()).unwrap();
    let header = &valid[..ScreenStreamWireCodec::HEADER_LENGTH];

    let mut empty = header.to_vec();
    empty[40..44].fill(0);
    assert_eq!(ScreenStreamWireCodec::decode(&empty), Err(ScreenStreamWireCodecError::EmptyPayload));

    let mut oversized = header.to_vec();
    let too_large = (ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES + 1) as u32;
    oversized[40..44].copy_from_slice(&too_large.to_be_bytes());
    assert_eq!(
        ScreenStreamWireCodec::decode(&oversized),
        Err(ScreenStreamWireCodecError::PayloadTooLarge {
            declared_bytes: too_large as usize,
            maximum_bytes: ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES,
        })
    );

    assert_eq!(
        ScreenStreamWireCodec::decode(&valid[..valid.len() - 1]),
        Err(ScreenStreamWireCodecError::LengthMismatch {
            declared_payload_bytes: 3,
            actual_frame_bytes: valid.len() - 1
        })
    );

    let mut trailing = valid;
    trailing.push(4);
    assert_eq!(
        ScreenStreamWireCodec::decode(&trailing),
        Err(ScreenStreamWireCodecError::LengthMismatch {
            declared_payload_bytes: 3,
            actual_frame_bytes: trailing.len()
        })
    );
}

fn derived_chunk(width: f64, height: f64, scale: f64) -> EncodedScreenChunk {
    EncodedScreenChunk::new(
        ScreenStreamChunkKind::Delta,
        ScreenStreamCodec::H264,
        ScreenStreamFormat::Avcc,
        ScreenStreamEpoch::new(1).unwrap(),
        1,
        1,
        ScreenGeometry::new(ScreenRect::new(0.0, 0.0, width, height).unwrap(), None, scale, None, None, None).unwrap(),
        Bytes::from_static(&[1]),
    )
    .unwrap()
}

#[test]
fn derives_missing_pixel_dimensions_and_refuses_values_outside_u32() {
    let decoded =
        ScreenStreamWireCodec::decode(&ScreenStreamWireCodec::encode(&derived_chunk(160.0, 320.0, 2.0)).unwrap())
            .unwrap();
    assert_eq!(decoded.geometry.pixel_size, Some(ScreenPixelSize::new(320, 640).unwrap()));

    let huge_width = f64::from(u32::MAX) + 1.0;
    assert_eq!(
        ScreenStreamWireCodec::encode(&derived_chunk(huge_width, 1.0, 1.0)),
        Err(ScreenStreamWireCodecError::GeometryOutOfRange { width: huge_width, height: 1.0 })
    );
}

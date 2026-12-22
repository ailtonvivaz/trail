use super::*;

fn header(width: usize, height: usize, bytes_per_row: usize, sequence: u32) -> CameraFrameHeader {
    CameraFrameHeader { width, height, bytes_per_row, sequence }
}

#[test]
fn frames_retain_sequence_across_writers_and_never_shrink() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("camera.frame");

    let first = CameraFrameArena::new(&path);
    assert_eq!(first.publish(1, 1, &[1, 2, 3, 255]).unwrap(), 1);
    assert_eq!(first.current_header().unwrap(), Some(header(1, 1, 4, 1)));

    let second = CameraFrameArena::new(&path);
    assert_eq!(second.reserve(4, 3).unwrap(), 1);
    let grown = std::fs::metadata(&path).unwrap().len();
    assert_eq!(grown, (CameraFrameArena::HEADER_BYTE_COUNT + 4 * 3 * 4) as u64);
    assert_eq!(second.current_header().unwrap(), Some(header(1, 1, 4, 1)));

    assert_eq!(second.publish(1, 1, &[4, 5, 6, 255]).unwrap(), 2);
    assert_eq!(std::fs::metadata(&path).unwrap().len(), grown);

    let bytes = std::fs::read(&path).unwrap();
    assert_eq!(CameraFrameArena::decode_header(&bytes), Some(header(1, 1, 4, 2)));
    assert_eq!(bytes[32..36], [4, 5, 6, 255]);
    assert_eq!(
        second.current_frame().unwrap(),
        Some(CameraArenaFrame { header: header(1, 1, 4, 2), bgra: vec![4, 5, 6, 255] })
    );
}

#[test]
fn sequence_wraps_past_zero() {
    assert_eq!(next_sequence(u32::MAX), 1);
}

#[test]
fn invalid_payload_does_not_change_an_existing_frame() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("camera.frame");
    let arena = CameraFrameArena::new(&path);
    arena.publish(1, 1, &[1, 2, 3, 255]).unwrap();
    let before = std::fs::read(&path).unwrap();

    assert_eq!(arena.publish(2, 2, &[1, 2, 3]), Err(CameraArenaError::InvalidPayload { expected: 16, actual: 3 }));
    assert_eq!(std::fs::read(&path).unwrap(), before);
}

#[test]
fn an_absent_frame_is_none_without_creating_the_file() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("camera.frame");
    assert_eq!(CameraFrameArena::new(&path).current_frame().unwrap(), None);
    assert!(!path.exists());
}

#[test]
fn a_forged_row_stride_is_rejected() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("camera.frame");
    let arena = CameraFrameArena::new(&path);
    arena.publish(1, 1, &[1, 2, 3, 255]).unwrap();

    let mut bytes = std::fs::read(&path).unwrap();
    bytes[16..20].copy_from_slice(&u32::MAX.to_le_bytes());
    std::fs::write(&path, bytes).unwrap();

    assert_eq!(arena.current_frame().unwrap(), None);
}

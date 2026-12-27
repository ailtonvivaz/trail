use crate::support;

use support::avcc;
use trail_runtime::ScreenPixelSize;
use trail_screen_recording::EncodedVideoFormat;
use trail_stream::ScreenStreamCodec;

fn size(width: i64, height: i64) -> ScreenPixelSize {
    ScreenPixelSize::new(width, height).unwrap()
}

#[test]
fn the_visible_size_never_exceeds_the_coded_one() {
    let read = |visible| EncodedVideoFormat::read(ScreenStreamCodec::H264, &avcc(160, 96), visible).unwrap();

    let cropped = read(Some(size(144, 90)));
    assert_eq!((cropped.coded_size, cropped.visible_size), (size(160, 96), size(144, 90)));
    assert_eq!(cropped.nal_unit_header_length, 4);
    for visible in [Some(size(160, 96)), None, Some(size(400, 400))] {
        assert_eq!(read(visible).visible_size, size(160, 96));
    }
}

#[test]
fn the_coded_size_follows_the_parameter_set_cropping() {
    let format = EncodedVideoFormat::read(ScreenStreamCodec::H264, &avcc(1080, 2400), None).unwrap();
    assert_eq!(format.coded_size, size(1080, 2400));
    let format = EncodedVideoFormat::read(ScreenStreamCodec::H264, &avcc(160, 90), None).unwrap();
    assert_eq!(format.coded_size, size(160, 90));
}

#[test]
fn accepts_only_bounded_nal_units() {
    let check = EncodedVideoFormat::contains_only_bounded_nal_units;
    assert!(check(&[0, 0, 0, 2, 0x65, 0x88], 4));
    assert!(check(&[0, 0, 0, 2, 0x65, 0x88, 0, 0, 0, 1, 0x06], 4));
    assert!(check(&[0, 2, 0x65, 0x88], 2));
    assert!(!check(&[], 4));
    assert!(!check(&[0, 0, 0, 5, 0x65, 0x88], 4));
    assert!(!check(&[0, 0, 0, 0], 4));
    assert!(!check(&[0, 0, 0, 2, 0x65, 0x88, 0, 0, 0, 0], 4));
    assert!(!check(&[0, 0, 0, 1, 0x65, 0, 0], 4));
    assert!(!check(&[0, 0, 0, 2, 0x65, 0x88], 3));
}

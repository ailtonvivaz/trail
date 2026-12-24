use trail_ios_device_contracts::IosDevicePixelSize;

use crate::hevc_configuration::IosDeviceHevcConfiguration;
#[cfg(target_os = "macos")]
use crate::native::hevc_test_encoder::encoded_parameter_sets;

#[cfg(target_os = "macos")]
#[test]
fn core_media_builds_the_hvcc_and_the_visible_size_from_the_encoders_parameter_sets() {
    let sets = encoded_parameter_sets(650, 362).expect("no HEVC encoder available");
    let configuration = IosDeviceHevcConfiguration::new(&sets.vps, &sets.sps, &sets.pps, None).unwrap();
    // HEVCDecoderConfigurationRecord: configurationVersion 1, 23 fixed bytes before the arrays.
    assert_eq!(configuration.hvc_c.first(), Some(&1));
    assert!(configuration.hvc_c.len() > 23);
    // The visible picture, not the padded coded one (656x368).
    assert_eq!(configuration.visible_pixels, IosDevicePixelSize { width: 650, height: 362 });
}

#[cfg(target_os = "macos")]
#[test]
fn the_size_the_sender_computed_from_the_conformance_window_wins_over_core_medias() {
    let sets = encoded_parameter_sets(650, 362).expect("no HEVC encoder available");
    let sender = IosDevicePixelSize { width: 1206, height: 2622 };
    let configuration = IosDeviceHevcConfiguration::new(&sets.vps, &sets.sps, &sets.pps, Some(sender)).unwrap();
    assert_eq!(configuration.visible_pixels, sender);
}

#[test]
fn parameter_sets_core_media_cannot_read_are_refused() {
    assert!(IosDeviceHevcConfiguration::new(&[1, 2], &[3, 4], &[5, 6], None).is_err());
    assert!(IosDeviceHevcConfiguration::new(&[], &[3], &[5], None).is_err());
}

#[cfg(not(target_os = "macos"))]
#[test]
fn the_hvcc_and_the_visible_size_come_from_the_parameter_sets() {
    let vps = b"\x40\x01\x0c\x01\xff\xff\x01\x60\x00\x00\x03\x00\x90\x00\x00\x03\x00\x00\x03\x00\x3f\x95\x98\x09";
    let sps = b"\x42\x01\x01\x01\x60\x00\x00\x03\x00\x90\x00\x00\x03\x00\x00\x03\x00\x3f\xa0\x05\x22\x01\x71\xc9\x26\x59\x59\xa4\x93\x2b\xc0\x5a\x02\x00\x00\x03\x00\x02\x00\x00\x03\x00\x32\x10";
    let pps = b"\x44\x01\xc1\x72\xb4\x62\x40";
    let configuration = IosDeviceHevcConfiguration::new(vps, sps, pps, None).unwrap();
    let mut record =
        b"\x01\x01\x60\x00\x00\x00\x90\x00\x00\x00\x00\x00\x3f\xf0\x00\xfc\xfd\xf8\xf8\x00\x00\x0f\x03".to_vec();
    for (kind, set) in [(0xa0, &vps[..]), (0xa1, sps), (0xa2, pps)] {
        record.extend_from_slice(&[kind, 0, 1, 0, set.len() as u8]);
        record.extend_from_slice(set);
    }
    assert_eq!(configuration.hvc_c, record);
    // The visible picture, not the padded coded one (656x368).
    assert_eq!(configuration.visible_pixels, IosDevicePixelSize { width: 650, height: 362 });
    let sender = IosDevicePixelSize { width: 1206, height: 2622 };
    let told = IosDeviceHevcConfiguration::new(vps, sps, pps, Some(sender)).unwrap();
    assert_eq!(told.visible_pixels, sender);
}

use trail_ios_device_contracts::IosDevicePixelSize;

use crate::hevc_configuration::IosDeviceHevcConfiguration;
use crate::native::hevc_test_encoder::encoded_parameter_sets;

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

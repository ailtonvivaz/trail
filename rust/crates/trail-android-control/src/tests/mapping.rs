use std::time::SystemTime;

use crate::*;

#[test]
fn every_posture_survives_the_round_trip_through_the_emulators_enum() {
    for posture in AndroidEmulatorPosture::ALL {
        let number = AndroidEmulatorConnection::posture_value(posture) as i32;
        assert_eq!(AndroidEmulatorConnection::posture_from_number(number), Some(posture));
    }
}

#[test]
fn unknown_max_and_out_of_range_posture_numbers_read_as_no_posture() {
    let read = AndroidEmulatorConnection::posture_from_number;
    assert_eq!((read(0), read(6), read(42)), (None, None, None));
    assert_eq!(read(1), Some(AndroidEmulatorPosture::Closed));
    assert_eq!(read(2), Some(AndroidEmulatorPosture::HalfOpened));
    assert_eq!(read(3), Some(AndroidEmulatorPosture::Opened));
}

#[test]
fn rotation_needs_three_components_and_keeps_them_as_read() {
    let rotation = AndroidEmulatorConnection::rotation_from(&[-0.0, 0.0, -90.0], "A").unwrap();
    assert_eq!(rotation, AndroidEmulatorRotation { x: 0.0, y: 0.0, z: -90.0 });
    let error = AndroidEmulatorConnection::rotation_from(&[0.0, 0.0], "A").unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("rotation_value_incomplete"));
}

#[test]
fn an_image_without_a_described_format_reads_as_an_empty_portrait_frame_of_the_wire_default() {
    let frame = AndroidEmulatorConnection::frame(Default::default(), SystemTime::UNIX_EPOCH);
    assert_eq!(frame.format, AndroidEmulatorScreenPixelFormat::Png);
    assert_eq!(frame.rotation, AndroidEmulatorScreenRotation::Portrait);
    assert!(frame.is_empty());
}

#[test]
fn a_requested_size_is_never_negative() {
    let format = AndroidEmulatorConnection::image_format(AndroidEmulatorScreenPixelFormat::Png, -1, i64::MAX, 2);
    assert_eq!((format.width, format.height, format.display), (0, u32::MAX, 2));
}

#[test]
fn threadtime_lines_parse_and_banners_keep_their_text() {
    let entry =
        AndroidEmulatorLogcatEntry::from_threadtime_line("07-21 09:30:00.123  1234  1250 W ActivityManager : slow: 2s");
    assert_eq!(entry.timestamp.as_deref(), Some("07-21 09:30:00.123"));
    assert_eq!((entry.process_id, entry.thread_id), (Some(1234), Some(1250)));
    assert_eq!(entry.level, AndroidEmulatorLogcatLevel::Warning);
    assert_eq!((entry.tag.as_str(), entry.message.as_str()), ("ActivityManager", "slow: 2s"));

    let banner = AndroidEmulatorLogcatEntry::from_threadtime_line("--------- beginning of main");
    assert_eq!(banner.level, AndroidEmulatorLogcatLevel::Unknown);
    assert_eq!(banner.message, "--------- beginning of main");
    assert_eq!(banner.timestamp, None);
}

#[test]
fn the_touch_panel_is_the_configured_lcd() {
    let ini = "hw.lcd.density = 390\nhw.lcd.width = 2076\nhw.lcd.height = 2152\n";
    assert_eq!(AndroidEmulatorTouchPanel::parse(ini), AndroidEmulatorTouchPanel::new(2_076, 2_152));
    assert_eq!(
        AndroidEmulatorTouchPanel::parse("hw.lcd.width=1080\nhw.lcd.height=2400"),
        AndroidEmulatorTouchPanel::new(1_080, 2_400)
    );
    assert_eq!(AndroidEmulatorTouchPanel::parse("hw.lcd.width = 1080\n"), None);
    assert_eq!(AndroidEmulatorTouchPanel::new(0, 10), None);
}

#[test]
fn the_audio_output_setting_reads_yes_no_and_nothing() {
    let parse = AndroidEmulatorAudioOutput::parse;
    assert_eq!(parse("hw.audioInput=no\nhw.audioOutput=no\n"), Some(false));
    assert_eq!(parse("hw.audioOutput = true\n"), Some(true));
    assert_eq!(parse("hw.audioOutput=yes"), Some(true));
    assert_eq!(parse("hw.lcd.width=1080\n"), None);
}

#[test]
fn the_running_configuration_wins_over_the_avds_own() {
    let avd = tempfile::tempdir().unwrap();
    assert_eq!(AndroidEmulatorHardwareKeyboard::is_on(avd.path()), None);
    std::fs::write(avd.path().join("config.ini"), "hw.audioOutput=no\nhw.keyboard=yes\n").unwrap();
    assert_eq!(AndroidEmulatorAudioOutput::is_on(avd.path()), Some(false));
    assert_eq!(AndroidEmulatorHardwareKeyboard::is_on(avd.path()), Some(true));
    std::fs::write(avd.path().join("hardware-qemu.ini"), "hw.audioOutput = true\nhw.keyboard = false\n").unwrap();
    assert_eq!(AndroidEmulatorAudioOutput::is_on(avd.path()), Some(true));
    assert_eq!(AndroidEmulatorHardwareKeyboard::is_on(avd.path()), Some(false));
}

#[test]
fn a_frame_file_is_read_as_the_emulator_last_wrote_it() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("Application Support.frame");
    let buffer = AndroidEmulatorFrameFile::create(&path, 4).unwrap();
    if cfg!(windows) {
        assert!(buffer.handle().starts_with("file:///") && buffer.handle().ends_with("/Application%20Support.frame"));
    } else {
        assert_eq!(buffer.handle(), format!("file://{}", path.display()));
    }
    let mut pixels = Vec::new();
    for written in [[1u8, 2, 3, 4], [5, 6, 7, 8]] {
        std::fs::write(&path, written).unwrap();
        buffer.read(4, &mut pixels).unwrap();
        assert_eq!(pixels, written);
    }
    // The Emulator may put a file of its own in place of the one it was handed.
    std::fs::remove_file(&path).unwrap();
    buffer.read(4, &mut pixels).unwrap();
    std::fs::write(&path, [9, 9, 9, 9]).unwrap();
    buffer.read(4, &mut pixels).unwrap();
    assert_eq!(pixels, [9, 9, 9, 9]);
    assert!(buffer.read(5, &mut pixels).is_err());
    assert!(buffer.remove());
    assert!(!path.exists());
    assert!(buffer.read(4, &mut pixels).is_err());
}

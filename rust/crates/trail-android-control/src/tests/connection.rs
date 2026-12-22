use std::sync::Arc;
use std::sync::atomic::Ordering;

use bytes::Bytes;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{Buffering, TrailErrorCode};

use super::fake_emulator::{FakeEmulator, TOKEN, endpoint};
use crate::proto;
use crate::*;

fn image(width: u32, height: u32, bytes: usize, sequence: u32) -> proto::Image {
    proto::Image {
        format: Some(proto::ImageFormat {
            format: proto::image_format::ImgFormat::Rgba8888.into(),
            rotation: Some(proto::Rotation {
                rotation: proto::rotation::SkinRotation::Landscape.into(),
                ..Default::default()
            }),
            width,
            height,
            ..Default::default()
        }),
        image: Bytes::from(vec![9; bytes]),
        seq: sequence,
        timestamp_us: 42,
        ..Default::default()
    }
}

#[tokio::test]
async fn an_emulator_trail_did_not_start_has_no_token_and_no_control() {
    let error = AndroidEmulatorConnection::new(&endpoint(8554, None)).err().unwrap();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("reason"), Some("emulator_control_token_unavailable"));
}

#[tokio::test]
async fn every_call_shares_one_authorized_connection() {
    let emulator = FakeEmulator::start().await;
    emulator.script.images.lock().unwrap().push(image(1080, 2400, 1080 * 2400 * 4, 3));
    let connection = AndroidEmulatorConnection::new(&emulator.endpoint()).unwrap();

    let mut frames =
        connection.screen_frames(AndroidEmulatorScreenPixelFormat::Rgb888, 720, 1600, 0, None, Buffering::Newest(1));
    let frame = frames.next().await.unwrap().unwrap();
    // A raw frame is past gRPC's default message size.
    assert_eq!((frame.pixels.len(), frame.sequence, frame.produced_at_microseconds), (10_368_000, 3, 42));
    assert_eq!(frame.rotation, AndroidEmulatorScreenRotation::Landscape);
    let shot = connection.screenshot(AndroidEmulatorScreenPixelFormat::Png, 0, 0, 0).await.unwrap();
    assert!(!shot.is_empty());
    assert_eq!(connection.environment().await.unwrap()["scene"], "room");
    assert_eq!(connection.gps_fix().await.unwrap(), (1.5, -2.5));
    assert_eq!(connection.host_cameras().await.unwrap()[0].name, "Example Camera");
    let status = connection.status().await.unwrap();
    assert_eq!(
        (status.version.as_str(), status.uptime_milliseconds, status.booted, status.heartbeat),
        ("37.2", 1_000, true, 7)
    );
    assert_eq!(emulator.script.connections.load(Ordering::SeqCst), 1);
    connection.close().await;
}

#[tokio::test]
async fn requests_carry_the_fields_the_emulator_reads_in_order() {
    let emulator = FakeEmulator::start().await;
    let connection = AndroidEmulatorConnection::new(&emulator.endpoint()).unwrap();
    let down = AndroidEmulatorTouch { x: 10, y: 20, identifier: 1, pressure: 100 };
    connection.send_touch(&[down], 0).await.unwrap();
    connection.send_touch(&[AndroidEmulatorTouch { pressure: 0, ..down }], 0).await.unwrap();
    connection.send_key(AndroidEmulatorKey::Press("GoHome".into())).await.unwrap();
    connection.send_key(AndroidEmulatorKey::Down("Power".into())).await.unwrap();
    connection.send_key(AndroidEmulatorKey::Up("Power".into())).await.unwrap();
    connection.send_key(AndroidEmulatorKey::Text("Ada".into())).await.unwrap();
    connection.set_gps_fix(3.0, 4.0).await.unwrap();
    connection.send_fingerprint(1, true).await.unwrap();
    connection.set_sensor(AndroidEmulatorSensor::Light, vec![5.0]).await.unwrap();
    connection.set_hinge_angle(90.0).await.unwrap();
    connection.set_rotation(AndroidEmulatorRotation { x: 0.0, y: 0.0, z: 90.0 }).await.unwrap();
    connection.set_posture(AndroidEmulatorPosture::Tent).await.unwrap();
    connection.set_environment(Default::default()).await.unwrap();

    let touch = |pressure| {
        let touch = proto::Touch { x: 10, y: 20, identifier: 1, pressure, ..Default::default() };
        format!("sendTouch {:?}", proto::TouchEvent { touches: vec![touch], display: 0 })
    };
    let key = |event_type: proto::keyboard_event::KeyEventType, key: &str, text: &str| {
        let event = proto::KeyboardEvent {
            event_type: event_type.into(),
            key: key.into(),
            text: text.into(),
            ..Default::default()
        };
        format!("sendKey {event:?}")
    };
    let model = |target: proto::physical_model_value::PhysicalType, data| {
        let value = proto::PhysicalModelValue {
            target: target.into(),
            value: Some(proto::ParameterValue { data }),
            interpolation: proto::physical_model_value::Interpolation::Step.into(),
            ..Default::default()
        };
        format!("setPhysicalModel {value:?}")
    };
    use proto::keyboard_event::KeyEventType;
    use proto::physical_model_value::PhysicalType;
    let gps = proto::GpsState { passive_update: true, latitude: 3.0, longitude: 4.0, ..Default::default() };
    let light = proto::SensorValue {
        target: proto::sensor_value::SensorType::Light.into(),
        value: Some(proto::ParameterValue { data: vec![5.0] }),
        ..Default::default()
    };
    assert_eq!(
        emulator.calls(),
        [
            touch(100),
            touch(0),
            key(KeyEventType::Keypress, "GoHome", ""),
            key(KeyEventType::Keydown, "Power", ""),
            key(KeyEventType::Keyup, "Power", ""),
            key(KeyEventType::Keydown, "", "Ada"),
            format!("setGps {gps:?}"),
            format!("sendFingerprint {:?}", proto::Fingerprint { is_touching: true, touch_id: 1 }),
            format!("setSensor {light:?}"),
            model(PhysicalType::HingeAngle0, vec![90.0]),
            model(PhysicalType::Rotation, vec![0.0, 0.0, 90.0]),
            format!("setPosture {:?}", proto::Posture { value: proto::posture::PostureValue::PostureTent.into() }),
            format!("setEnvironment {:?}", proto::Environment::default()),
        ]
    );
}

#[tokio::test]
async fn model_and_sensor_values_are_read_and_a_refusal_names_the_status() {
    let emulator = FakeEmulator::start().await;
    let connection = AndroidEmulatorConnection::new(&emulator.endpoint()).unwrap();
    *emulator.script.values.lock().unwrap() = vec![2.0, 0.0, 9.8];
    assert_eq!(connection.hinge_angle().await.unwrap(), 2.0);
    assert_eq!(connection.posture().await.unwrap(), Some(AndroidEmulatorPosture::HalfOpened));
    assert_eq!(connection.rotation().await.unwrap().x, 2.0);
    let sensor = AndroidEmulatorSensor::Acceleration;
    assert_eq!(connection.sensor_values(sensor).await.unwrap(), [2.0, 0.0, 9.8]);

    emulator.script.values.lock().unwrap().clear();
    assert_eq!(connection.posture().await.unwrap(), None);
    let missing = connection.hinge_angle().await.unwrap_err();
    assert_eq!((missing.code, missing.retryable), (TrailErrorCode::ProtocolMismatch, true));
    assert_eq!(missing.detail_value("reason"), Some("hinge_value_missing"));

    *emulator.script.value_status.lock().unwrap() = -2;
    let disabled = connection.sensor_values(sensor).await.unwrap_err();
    assert_eq!(disabled.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(disabled.detail_value("status"), Some("disabled"));
    *emulator.script.value_status.lock().unwrap() = 5;
    let unknown = connection.hinge_angle().await.unwrap_err();
    assert_eq!(unknown.detail_value("status"), Some("UNRECOGNIZED(5)"));
    assert_eq!(unknown.detail_value("operation"), Some("getPhysicalModel.hinge"));
}

#[tokio::test]
async fn streams_deliver_what_the_emulator_sends_and_report_how_they_failed() {
    let emulator = FakeEmulator::start().await;
    let posture = proto::Posture { value: 1 };
    *emulator.script.notifications.lock().unwrap() = vec![
        proto::Notification { r#type: None },
        proto::Notification { r#type: Some(proto::notification::Type::Posture(posture)) },
    ];
    *emulator.script.log_lines.lock().unwrap() = vec!["\n".into(), "07-21 09:30:00.123 1 2 I Tag: hi\n".into()];
    *emulator.script.audio.lock().unwrap() = vec![
        proto::AudioPacket::default(),
        proto::AudioPacket { audio: Bytes::from_static(&[1, 2]), timestamp: 5, ..Default::default() },
    ];
    *emulator.script.end_streams_with.lock().unwrap() = Some(tonic::Code::Internal);
    let connection = AndroidEmulatorConnection::new(&emulator.endpoint()).unwrap();

    let mut postures = connection.posture_changes();
    assert_eq!(postures.next().await, Ok(Some(Some(AndroidEmulatorPosture::Closed))));
    let error = postures.next().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(error.detail_value("operation"), Some("streamNotification"));
    assert_eq!(error.detail_value("rpcCode"), Some("internalError"));
    assert_eq!(error.detail_value("rpcMessage"), Some("gone"));
    assert_eq!(postures.next().await, Ok(None));

    let mut lines = connection.logcat();
    assert_eq!(lines.next().await.unwrap().unwrap().message, "hi");
    let mut audio = connection.audio_packets();
    let packet = audio.next().await.unwrap().unwrap();
    assert_eq!((packet.pcm.as_ref(), packet.timestamp_microseconds), (&[1u8, 2][..], 5));
}

#[tokio::test]
async fn an_emulator_without_audio_output_fails_at_once() {
    let avd = tempfile::tempdir().unwrap();
    std::fs::write(avd.path().join("config.ini"), "hw.audioOutput=no\n").unwrap();
    let mut silent = endpoint(1, Some(TOKEN));
    silent.avd_directory = Some(avd.path().to_path_buf());
    let connection = AndroidEmulatorConnection::new(&silent).unwrap();
    let mut audio = connection.audio_packets();
    let error = audio.next().await.unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("emulator_audio_output_off"));
    assert_eq!(audio.next().await, Ok(None));
}

#[tokio::test]
async fn a_unary_call_that_outlives_its_deadline_times_out() {
    let emulator = FakeEmulator::start().await;
    emulator.script.hang_gps.store(true, Ordering::SeqCst);
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let connection = Arc::new(
        AndroidEmulatorConnection::with_timeout(&emulator.endpoint(), Some(DEFAULT_CALL_TIMEOUT), clock.clone())
            .unwrap(),
    );
    let caller = connection.clone();
    let call = tokio::spawn(async move { caller.gps_fix().await });
    clock.advance_to_sleep_until(5_000_000_000).await;
    let error = call.await.unwrap().unwrap_err();
    assert_eq!((error.code, error.retryable), (TrailErrorCode::Timeout, true));
    assert_eq!(error.detail_value("rpcCode"), Some("deadlineExceeded"));
}

/// Port 1 on loopback refuses at once.
fn unreachable() -> AndroidEmulatorControlEndpoint {
    endpoint(1, Some("t"))
}

#[tokio::test]
async fn close_ends_open_streams_and_calls_after_it_fail_as_closed() {
    let emulator = FakeEmulator::start().await;
    let connection = AndroidEmulatorConnection::new(&emulator.endpoint()).unwrap();
    let rgb = AndroidEmulatorScreenPixelFormat::Rgb888;
    let mut frames = connection.screen_frames(rgb, 0, 0, 0, Some("file:///Users/dev/frame"), Buffering::Newest(1));
    let mut postures = connection.posture_changes();
    connection.status().await.unwrap();
    connection.close().await;
    assert_eq!(frames.next().await, Ok(None));
    assert_eq!(postures.next().await, Ok(None));

    let error = connection.hinge_angle().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::RunnerUnavailable);
    assert_eq!(error.message, "The Android Emulator connection is closed.");
    let mut refused = connection.screen_frames(rgb, 0, 0, 0, None, Buffering::Newest(1));
    assert_eq!(refused.next().await.unwrap_err().code, TrailErrorCode::RunnerUnavailable);
    connection.close().await;
}

#[tokio::test]
async fn a_unary_call_to_an_emulator_that_is_not_there_fails_as_transport() {
    let connection = AndroidEmulatorConnection::new(&unreachable()).unwrap();
    let error = connection.gps_fix().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(error.detail_value("rpcCode"), Some("unavailable"));
    connection.close().await;
}

#[tokio::test]
async fn a_scoped_connection_returns_the_bodys_failure() {
    let result =
        AndroidEmulatorConnection::with_connection(&unreachable(), Some(DEFAULT_CALL_TIMEOUT), async |connection| {
            connection.gps_fix().await.map(|_| ())
        })
        .await;
    assert_eq!(result.unwrap_err().code, TrailErrorCode::HostTransportUnavailable);
}

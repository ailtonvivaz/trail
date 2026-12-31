#![cfg(any(target_os = "macos", target_os = "linux", windows))]

use trail_device::{DeviceLockState, DeviceTransport};
use trail_ios_device_contracts::{
    IosDeviceGenerationEvent, IosDeviceGenerationFailure, IosDeviceGenerationJson as Json,
};

#[test]
fn an_opened_generation_decodes_its_transport_port_services_and_lock() {
    let json = br#"{"ok":true,"info":{"transport":"network","rsdPort":58783,"services":["com.apple.mobile.notification_proxy.shim.remote"],"lock":"locked"},"error":null}"#;
    let info = Json::decode_open(json).unwrap();
    assert_eq!(info.transport, DeviceTransport::Network);
    assert_eq!(info.rsd_port, 58783);
    assert_eq!(info.services, ["com.apple.mobile.notification_proxy.shim.remote"]);
    assert_eq!(info.lock_state, Some(DeviceLockState::Locked));
}

#[test]
fn failure_kinds_map_to_their_cases_and_an_unknown_lock_is_none() {
    type Failure = IosDeviceGenerationFailure;
    let cases = [
        ("untrusted", Failure::Untrusted("m".into())),
        ("locked", Failure::Locked("m".into())),
        ("not_found", Failure::NotFound("m".into())),
        ("unavailable", Failure::Unavailable("m".into())),
        ("weird", Failure::Other("m".into())),
    ];
    for (kind, expected) in cases {
        let json = format!(r#"{{"ok":false,"info":null,"error":{{"kind":"{kind}","message":"m"}}}}"#);
        assert_eq!(Json::decode_open(json.as_bytes()), Err(expected));
    }
    let unknown = br#"{"ok":true,"info":{"transport":"usb","rsdPort":1,"services":[],"lock":"unknown"},"error":null}"#;
    assert_eq!(Json::decode_open(unknown).unwrap().lock_state, None);
    assert!(Json::decode_open(b"{").is_err());
}

#[test]
fn ping_replies_lock_codes_and_event_codes() {
    assert_eq!(Json::decode_ping(br#"{"ok":true,"elapsedMs":3,"error":null}"#), Ok(3));
    assert_eq!(
        Json::decode_ping(br#"{"ok":false,"elapsedMs":null,"error":{"kind":"unavailable","message":"gone"}}"#),
        Err(IosDeviceGenerationFailure::Unavailable("gone".into()))
    );
    assert_eq!(Json::lock_state(0), None);
    assert_eq!(Json::lock_state(1), Some(DeviceLockState::Unlocked));
    assert_eq!(Json::lock_state(2), Some(DeviceLockState::Locked));
    assert_eq!(Json::event(1, None), Some(IosDeviceGenerationEvent::LockChanged));
    assert_eq!(Json::event(2, None), Some(IosDeviceGenerationEvent::TunnelLost));
    assert_eq!(
        Json::event(3, Some("lock read failed")),
        Some(IosDeviceGenerationEvent::Issue("lock read failed".into()))
    );
    assert_eq!(Json::event(9, None), None);
}

#[test]
fn a_touch_ack_reports_only_the_time_since_the_report_was_sent() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/138
    use std::time::Duration;
    use trail_ios_device_contracts::IosDeviceInputFailure;

    let sent = br#"{"ok":true,"elapsedSinceSendNs":80000000,"error":null}"#;
    assert_eq!(Json::decode_touch_ack(sent), Ok(Duration::from_millis(80)));
    assert_eq!(Json::decode_touch_ack(br#"{"ok":true,"error":null}"#), Ok(Duration::ZERO));
    let lost = br#"{"ok":false,"error":{"kind":"timeout","message":"gone","tunnel":"lost"}}"#;
    assert_eq!(Json::decode_touch_ack(lost), Err(IosDeviceInputFailure::TunnelLost("gone".into())));
}

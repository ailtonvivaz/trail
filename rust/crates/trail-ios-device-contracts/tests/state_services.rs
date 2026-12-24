#![cfg(any(target_os = "macos", target_os = "linux"))]

use trail_device::DeviceRestoreKey;
use trail_ios_device_contracts::{
    IosDeviceClipboardSnapshot, IosDeviceConfigurationSetting as Setting, IosDeviceGraphicsSample,
    IosDeviceRestoreKey, IosDeviceServiceFailure, IosDeviceServicesJson as Json, IosDeviceSysmonSample,
};

#[test]
fn a_clipboard_reply_decodes_with_a_promised_text_and_nulls() {
    let json = r#"
        {"ok":true,"error":null,"pasteboard":{"changeCount":42,"itemCount":2,
         "types":["public.utf8-plain-text","public.png"],"text":"héllo","textPromised":false,
         "promisedCount":1,"errorCount":0}}
    "#;
    let snapshot = Json::decode_clipboard(json.as_bytes()).unwrap();
    assert_eq!(snapshot.text.as_deref(), Some("héllo"));
    assert_eq!(snapshot.change_count, Some(42));
    assert_eq!(snapshot.promised_count, 1);
    // A PNG beside the text: replacing the text would lose it.
    assert!(snapshot.has_content_text_cannot_restore());

    let promised = br#"{"ok":true,"error":null,"pasteboard":{"changeCount":null,"itemCount":1,"types":["public.text"],"text":null,"textPromised":true,"promisedCount":1,"errorCount":0}}"#;
    let decoded = Json::decode_clipboard(promised).unwrap();
    assert_eq!(decoded.text, None);
    assert!(decoded.text_promised);
    assert_eq!(decoded.change_count, None);
}

#[test]
fn plain_text_alone_is_something_trail_can_put_back() {
    let snapshot = IosDeviceClipboardSnapshot {
        item_count: 1,
        types: vec!["public.utf8-plain-text".into(), "public.text".into()],
        text: Some("x".into()),
        ..Default::default()
    };
    assert!(!snapshot.has_content_text_cannot_restore());
}

#[test]
fn a_configuration_reply_keeps_each_wire_value_and_the_reason_of_an_unreadable_setting() {
    let json = br#"
        {"ok":true,"error":null,
         "settings":{"appearance":"dark","textSize":"medium","reduceMotion":true,
                     "colorFilter":{"filterType":"Protanopia","enabled":true,"intensity":0.5},"somethingNew":1},
         "unreadable":{"reduceTransparency":{"kind":"refused","message":"not allowed"}}}
    "#;
    let snapshot = Json::decode_configuration(json).unwrap();
    assert_eq!(snapshot.values[&Setting::Appearance], "\"dark\"");
    assert_eq!(snapshot.values[&Setting::TextSize], "\"medium\"");
    assert_eq!(snapshot.values[&Setting::ReduceMotion], "true");
    assert_eq!(
        snapshot.values[&Setting::ColorFilter],
        r#"{"enabled":true,"filterType":"Protanopia","intensity":0.5}"#
    );
    assert_eq!(snapshot.values.len(), 4); // the setting this version does not know is dropped
    assert_eq!(snapshot.unreadable[&Setting::ReduceTransparency], "not allowed");
}

#[test]
fn a_failed_reply_fails_with_its_kind() {
    let json = br#"{"ok":false,"error":{"kind":"unsupported","message":"no hub"}}"#;
    assert_eq!(Json::decode_configuration(json), Err(IosDeviceServiceFailure::Unsupported("no hub".into())));
}

#[test]
fn channel_samples_decode() {
    let sysmon = br#"{"kind":"sysmon","timestampMicros":7,"system":{"cpuTotalLoad":41.5,"enabledCpus":6},"process":{"pid":412,"name":"Example","cpuUsage":12.5,"physFootprintBytes":52428800,"residentBytes":null,"virtualBytes":null,"threadCount":24,"diskReadBytes":null,"diskWrittenBytes":null}}"#;
    let sample = IosDeviceSysmonSample::decode(sysmon).unwrap();
    assert_eq!(sample.system.cpu_total_load, Some(41.5));
    let process = sample.process.unwrap();
    assert_eq!(process.pid, 412);
    assert_eq!(process.phys_footprint_bytes, Some(52_428_800));
    assert_eq!(process.resident_bytes, None);

    let system_only = br#"{"kind":"sysmon","timestampMicros":8,"system":{"cpuTotalLoad":null,"enabledCpus":null},"process":null}"#;
    assert_eq!(IosDeviceSysmonSample::decode(system_only).unwrap().process, None);

    let graphics = br#"{"kind":"graphics","timestampMicros":9,"fps":59.5,"gpuAllocatedBytes":100,"gpuInUseBytes":60,"gpuDriverInUseBytes":10,"gpuBundle":"Built-In","recoveryCount":0}"#;
    let frame = IosDeviceGraphicsSample::decode(graphics).unwrap();
    assert_eq!(frame.fps, Some(59.5));
    assert_eq!(frame.gpu_bundle, "Built-In");
}

#[test]
fn accessibility_ledger_keys_round_trip_to_their_settings() {
    assert_eq!(DeviceRestoreKey::accessibility(Setting::ReduceMotion), DeviceRestoreKey::ACCESSIBILITY_REDUCE_MOTION);
    assert_eq!(DeviceRestoreKey::accessibility(Setting::Appearance).as_str(), "accessibility.appearance");
    for setting in Setting::ALL {
        assert_eq!(DeviceRestoreKey::accessibility(setting).accessibility_setting(), Some(setting));
    }
    assert_eq!(DeviceRestoreKey::CLIPBOARD_TEXT.accessibility_setting(), None);
}

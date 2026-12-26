#![cfg(any(target_os = "macos", target_os = "linux", windows))]

use trail_ios_device_contracts::{
    IosDeviceAppIcon, IosDeviceChannelEvent, IosDeviceFileDomain, IosDeviceLaunchedProcess, IosDeviceNotification,
    IosDeviceProcess, IosDeviceProcessTermination, IosDeviceServiceFailure as Failure, IosDeviceServicesJson as Json,
    IosDeviceSignal, IosDeviceSignalDelivery,
};

#[test]
fn the_app_list_decodes_every_flag_and_nullable_version() {
    let json = br#"{"apps":[{"bundleIdentifier":"com.example.app","name":"Example","path":"/private/var/containers/Bundle/Application/X/Example.app","version":"1.2","bundleVersion":null,"isRemovable":true,"isFirstParty":false,"isDeveloperApp":true,"isInternal":false,"isHidden":false,"isAppClip":false}],"ok":true,"error":null}"#;
    let apps = Json::decode_apps(json).unwrap();
    assert_eq!(apps.len(), 1);
    assert_eq!(apps[0].bundle_identifier, "com.example.app");
    assert_eq!(apps[0].version.as_deref(), Some("1.2"));
    assert_eq!(apps[0].bundle_version, None);
    assert!(apps[0].is_developer_app);
    assert!(!apps[0].is_hidden);
}

#[test]
fn launch_processes_and_signal_replies_decode_their_results() {
    let launch =
        br#"{"ok":true,"error":null,"launch":{"pid":812,"processIdentifierVersion":3,"executable":"Example"}}"#;
    assert_eq!(
        Json::decode_launch(launch),
        Ok(IosDeviceLaunchedProcess { pid: 812, process_identifier_version: 3, executable: "Example".into() })
    );
    let processes = br#"{"ok":true,"error":null,"processes":[{"pid":1,"executable":"file:///sbin/launchd"},{"pid":2,"executable":null}]}"#;
    assert_eq!(
        Json::decode_processes(processes),
        Ok(vec![
            IosDeviceProcess { pid: 1, executable: Some("file:///sbin/launchd".into()) },
            IosDeviceProcess { pid: 2, executable: None },
        ])
    );
    let signal = br#"{"ok":true,"error":null,"signal":{"pid":812,"signal":15}}"#;
    assert_eq!(Json::decode_signal(signal), Ok(IosDeviceSignalDelivery { pid: 812, signal: 15 }));
}

#[test]
fn a_termination_event_decodes_the_status_and_tolerates_missing_fields() {
    let killed = br#"{"pid":812,"terminatingSignal":9,"wasCoreDumpCreated":false,"exitCode":null}"#;
    assert_eq!(
        Json::decode_termination(killed),
        Ok(IosDeviceProcessTermination {
            pid: 812,
            terminating_signal: Some(9),
            was_core_dump_created: Some(false),
            exit_code: None,
        })
    );
    assert_eq!(
        Json::decode_termination(br#"{"pid":7}"#),
        Ok(IosDeviceProcessTermination {
            pid: 7,
            terminating_signal: None,
            was_core_dump_created: None,
            exit_code: None,
        })
    );
    assert!(Json::decode_termination(b"[]").is_err());
}

#[test]
fn a_notification_event_decodes_its_name() {
    let json = br#"{"name":"com.apple.mobile.application_installed"}"#;
    assert_eq!(
        Json::decode_notification(json),
        Ok(IosDeviceNotification { name: "com.apple.mobile.application_installed".into() })
    );
}

#[test]
fn the_icon_needs_its_png_beside_the_metadata() {
    let json = br#"{"ok":true,"error":null,"icon":{"pixelWidth":60.0,"pixelHeight":60.0,"isPlaceholder":false}}"#;
    let png = vec![0x89, 0x50, 0x4E, 0x47];
    assert_eq!(
        Json::decode_icon(json, Some(png.clone())),
        Ok(IosDeviceAppIcon { png, pixel_width: 60.0, pixel_height: 60.0, is_placeholder: false })
    );
    assert_eq!(Json::decode_icon(json, None), Err(Failure::Other("The icon reply carried no image.".into())));
}

#[test]
fn file_listings_pulls_and_acknowledgements_decode() {
    assert_eq!(
        Json::decode_entries(br#"{"ok":true,"error":null,"entries":["a.ips","b.ips"]}"#),
        Ok(vec!["a.ips".to_owned(), "b.ips".to_owned()])
    );
    assert_eq!(Json::decode_pulled(br#"{"ok":true,"error":null,"pulled":{"bytes":2048}}"#), Ok(2048));
    assert_eq!(Json::decode_ack(br#"{"ok":true,"error":null}"#), Ok(()));
}

#[test]
fn failure_kinds_map_to_their_cases_and_an_unreadable_body_fails() {
    let cases = [
        ("unavailable", Failure::Unavailable("m".into())),
        ("refused", Failure::Refused("m".into())),
        ("timeout", Failure::Timeout("m".into())),
        ("backoff", Failure::BackingOff("m".into())),
        ("unsupported", Failure::Unsupported("m".into())),
        ("rejected", Failure::Rejected("m".into())),
        ("weird", Failure::Other("m".into())),
    ];
    for (kind, expected) in cases {
        let json = format!(r#"{{"ok":false,"error":{{"kind":"{kind}","message":"m"}}}}"#);
        assert_eq!(Json::decode_ack(json.as_bytes()), Err(expected.clone()));
        assert_eq!(Json::decode_apps(json.as_bytes()), Err(expected));
    }
    assert!(Json::decode_apps(b"{").is_err());
    // ok without the operation's field is unreadable, not an empty result.
    assert!(Json::decode_apps(br#"{"ok":true,"error":null}"#).is_err());
}

#[test]
fn the_tunnel_proof_lost_beats_the_kind() {
    let cases = [
        ("timeout", Some("alive"), Failure::Timeout("m".into())),
        ("unavailable", Some("alive"), Failure::Unavailable("m".into())),
        ("timeout", Some("lost"), Failure::TunnelLost("m".into())),
        ("unavailable", Some("lost"), Failure::TunnelLost("m".into())),
        ("timeout", None, Failure::Timeout("m".into())),
        ("timeout", Some("unknown-text"), Failure::Timeout("m".into())),
    ];
    for (kind, tunnel, expected) in cases {
        let field = tunnel.map(|tunnel| format!(r#","tunnel":"{tunnel}""#)).unwrap_or_default();
        let json = format!(r#"{{"ok":false,"error":{{"kind":"{kind}","message":"m"{field}}}}}"#);
        assert_eq!(Json::decode_ack(json.as_bytes()), Err(expected.clone()));
        assert_eq!(Json::decode_apps(json.as_bytes()), Err(expected));
    }
}

#[test]
fn a_channel_that_ends_with_the_tunnel_lost_carries_it() {
    let json = br#"{"kind":"ended","error":{"kind":"unavailable","message":"m","tunnel":"lost"}}"#;
    assert_eq!(
        Json::decode_channel_event(json),
        Some(IosDeviceChannelEvent::Ended(Some(Failure::TunnelLost("m".into()))))
    );
}

#[test]
fn channel_elements_keep_their_json_the_end_its_failure_and_unknown_kinds_are_none() {
    let Some(IosDeviceChannelEvent::Element(value)) =
        Json::decode_channel_event(br#"{"kind":"element","value":{"pid":812,"reason":"exit"}}"#)
    else {
        panic!("expected an element");
    };
    let object: serde_json::Value = serde_json::from_slice(&value).unwrap();
    assert_eq!(object["pid"], 812);
    assert_eq!(object["reason"], "exit");

    assert_eq!(
        Json::decode_channel_event(br#"{"kind":"ended","error":null}"#),
        Some(IosDeviceChannelEvent::Ended(None))
    );
    assert_eq!(
        Json::decode_channel_event(br#"{"kind":"ended","error":{"kind":"unavailable","message":"link cut"}}"#),
        Some(IosDeviceChannelEvent::Ended(Some(Failure::Unavailable("link cut".into()))))
    );
    assert_eq!(Json::decode_channel_event(br#"{"kind":"mystery"}"#), None);
    assert_eq!(Json::decode_channel_event(b"nope"), None);
}

#[test]
fn a_file_domain_names_itself_for_the_library_and_carries_its_identifier() {
    let app = IosDeviceFileDomain::AppDataContainer { bundle_identifier: "com.example.app".into() };
    assert_eq!(app.wire_name(), "appDataContainer");
    assert_eq!(app.identifier(), "com.example.app");
    let group = IosDeviceFileDomain::AppGroupDataContainer { group_identifier: "group.x".into() };
    assert_eq!(group.wire_name(), "appGroupDataContainer");
    assert!(IosDeviceFileDomain::Temporary.identifier().is_empty());
    assert_eq!(IosDeviceFileDomain::SystemCrashLogs.wire_name(), "systemCrashLogs");
    assert_eq!(IosDeviceSignal::Terminate as u32, 15);
    assert_eq!(IosDeviceSignal::Kill as u32, 9);
}

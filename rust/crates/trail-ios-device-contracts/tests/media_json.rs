#![cfg(any(target_os = "macos", target_os = "linux", windows))]

use bytes::Bytes;
use trail_ios_device_contracts::{
    IosDeviceGenerationJson as Json, IosDeviceMediaFailure, IosDevicePixelSize, IosDeviceStreamEvent,
    IosDeviceStreamInfo,
};

#[test]
fn a_status_decodes_its_streams_lowercases_their_session_and_tolerates_nulls() {
    let json = br#"
        {"ok":true,"status":{"running":true,"listed":true,"streams":[
          {"clientSessionId":"F608FEA1-4AD9-4B5E-BE7B-DE38A2FBB0DF","remoteSsrc":2292078377,"payloadType":100},
          {"clientSessionId":null,"remoteSsrc":null,"payloadType":null}]},"error":null}
    "#;
    let status = Json::decode_media_status(json).unwrap();
    assert!(status.running && status.listed);
    assert_eq!(status.streams.len(), 2);
    assert_eq!(status.streams[0].client_session_id.as_deref(), Some("f608fea1-4ad9-4b5e-be7b-de38a2fbb0df"));
    assert_eq!(status.streams[0].remote_ssrc, Some(2_292_078_377));
    assert_eq!(status.streams[0].payload_type, Some(100));
    assert_eq!(status.streams[1].client_session_id, None);
}

#[test]
fn an_answer_of_a_shape_not_seen_decodes_as_not_listed() {
    let json = br#"{"ok":true,"status":{"running":true,"listed":false,"streams":[]},"error":null}"#;
    let status = Json::decode_media_status(json).unwrap();
    assert!(status.running && !status.listed && status.streams.is_empty());
}

#[test]
fn media_failure_kinds_map_to_their_cases() {
    type Failure = IosDeviceMediaFailure;
    let cases = [
        ("unavailable", Failure::Unavailable("m".into())),
        ("refused", Failure::Refused("m".into())),
        ("kept", Failure::Kept("m".into())),
        ("timeout", Failure::Timeout("m".into())),
        ("weird", Failure::Other("m".into())),
    ];
    for (kind, expected) in cases {
        let status = format!(r#"{{"ok":false,"status":null,"error":{{"kind":"{kind}","message":"m"}}}}"#);
        assert_eq!(Json::decode_media_status(status.as_bytes()), Err(expected.clone()));
        let open = format!(r#"{{"ok":false,"info":null,"error":{{"kind":"{kind}","message":"m"}}}}"#);
        assert_eq!(Json::decode_stream_open(open.as_bytes()), Err(expected.clone()));
        let ack = format!(r#"{{"ok":false,"error":{{"kind":"{kind}","message":"m"}}}}"#);
        assert_eq!(Json::decode_media_ack(ack.as_bytes()), Err(expected));
    }
    let lost = br#"{"ok":false,"status":null,"error":{"kind":"unavailable","message":"m","tunnel":"lost"}}"#;
    assert_eq!(Json::decode_media_status(lost), Err(Failure::TunnelLost("m".into())));
    assert!(Json::decode_media_status(b"{").is_err());
}

#[test]
fn a_stream_open_and_a_confirmed_stop_decode() {
    let open = br#"{"ok":true,"info":{"payloadType":100,"ssrc":7,"remoteSsrc":9},"error":null}"#;
    assert_eq!(
        Json::decode_stream_open(open),
        Ok(IosDeviceStreamInfo { payload_type: Some(100), ssrc: Some(7), remote_ssrc: Some(9) })
    );
    let bare = br#"{"ok":true,"info":{"payloadType":null,"ssrc":null,"remoteSsrc":null},"error":null}"#;
    assert_eq!(Json::decode_stream_open(bare).unwrap().ssrc, None);
    assert_eq!(Json::decode_media_ack(br#"{"ok":true,"error":null}"#), Ok(()));
}

#[test]
fn stream_callbacks_become_events_with_parameter_sets_split_by_their_prefixes() {
    let packed = [0, 0, 0, 2, 0x40, 1, 0, 0, 0, 3, 0x42, 1, 2, 0, 0, 0, 1, 0x44];
    let sets = |visible_pixels| IosDeviceStreamEvent::ParameterSets {
        vps: vec![0x40, 1],
        sps: vec![0x42, 1, 2],
        pps: vec![0x44],
        visible_pixels,
    };
    assert_eq!(
        Json::stream_event(1, &packed, 1206, 2622),
        Some(sets(Some(IosDevicePixelSize { width: 1206, height: 2622 })))
    );
    assert_eq!(Json::stream_event(1, &packed, 0, 0), Some(sets(None)));
    let unit = [0, 0, 0, 1, 9];
    let access = |is_sync, rtp_timestamp| IosDeviceStreamEvent::AccessUnit {
        data: Bytes::copy_from_slice(&unit),
        is_sync,
        rtp_timestamp,
    };
    assert_eq!(Json::stream_event(2, &unit, 1, 90000), Some(access(true, 90000)));
    assert_eq!(Json::stream_event(2, &unit, 0, 1), Some(access(false, 1)));
    assert_eq!(Json::stream_event(3, b"quiet", 0, 0), Some(IosDeviceStreamEvent::Stalled("quiet".into())));
    assert_eq!(Json::stream_event(4, b"gone", 0, 0), Some(IosDeviceStreamEvent::Ended("gone".into())));
    assert_eq!(Json::stream_event(5, b"pli", 0, 0), Some(IosDeviceStreamEvent::Issue("pli".into())));
    assert_eq!(Json::stream_event(9, b"", 0, 0), None);
}

#[test]
fn malformed_parameter_sets_are_refused_not_guessed() {
    // Two sets, a truncated one, a zero length, trailing bytes.
    assert_eq!(Json::parameter_sets(&[0, 0, 0, 1, 1, 0, 0, 0, 1, 2]), None);
    assert_eq!(Json::parameter_sets(&[0, 0, 0, 5, 1]), None);
    assert_eq!(Json::parameter_sets(&[0, 0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 0, 1, 3]), None);
    assert_eq!(Json::parameter_sets(&[0, 0, 0, 1, 1, 0, 0, 0, 1, 2, 0, 0, 0, 1, 3, 9]), None);
    assert_eq!(Json::stream_event(1, &[1], 0, 0), None);
}

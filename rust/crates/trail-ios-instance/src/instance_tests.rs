use super::*;

#[test]
fn hello_requires_identity_offline_mode_and_all_advertised_commands() {
    let target = Target { instance: "a".repeat(32), generation: "b".repeat(32) };
    let hello = json!({"engine":"appsim","version":VERSION,"protocol":2,"instance":target.instance,
        "generation":target.generation,"build":"digest","bundle":"com.example.app","offline":true,
        "can_drive":true,"commands":["tree","geometry","touch","shot"],"fidelity":{}});
    let check = |v: &Value| validate_hello(v, &target, "digest", "com.example.app");
    check(&hello).unwrap();
    for (key, value) in [
        ("engine", json!("other")),
        ("protocol", json!(1)),
        ("version", json!("9.0.0")),
        ("instance", json!("c".repeat(32))),
        ("generation", json!("c".repeat(32))),
        ("build", json!("other")),
        ("bundle", json!("com.example.other")),
        ("offline", json!(false)),
        ("can_drive", json!(false)),
        ("commands", json!(["tree", "geometry", "shot"])),
        ("fidelity", Value::Null),
    ] {
        let mut changed = hello.clone();
        changed[key] = value;
        assert!(check(&changed).is_err(), "{key}");
    }
}

#[test]
fn snapshot_keeps_points_and_does_not_expose_secure_values_or_covered_actions() {
    let mut value = json!({"geometry":{"width":390,"height":844,"scale":3,"orientation":1,"revision":7},
        "partial":false,"revision":"a".repeat(64),"nodes":[
            {"role":"button","frame":[12,24,120,44],"id":"modal-dismiss.entry","covered":true},
            {"role":"textField","frame":[12,75,120,44],"secure":true,"value":"hidden"}]});
    let surface = surface::tree("com.example.app", value.clone()).unwrap();
    assert_eq!(surface.revision, 7);
    assert_eq!(surface.observation.geometry.viewport_in_screen_points.width, 390.);
    assert!(!surface.observation.nodes[1].enabled);
    assert!(surface.observation.nodes[2].value.is_none());
    value["geometry"]["orientation"] = json!(3);
    assert!(surface::tree("com.example.app", value).is_err());
}

#[test]
fn a_blank_launch_frame_can_be_observed_before_the_first_control_appears() {
    let value = json!({"geometry":{"width":390,"height":844,"scale":3,"orientation":1,"revision":7},
        "partial":false,"revision":"a".repeat(64),"nodes":[]});
    let surface = surface::tree("com.example.app", value).unwrap();
    assert_eq!(surface.observation.nodes.len(), 1);
    assert_eq!(surface.observation.nodes[0].role, trail_runtime::PerceptionRole::Application);
}

#[tokio::test]
async fn little_endian_video_packet_validates_start_time_length_and_type() {
    fn make(stamp: f64) -> Vec<u8> {
        let mut bytes = 5_u32.to_le_bytes().to_vec();
        bytes.push(1);
        bytes.extend(stamp.to_le_bytes());
        bytes.extend([0, 0, 0, 1, 0x65]);
        bytes
    }
    let mut bytes = make(0.25);
    let (key, unit) = video::packet(&mut bytes.as_slice()).await.unwrap();
    assert!(key);
    assert_eq!(unit, [0, 0, 0, 1, 0x65]);
    for stamp in [f64::NAN, -1., f64::INFINITY] {
        assert!(video::packet(&mut make(stamp).as_slice()).await.is_err());
    }
    for i in [0, 4, 13] {
        bytes[i] = 255;
        assert!(video::packet(&mut bytes.as_slice()).await.is_err());
        bytes = make(0.25);
    }
}

#[tokio::test(start_paused = true)]
async fn a_still_screen_can_wait_but_the_first_byte_starts_a_deadline() {
    use tokio::io::AsyncWriteExt;
    let (mut reader, mut writer) = tokio::io::duplex(8);
    let receive = video::packet(&mut reader);
    tokio::pin!(receive);
    assert!(tokio::time::timeout(std::time::Duration::from_secs(10), &mut receive).await.is_err());
    writer.write_all(&[5]).await.unwrap();
    assert!(receive.await.is_err());
}

#[test]
fn opening_a_fresh_channel_never_repeats_an_action_or_a_rejected_grant() {
    let lost = disconnected();
    for cmd in ["tree", "hit_test", "geometry", "regional_clock", "shot", "announcements", "camera"] {
        assert!(can_repeat_read(cmd, "", &lost));
        assert!(!can_repeat_read(cmd, "ticket", &lost));
        assert!(!can_repeat_read(cmd, "", &invalid_reply("control_handshake")));
        assert!(!can_repeat_read(
            cmd,
            "",
            &trail_base::TrailError::new(TrailErrorCode::SessionStale, "Expired")
                .detail("reason", "instance_authority")
        ));
    }
    for cmd in ["camera_source", "touch", "fill", "shake", "set_regional_clock", "release"] {
        assert!(!can_repeat_read(cmd, "", &lost));
        assert!(!can_repeat_read(cmd, "ticket", &lost));
    }
}

#[test]
fn a_read_only_tree_does_not_offer_activation_or_posts() {
    use trail_instance::Feature;
    let mut hello = json!({"commands":["tree","touch","announcements"]});
    let reading = gestures::features(&hello);
    assert!(reading.contains(&Feature::Reader));
    assert!(!reading.contains(&Feature::ReaderMove));
    assert!(!reading.contains(&Feature::ReaderActivation));
    hello["commands"] = json!(["tree", "hit_test"]);
    let focus = gestures::features(&hello);
    assert!(focus.contains(&Feature::ReaderMove));
    assert!(!focus.contains(&Feature::ReaderActivation));
    assert!(!reading.contains(&Feature::Announcements));
    hello["commands"] = json!(["tree", "touch", "hit_test", "announcements"]);
    hello["capture_announcements"] = true.into();
    hello["fidelity"] = json!({"announcements":"partial"});
    let all = gestures::features(&hello);
    assert!(all.contains(&Feature::ReaderActivation));
    assert!(all.contains(&Feature::Announcements));
}

#[test]
fn rotation_waits_for_matching_bounds_without_accepting_an_unknown_axis() {
    let mut value = json!({"geometry":{"width":390,"height":844,"scale":3,"orientation":4,"revision":3}});
    assert!(surface::between_layouts(&value));
    assert!(surface::geometry(&value, None).is_err());
    value["geometry"]["width"] = json!(844);
    value["geometry"]["height"] = json!(390);
    value["geometry"]["revision"] = json!(4);
    assert!(!surface::between_layouts(&value));
    let (geometry, revision) = surface::geometry(&value, None).unwrap();
    assert_eq!(revision, 4);
    assert_eq!(geometry.device_physical_orientation, Some(trail_runtime::DevicePhysicalOrientation::LandscapeLeft));
    for axis in [1, 2] {
        value["geometry"]["orientation"] = json!(axis);
        assert!(surface::between_layouts(&value));
    }
    value["geometry"]["orientation"] = json!(0);
    assert!(!surface::between_layouts(&value));
    assert!(surface::geometry(&value, None).is_err());
    value["geometry"]["orientation"] = json!(1);
    value["geometry"]["height"] = json!(-1);
    assert!(!surface::between_layouts(&value));
    assert!(surface::geometry(&value, None).is_err());
}

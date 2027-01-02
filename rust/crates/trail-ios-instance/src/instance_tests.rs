use super::*;
use sha2::{Digest, Sha256};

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
fn snapshot_keeps_points_hides_secure_values_and_tells_covered_or_moving_from_disabled() {
    let mut value = json!({"geometry":{"width":390,"height":844,"scale":3,"orientation":1,"revision":7},
        "partial":false,"revision":"a".repeat(64),"nodes":[
            {"role":"button","frame":[12,24,120,44],"id":"modal-dismiss.entry","covered":true},
            {"role":"textField","frame":[12,75,120,44],"secure":true,"value":"hidden"},
            {"role":"button","frame":[12,130,120,44],"covered":true,"scrolling":true},
            {"role":"button","frame":[12,180,120,44],"offscreen":true},
            {"role":"button","frame":[12,230,120,44],"disabled":true}]});
    let surface = surface::tree("com.example.app", value.clone()).unwrap();
    assert_eq!(surface.revision, 7);
    assert_eq!(surface.observation.geometry.viewport_in_screen_points.width, 390.);
    let enabled: Vec<_> = surface.observation.nodes.iter().map(|node| node.enabled).collect();
    assert_eq!(enabled, [true, true, true, true, true, false]);
    use trail_instance::Obstruction::{Covered, Moving};
    assert_eq!(
        surface.obstructions.unwrap().into_iter().collect::<Vec<_>>(),
        [(1, Covered), (3, Moving), (4, Covered)]
    );
    assert!(surface.observation.nodes[2].value.is_none());
    value["geometry"]["orientation"] = json!(3);
    assert!(surface::tree("com.example.app", value).is_err());
}

#[test]
fn the_engine_says_whether_its_home_screen_or_the_app_is_in_front() {
    use trail_runtime::ApplicationSurface::{Application, Home};
    let front = |state| surface::front(&json!({"state":state}), "com.example.app");
    assert_eq!(front("background").unwrap(), Home);
    assert_eq!(front("foreground").unwrap(), Application("com.example.app".into()));
    assert!(front("inactive").is_err());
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
    for cmd in ["tree", "hit_test", "geometry", "lifecycle", "regional_clock", "shot", "announcements", "camera"] {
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

#[tokio::test]
async fn a_connected_launch_is_refused_before_anything_starts() {
    let folder = tempfile::tempdir().unwrap();
    let directory = folder.path().join("instances");
    let engine = IosInstanceEngine::new(directory.clone(), trail_base::ContinuousRuntimeClock::shared());
    let id = DeviceId::new(DeviceNamespace::IosInstance, "a".repeat(32)).unwrap();
    let options = trail_instance::LaunchOptions { offline: Some(false), ..Default::default() };
    let error = engine.open(Path::new("/Example.app"), &id, options, CancellationToken::new()).await.err().unwrap();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("reason"), Some("instance_offline_only"));
    assert!(!directory.exists());
}

#[tokio::test]
async fn an_app_left_without_its_engine_is_closed_by_the_first_open_after_the_installation() {
    use std::os::unix::fs::PermissionsExt;

    let folder = tempfile::tempdir().unwrap();
    let directory = folder.path().join("instances");
    DaemonSecureFile::prepare_directory(&directory).unwrap();
    let (name, launch) = ("a".repeat(32), "b".repeat(32));
    let record = json!({"owner":"c".repeat(64),"launch":launch,"name":name,"bundle":"com.example.app",
        "build":"d".repeat(64),"target":null,"renew":null,"driver":null,"action":null,"dispose":null});
    let owner = directory.join(format!("owner-{name}.json"));
    DaemonSecureFile::write_atomically(record.to_string().as_bytes(), &owner).unwrap();

    let package = folder.path().join("package");
    let mut engine = IosInstanceEngine::new(directory, trail_base::ContinuousRuntimeClock::shared());
    engine.engine.binary = package.join("bin/appsim");
    assert!(engine.recover().await.is_err());
    assert!(owner.exists());

    // An engine that knows of no run, and says so for the launch the record names.
    let script = format!(
        r#"#!/bin/sh
read -r line
id=$(printf %s "$line" | sed 's/.*"id":"\([0-9a-f]*\)".*/\1/')
case "$line" in
*'"cmd":"list"'*) printf '{{"v":1,"id":"%s","ok":[]}}\n' "$id" ;;
*) printf '{{"v":1,"id":"%s","ticket":"{launch}","ok":{{"state":"canceled"}}}}\n' "$id" ;;
esac
"#
    );
    let inventory = json!({"version": VERSION}).to_string();
    std::fs::create_dir_all(package.join("bin")).unwrap();
    std::fs::write(&engine.engine.binary, &script).unwrap();
    std::fs::set_permissions(&engine.engine.binary, PermissionsExt::from_mode(0o700)).unwrap();
    std::fs::write(package.join("inventory.json"), &inventory).unwrap();
    let digest = |text: &str| format!("{:x}", Sha256::digest(text));
    let sums = format!("{}  bin/appsim\n{}  inventory.json\n", digest(&script), digest(&inventory));
    std::fs::write(package.join("SHA256SUMS"), &sums).unwrap();
    engine.engine.manifest = digest(&sums);

    let id = DeviceId::new(DeviceNamespace::IosInstance, "e".repeat(32)).unwrap();
    let missing = folder.path().join("Example.app");
    let error = engine.open(&missing, &id, Default::default(), CancellationToken::new()).await.err().unwrap();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert!(!owner.exists());
}

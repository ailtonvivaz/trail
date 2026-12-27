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

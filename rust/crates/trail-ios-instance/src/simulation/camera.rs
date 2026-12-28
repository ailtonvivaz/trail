use super::{Inner, invalid_reply, unavailable, uncertain};
use serde_json::{Value, json};
use std::sync::Arc;
use trail_base::TrailResult;
use trail_instance::camera::{Action, Observation, active};
use trail_tools::{CameraRuntimeSnapshot, CameraSourceKind as Kind};

fn snapshot(app: &str, value: &Value) -> TrailResult<CameraRuntimeSnapshot> {
    let invalid = || invalid_reply("camera");
    if value["available"] != true {
        return Err(invalid());
    }
    let kind = match value["source"].as_u64() {
        Some(1) => Kind::Blue,
        Some(2) => Kind::Red,
        _ => return Err(invalid()),
    };
    let qr = value["qr_enabled"].as_bool().ok_or_else(invalid)?;
    active(app, kind, None, Some(qr))
}

pub(super) async fn apply(inner: &Arc<Inner>, action: Action<'_>) -> TrailResult<Observation> {
    let previous = snapshot(&inner.app, &inner.read("camera").await?)?;
    let selection = match action {
        Action::Read => return Ok(Observation::read(previous)),
        Action::Set(selection) => selection,
        Action::Clear => return Err(unavailable("instance_camera_clear")),
    };
    let index = match selection.source.kind {
        Kind::Blue => 1,
        Kind::Red => 2,
        _ => return Err(unavailable("instance_camera_source")),
    };
    let mut args = json!({"source":index});
    if let Some(qr) = &selection.qr {
        args["qr"] = qr.as_str().into();
    }
    // Re-selecting an identical QR arms a fresh delivery. A lost receipt is
    // resolved by the action ticket, never by repeating the selection.
    inner.mutate("camera_source", args).await?;
    let current = snapshot(&inner.app, &inner.read("camera").await?)?;
    if current.active_source.as_ref() != Some(&selection.source) || current.has_qr_code != Some(selection.qr.is_some())
    {
        return Err(uncertain());
    }
    Ok(Observation::changed(previous, current))
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use trail_instance::Feature;

    #[test]
    fn a_test_card_requires_an_offline_driver_and_both_camera_commands() {
        let mut hello =
            json!({"can_drive":true,"offline":true,"synthetic_camera":true,"commands":["camera","camera_source"]});
        assert!(super::super::features(&hello).contains(&Feature::CameraQr));
        assert!(!super::super::features(&hello).contains(&Feature::CameraClear));
        for key in ["can_drive", "offline", "synthetic_camera"] {
            let mut bad = hello.clone();
            bad[key] = false.into();
            assert!(!super::super::features(&bad).contains(&Feature::Camera));
        }
        hello["commands"] = json!(["camera"]);
        assert!(!super::super::features(&hello).contains(&Feature::Camera));
    }

    #[test]
    fn a_camera_read_reports_the_overlay_but_never_returns_its_content() {
        let mut value = json!({"available":true,"source":2,"qr_enabled":true,"qr":"do not return"});
        let state = snapshot("com.example.app", &value).unwrap();
        assert_eq!(state.has_qr_code, Some(true));
        assert_eq!(state.active_source.as_ref().unwrap().kind, Kind::Red);
        assert!(!serde_json::to_string(&state).unwrap().contains("do not return"));
        value["source"] = 0.into();
        assert!(snapshot("com.example.app", &value).is_err());
    }
}

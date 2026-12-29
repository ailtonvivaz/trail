//! The app's camera sees one of the engine's test cards, or a picture handed over as decoded pixels.
use super::{Inner, invalid_reply, unavailable, uncertain};
use crate::LOG;
use serde_json::{Value, json};
use std::path::Path;
use std::sync::Arc;
use trail_base::TrailResult;
use trail_instance::camera::{Action, Observation, active, frame_picture, invalid_image, prepare_image, showing};
use trail_logging::LogValue;
use trail_tools::{CameraRuntimeSnapshot as Snapshot, CameraRuntimeState, CameraSource, CameraSourceKind as Kind};

/// The engine's camera frame, upright.
const FRAME: (u32, u32) = (720, 1280);
const LARGEST_IMAGE_FILE: u64 = 32 * 1024 * 1024;

/// What the engine does not remember for the next app process.
#[derive(Default)]
pub(crate) enum Choice {
    /// One of the engine's test cards.
    #[default]
    TestCard,
    Off,
    Image(Picture),
}

pub(crate) struct Picture {
    source: CameraSource,
    /// Already fitted and mirrored as `source` says, at most 1280 pixels per side.
    pixels: Arc<[u8]>,
}

pub(super) fn takes_images(hello: &Value) -> bool {
    hello["supports_camera_png"] == true
}

fn snapshot(app: &str, value: &Value, choice: &Choice) -> TrailResult<Snapshot> {
    let invalid = || invalid_reply("camera");
    if value["available"] != true {
        return Err(invalid());
    }
    let qr = value["qr_enabled"].as_bool().ok_or_else(invalid)?;
    match (value["source"].as_u64(), choice) {
        (Some(0), _) => Ok(Snapshot::new(CameraRuntimeState::Off)),
        (Some(1), _) => active(app, Kind::Blue, None, Some(qr)),
        (Some(2), _) => active(app, Kind::Red, None, Some(qr)),
        (Some(3), Choice::Image(picture)) => Ok(showing(app, picture.source.clone(), Some(qr))),
        _ => Err(invalid()),
    }
}

async fn read(inner: &Inner, choice: &Choice) -> TrailResult<Snapshot> {
    snapshot(&inner.app, &inner.read("camera").await?, choice)
}

async fn prepare(source: CameraSource) -> TrailResult<Picture> {
    tokio::task::spawn_blocking(move || {
        let path = source.path.as_deref().ok_or_else(invalid_image)?;
        let file = Path::new(path);
        let readable =
            file.is_absolute() && file.metadata().is_ok_and(|meta| meta.is_file() && meta.len() <= LARGEST_IMAGE_FILE);
        if !readable {
            return Err(invalid_image());
        }
        let bytes = std::fs::read(file).map_err(|error| {
            LOG.debug("Camera image is not readable", &[("errno", LogValue::public(error.raw_os_error()))]);
            invalid_image()
        })?;
        let pixels = frame_picture(&prepare_image(&bytes)?, &source, FRAME)?.into();
        Ok(Picture { source, pixels })
    })
    .await
    .map_err(|_| uncertain())?
}

async fn show(inner: &Arc<Inner>, picture: &Picture) -> TrailResult<()> {
    crate::handoff::send(inner, "camera_source", json!({"source":"png"}), picture.pixels.clone()).await
}

/// A relaunched app starts on the first test card.
pub(super) async fn restore(inner: &Arc<Inner>, choice: &Choice) -> TrailResult<()> {
    match choice {
        Choice::TestCard => Ok(()),
        Choice::Off => inner.mutate("camera_source", json!({"source":"off"})).await,
        Choice::Image(picture) => show(inner, picture).await,
    }
}

pub(super) async fn picture(inner: &Arc<Inner>, choice: &Choice) -> TrailResult<Option<Vec<u8>>> {
    let shown = read(inner, choice).await?.active_source.is_some_and(|source| source.kind == Kind::Image);
    Ok(match choice {
        Choice::Image(picture) if shown => Some(picture.pixels.to_vec()),
        _ => None,
    })
}

pub(super) async fn apply(inner: &Arc<Inner>, choice: &mut Choice, action: Action<'_>) -> TrailResult<Observation> {
    let previous = read(inner, choice).await?;
    let (next, source, has_qr) = match action {
        Action::Read => return Ok(Observation::read(previous)),
        Action::Clear => {
            inner.mutate("camera_source", json!({"source":"off"})).await?;
            (Choice::Off, None, None)
        }
        Action::Set(selection) if selection.source.kind == Kind::Image => {
            if selection.qr.is_some() {
                return Err(unavailable("set_camera_source.qr"));
            }
            let picture = prepare(selection.source.clone()).await?;
            show(inner, &picture).await?;
            // The engine finds a code in the picture by itself.
            (Choice::Image(picture), Some(&selection.source), None)
        }
        Action::Set(selection) => {
            let mut args = match selection.source.kind {
                Kind::Blue => json!({"source":1}),
                Kind::Red => json!({"source":2}),
                _ => return Err(unavailable("instance_camera_source")),
            };
            if let Some(qr) = &selection.qr {
                args["qr"] = qr.as_str().into();
            }
            // Re-selecting an identical QR arms a fresh delivery. A lost receipt is
            // resolved by the action ticket, never by repeating the selection.
            inner.mutate("camera_source", args).await?;
            (Choice::TestCard, Some(&selection.source), Some(selection.qr.is_some()))
        }
    };
    *choice = next;
    let current = read(inner, choice).await?;
    if current.active_source.as_ref() != source || has_qr.is_some_and(|qr| current.has_qr_code != Some(qr)) {
        return Err(uncertain());
    }
    Ok(Observation::changed(previous, current))
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use trail_instance::Feature;
    use trail_tools::CameraSourceFit;

    #[test]
    fn a_test_card_requires_an_offline_driver_and_both_camera_commands() {
        let mut hello =
            json!({"can_drive":true,"offline":true,"synthetic_camera":true,"commands":["camera","camera_source"]});
        assert!(super::super::features(&hello).contains(&Feature::CameraQr));
        assert!(!super::super::features(&hello).contains(&Feature::CameraClear));
        let mut pictures = hello.clone();
        pictures["supports_camera_png"] = true.into();
        let offered = super::super::features(&pictures);
        assert!(offered.contains(&Feature::CameraClear) && offered.contains(&Feature::CameraPreview));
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
        let state = snapshot("com.example.app", &value, &Choice::TestCard).unwrap();
        assert_eq!(state.has_qr_code, Some(true));
        assert_eq!(state.active_source.as_ref().unwrap().kind, Kind::Red);
        assert!(!serde_json::to_string(&state).unwrap().contains("do not return"));
        value["source"] = 3.into();
        assert!(snapshot("com.example.app", &value, &Choice::TestCard).is_err());
        let source =
            CameraSource::new(Kind::Image, Some("/input/example.png".into()), None, CameraSourceFit::Cover, Some(true))
                .unwrap();
        let chosen = Choice::Image(Picture { source: source.clone(), pixels: Arc::new([]) });
        let state = snapshot("com.example.app", &value, &chosen).unwrap();
        assert_eq!(state.active_source, Some(source));
        value["source"] = 0.into();
        assert_eq!(snapshot("com.example.app", &value, &chosen).unwrap().state, CameraRuntimeState::Off);
    }
}

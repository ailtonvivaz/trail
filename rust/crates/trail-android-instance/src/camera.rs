//! The authenticated control peer sees a private PNG with a random name just
//! long enough to decode it. It never receives the caller's filesystem path.
use super::{Channel, Control, LOG, storage};
use std::path::{Path, PathBuf};
use tokio::sync::Mutex;
use trail_base::TrailResult;
use trail_host::DaemonSecureFile;
use trail_instance::{
    camera::{Action, Observation, active, invalid_image, prepare_image, preview_picture},
    cleanup_required, disconnected, invalid_reply, unavailable, uncertain,
};
use trail_logging::LogValue;
use trail_tools::{CameraRuntimeSnapshot as Snapshot, CameraRuntimeState, CameraSourceKind as Kind};

#[derive(Default)]
pub(super) struct State {
    image: Option<Image>,
}

struct Image {
    temporary: PathBuf,
    original: String,
    preview: Vec<u8>,
}

struct Stage(PathBuf);
impl Drop for Stage {
    fn drop(&mut self) {
        if let Err(error) = DaemonSecureFile::remove_if_present(&self.0) {
            LOG.debug("Camera staging cleanup deferred to instance discard", &[("error", LogValue::private(&error))]);
        }
    }
}

fn source(reply: &str) -> TrailResult<&str> {
    let invalid = || invalid_reply("android_camera");
    let (name, rest) =
        reply.strip_prefix("camera source ").and_then(|report| report.split_once(", ")).ok_or_else(invalid)?;
    let (fps, stats) = rest.split_once(" fps | sizes ").ok_or_else(invalid)?;
    if !fps.parse::<u32>().is_ok_and(|rate| rate > 0) || !stats.contains(" | devices ") || !stats.contains(" | frames ")
    {
        return Err(invalid());
    }
    Ok(name)
}

pub(super) async fn admit(channel: &mut Channel) -> TrailResult<Option<Mutex<State>>> {
    match channel.command("camera").await {
        Ok(reply) => match source(&reply) {
            Ok("pattern") => Ok(Some(Mutex::default())),
            Ok(_) => {
                LOG.debug("Unexpected Android camera at launch; disabling its controls", &[]);
                Ok(None)
            }
            Err(error) => {
                LOG.debug("Unrecognized Android camera description", &[("error.code", LogValue::public(error.code))]);
                Ok(None)
            }
        },
        Err(error) if error.detail_value("reason") == Some("android_command_failed") => {
            LOG.debug("Android app has no synthetic camera", &[("error.code", LogValue::public(error.code))]);
            Ok(None)
        }
        Err(error) => Err(error),
    }
}

fn snapshot(app: &str, report: &str, image: Option<&Image>) -> TrailResult<Snapshot> {
    match source(report)? {
        "pattern" => active(app, Kind::Pattern, None, None),
        "off" => Ok(Snapshot::new(CameraRuntimeState::Off)),
        name => {
            // An engine-supplied filename never becomes an input to host file access.
            let path = name.strip_prefix("image ").ok_or_else(|| invalid_reply("android_camera_image"))?;
            let image = image
                .filter(|i| i.temporary.to_str() == Some(path))
                .ok_or_else(|| invalid_reply("android_camera_image"))?;
            active(app, Kind::Image, Some(image.original.clone()), None)
        }
    }
}

async fn prepare(path: String, directory: PathBuf) -> TrailResult<(Image, Stage)> {
    tokio::task::spawn_blocking(move || {
        if !Path::new(&path).is_absolute() {
            return Err(invalid_image());
        }
        let bytes = storage::read(Path::new(&path), 32 * 1024 * 1024).map_err(|error| {
            LOG.debug("Camera image is not a readable regular file", &[("error.code", LogValue::public(error.code))]);
            invalid_image()
        })?;
        let pixels = prepare_image(&bytes)?;
        let preview = preview_picture(&pixels)?;
        if directory.canonicalize().map_err(|_| cleanup_required())? != directory {
            return Err(cleanup_required());
        }
        let temporary = directory.join(format!("{}.png", uuid::Uuid::new_v4().simple()));
        DaemonSecureFile::write_atomically(&pixels, &temporary).map_err(|_| cleanup_required())?;
        let guard = Stage(temporary.clone());
        Ok((Image { original: path, temporary, preview }, guard))
    })
    .await
    .map_err(|_| disconnected())?
}

/// The image stays kept until another source replaces it, so ask the engine which one is in use.
pub(super) async fn picture(control: &Control) -> TrailResult<Option<Vec<u8>>> {
    let state = control.camera.as_ref().ok_or_else(|| unavailable("get_camera_preview"))?.lock().await;
    let report = control.exchange(async |channel| channel.command("camera").await).await?;
    let shown = snapshot(&control.app, &report, state.image.as_ref())?;
    let image = state.image.as_ref().filter(|_| shown.active_source.is_some_and(|s| s.kind == Kind::Image));
    Ok(image.map(|image| image.preview.clone()))
}

pub(super) async fn apply(control: &Control, action: Action<'_>) -> TrailResult<Observation> {
    let mut state = control.camera.as_ref().ok_or_else(|| unavailable("get_camera"))?.lock().await;
    let staged = match action {
        Action::Set(selection) if selection.source.kind == Kind::Image => {
            let path = selection.source.path.clone().ok_or_else(invalid_image)?;
            let output = control.running.journal.output()?;
            let prepared = prepare(path, output.clone()).await?;
            if control.running.journal.output()? != output {
                return Err(cleanup_required());
            }
            Some(prepared)
        }
        _ => None,
    };
    control
        .exchange(async |channel| {
            let report = channel.command("camera").await?;
            let previous = snapshot(&control.app, &report, state.image.as_ref())?;
            let (command, expected) = match action {
                Action::Read => return Ok(Observation::read(previous)),
                Action::Clear => ("camera off".to_owned(), "camera: off (black frames)".to_owned()),
                Action::Set(selection) if selection.source.kind == Kind::Pattern => {
                    ("camera pattern".to_owned(), "camera: test pattern".to_owned())
                }
                Action::Set(_) => {
                    let (image, _) = staged.as_ref().ok_or_else(|| unavailable("instance_camera_source"))?;
                    let path = image.temporary.to_str().ok_or_else(invalid_image)?;
                    (format!("camera image {path}"), format!("camera: image {path}"))
                }
            };
            let answer = channel.command(&command).await?;
            if answer != expected {
                return Err(uncertain());
            }
            state.image = staged.map(|(image, _)| image);
            let current = snapshot(&control.app, &channel.command("camera").await?, state.image.as_ref())?;
            let requested = match action {
                Action::Set(selection) => Some(&selection.source),
                _ => None,
            };
            if current.active_source.as_ref() != requested {
                return Err(uncertain());
            }
            Ok(Observation::changed(previous, current))
        })
        .await
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    #[test]
    fn the_camera_never_trusts_an_engine_supplied_path() {
        let report = |name: &str| {
            format!("camera source {name}, 30 fps | sizes 320x240 | devices 0 streaming 0 | frames 0 images 0")
        };
        let image =
            Image { temporary: "/tmp/image.png".into(), original: "/input/example.png".into(), preview: Vec::new() };
        let read = |source: &str| snapshot("com.example.app", &report(source), Some(&image));
        let state = read("image /tmp/image.png").unwrap();
        assert_eq!(state.active_source.unwrap().path.as_deref(), Some("/input/example.png"));
        assert!(read("image /other.png").is_err());
        assert!(read("image /tmp/image.png extra").is_err());
        assert_eq!(read("off").unwrap().state, CameraRuntimeState::Off);
        assert_eq!(read("pattern").unwrap().active_source.unwrap().kind, Kind::Pattern);
        assert!(source("camera source image").is_err());
    }
}

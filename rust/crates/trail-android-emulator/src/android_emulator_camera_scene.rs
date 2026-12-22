//! What the Emulator's back camera shows, and the AVD file that holds it.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::files::{is_readable_file, write_atomically};
use crate::text::{is_newline, trim_horizontal};

/// What the Emulator's back camera shows. Trail boots every Android Emulator with
/// `-camera-back virtualscene`: that camera renders the AVD's environment scene, which the
/// Emulator reloads live (gRPC `setEnvironment`), even while an app has the camera open. So the
/// source changes without a reboot, and a Mac webcam is captured only while the guest camera is
/// open (the scene starts AVCaptureSession on the first camera client and stops it on the last).
///
/// The scene is `scene.mode` in `<avd>/environment.ini`: `<mode>:<argument>`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AndroidEmulatorCameraScene {
    /// Black frames: the camera is "off" for apps, which still see a camera device.
    Off,
    Image {
        path: String,
    },
    Video {
        path: String,
    },
    /// A Mac camera by its AVFoundation unique ID.
    Webcam {
        id: String,
    },
    /// A scene Trail did not set (the Emulator's default 3D room, a 360 image…).
    Other {
        scene_mode: String,
    },
}

impl AndroidEmulatorCameraScene {
    pub const CAMERA_BACK_VALUE: &'static str = "virtualscene";
    pub const ENVIRONMENT_FILE_NAME: &'static str = "environment.ini";

    pub fn from_scene_mode(scene_mode: &str) -> Self {
        let (mode, argument) = scene_mode.split_once(':').unwrap_or((scene_mode, ""));
        match mode {
            "color" if argument.to_lowercase() == "#000000" => Self::Off,
            "imagefile" if !argument.is_empty() => Self::Image { path: argument.to_owned() },
            "videofile" if !argument.is_empty() => Self::Video { path: argument.to_owned() },
            "webcam" if !argument.is_empty() => Self::Webcam { id: argument.to_owned() },
            _ => Self::Other { scene_mode: scene_mode.to_owned() },
        }
    }

    /// The scene of an environment as `getEnvironment` returns it, or as `environment.ini` holds it.
    pub fn from_environment(environment: &BTreeMap<String, String>) -> Self {
        Self::from_scene_mode(environment.get("scene.mode").map_or("", String::as_str))
    }

    pub fn scene_mode(&self) -> String {
        match self {
            Self::Off => "color:#000000".to_owned(),
            Self::Image { path } => format!("imagefile:{path}"),
            Self::Video { path } => format!("videofile:{path}"),
            Self::Webcam { id } => format!("webcam:{id}"),
            Self::Other { scene_mode } => scene_mode.clone(),
        }
    }

    /// The whole environment Trail sets: the Emulator replaces `environment.ini` with it.
    pub fn environment(&self) -> BTreeMap<String, String> {
        BTreeMap::from([("version".to_owned(), "1".to_owned()), ("scene.mode".to_owned(), self.scene_mode())])
    }

    /// The file the scene reads, if any.
    pub fn file_path(&self) -> Option<&str> {
        match self {
            Self::Image { path } | Self::Video { path } => Some(path),
            Self::Off | Self::Webcam { .. } | Self::Other { .. } => None,
        }
    }

    /// `key=value` lines sorted by key.
    pub fn environment_file_contents(&self) -> String {
        self.environment().iter().map(|(key, value)| format!("{key}={value}\n")).collect()
    }

    /// Parses `environment.ini` (`key=value` lines).
    pub fn environment_from_file_contents(text: &str) -> BTreeMap<String, String> {
        let mut values = BTreeMap::new();
        for line in text.split(is_newline).filter(|line| !line.is_empty()) {
            let trimmed = trim_horizontal(line);
            if trimmed.starts_with('#') {
                continue;
            }
            let Some((key, value)) = trimmed.split_once('=') else { continue };
            values.insert(trim_horizontal(key).to_owned(), trim_horizontal(value).to_owned());
        }
        values
    }
}

/// The AVD's `environment.ini`. The Emulator reloads the scene only if it loaded this file at
/// boot ("Cannot reload, AVD didn't load environment.ini"), so it must exist before every boot.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidEmulatorEnvironmentFile {
    pub url: PathBuf,
}

impl AndroidEmulatorEnvironmentFile {
    pub fn new(avd_directory: &Path) -> Self {
        Self { url: avd_directory.join(AndroidEmulatorCameraScene::ENVIRONMENT_FILE_NAME) }
    }

    /// The AVD's own folder, as its `<avdName>.ini` declares it; the folder name can differ from the
    /// AVD name.
    pub fn for_avd(avd_name: &str, avd_home: &Path) -> Self {
        Self::new(&trail_android::emulator::avd::avd_folder(avd_name, avd_home))
    }

    pub fn scene(&self) -> Option<AndroidEmulatorCameraScene> {
        if !self.url.exists() {
            return None;
        }
        let text = std::fs::read_to_string(&self.url)
            .inspect_err(|error| {
                trail_android::log::DEVICE.debug(
                    "Emulator environment file unreadable",
                    &[("error", trail_logging::LogValue::private(error))],
                );
            })
            .ok()?;
        Some(AndroidEmulatorCameraScene::from_environment(&AndroidEmulatorCameraScene::environment_from_file_contents(
            &text,
        )))
    }

    pub fn write(&self, scene: &AndroidEmulatorCameraScene) -> TrailResult<()> {
        write_atomically(&self.url, scene.environment_file_contents().as_bytes()).map_err(|_| {
            TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator camera environment could not be written.",
            )
            .retryable(true)
            .detail("operation", "write-environment")
            .detail("path", self.url.to_string_lossy())
        })
    }

    /// Makes the file bootable: the scene Trail last set stays, unless it reads a file that is
    /// gone (the Emulator would fall back to its default image) or it is not a Trail scene.
    /// Returns the scene the boot will show.
    pub fn prepare_for_boot(&self) -> TrailResult<AndroidEmulatorCameraScene> {
        let current = self.scene();
        let usable = match &current {
            Some(scene @ (AndroidEmulatorCameraScene::Off | AndroidEmulatorCameraScene::Webcam { .. })) => {
                scene.clone()
            }
            Some(scene @ (AndroidEmulatorCameraScene::Image { path } | AndroidEmulatorCameraScene::Video { path })) => {
                if is_readable_file(Path::new(path)) {
                    scene.clone()
                } else {
                    AndroidEmulatorCameraScene::Off
                }
            }
            Some(AndroidEmulatorCameraScene::Other { .. }) | None => AndroidEmulatorCameraScene::Off,
        };
        if current.as_ref() != Some(&usable) {
            self.write(&usable)?;
        }
        Ok(usable)
    }
}

/// Where AVDs live (`ANDROID_AVD_HOME`, `ANDROID_SDK_HOME/.android/avd`, `~/.android/avd`).
pub struct AndroidAVDHome;

impl AndroidAVDHome {
    /// The AVD home of this process's environment.
    pub fn directory() -> PathBuf {
        Self::directory_in(&|key| std::env::var(key).ok(), &trail_host::paths::user_home().unwrap_or_default())
    }

    pub fn directory_in(environment: &dyn Fn(&str) -> Option<String>, home_directory: &Path) -> PathBuf {
        trail_android::emulator::avd::default_avd_directory(environment, home_directory)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sandbox() -> tempfile::TempDir {
        tempfile::Builder::new().prefix("trail-camera-scene-").tempdir().unwrap()
    }

    #[test]
    fn scene_mode_round_trips() {
        for scene in [
            AndroidEmulatorCameraScene::Off,
            AndroidEmulatorCameraScene::Image { path: "/tmp/scene-1.png".into() },
            AndroidEmulatorCameraScene::Video { path: "/media/qr.mp4".into() },
            AndroidEmulatorCameraScene::Webcam { id: "1FD4B3A2-236E-492B-8CE5-255DD288CE50".into() },
            AndroidEmulatorCameraScene::Other { scene_mode: "scenefile:/room.obj".into() },
        ] {
            assert_eq!(AndroidEmulatorCameraScene::from_scene_mode(&scene.scene_mode()), scene);
            assert_eq!(AndroidEmulatorCameraScene::from_environment(&scene.environment()), scene);
        }
    }

    #[test]
    fn mode_strings_are_exact() {
        assert_eq!(AndroidEmulatorCameraScene::Off.scene_mode(), "color:#000000");
        assert_eq!(AndroidEmulatorCameraScene::Image { path: "/a.png".into() }.scene_mode(), "imagefile:/a.png");
        assert_eq!(AndroidEmulatorCameraScene::Video { path: "/a.mp4".into() }.scene_mode(), "videofile:/a.mp4");
        assert_eq!(AndroidEmulatorCameraScene::Webcam { id: "X".into() }.scene_mode(), "webcam:X");
        assert_eq!(
            AndroidEmulatorCameraScene::Off.environment(),
            BTreeMap::from([
                ("version".to_owned(), "1".to_owned()),
                ("scene.mode".to_owned(), "color:#000000".to_owned())
            ])
        );
    }

    #[test]
    fn parsing_is_forgiving_about_the_case_of_black_and_keeps_paths_with_colons() {
        use AndroidEmulatorCameraScene as Scene;
        assert_eq!(Scene::from_scene_mode("color:#000000"), Scene::Off);
        assert_eq!(Scene::from_scene_mode("color:#FFFFFF"), Scene::Other { scene_mode: "color:#FFFFFF".into() });
        assert_eq!(Scene::from_scene_mode("imagefile:/a:b.png"), Scene::Image { path: "/a:b.png".into() });
        assert_eq!(Scene::from_scene_mode("imagefile:"), Scene::Other { scene_mode: "imagefile:".into() });
        assert_eq!(Scene::from_scene_mode(""), Scene::Other { scene_mode: String::new() });
        assert_eq!(Scene::from_environment(&BTreeMap::new()), Scene::Other { scene_mode: String::new() });
    }

    #[test]
    fn file_path_is_only_for_image_and_video() {
        assert_eq!(AndroidEmulatorCameraScene::Image { path: "/a".into() }.file_path(), Some("/a"));
        assert_eq!(AndroidEmulatorCameraScene::Video { path: "/b".into() }.file_path(), Some("/b"));
        assert_eq!(AndroidEmulatorCameraScene::Off.file_path(), None);
        assert_eq!(AndroidEmulatorCameraScene::Webcam { id: "x".into() }.file_path(), None);
    }

    #[test]
    fn environment_text_writes_sorted_lines_and_parses_back() {
        let scene = AndroidEmulatorCameraScene::Webcam { id: "ABC".into() };
        assert_eq!(scene.environment_file_contents(), "scene.mode=webcam:ABC\nversion=1\n");
        assert_eq!(
            AndroidEmulatorCameraScene::environment_from_file_contents(
                "# comment\n version = 1 \nscene.mode=imagefile:/a=b.png\n\nbare\n"
            ),
            BTreeMap::from([
                ("version".to_owned(), "1".to_owned()),
                ("scene.mode".to_owned(), "imagefile:/a=b.png".to_owned())
            ])
        );
    }

    #[test]
    fn the_file_writes_and_reads_and_a_missing_file_has_no_scene() {
        let directory = sandbox();
        let file = AndroidEmulatorEnvironmentFile::new(directory.path());
        assert_eq!(file.url.file_name().unwrap(), "environment.ini");
        assert_eq!(file.scene(), None);
        file.write(&AndroidEmulatorCameraScene::Webcam { id: "CAM".into() }).unwrap();
        assert_eq!(file.scene(), Some(AndroidEmulatorCameraScene::Webcam { id: "CAM".into() }));
        file.write(&AndroidEmulatorCameraScene::Off).unwrap();
        assert_eq!(file.scene(), Some(AndroidEmulatorCameraScene::Off));
    }

    #[test]
    fn the_avd_home_constructor_points_at_the_avd_folder() {
        let file = AndroidEmulatorEnvironmentFile::for_avd("Pixel", Path::new("/h/avd"));
        assert_eq!(file.url, PathBuf::from("/h/avd/Pixel.avd/environment.ini"));
    }

    #[test]
    fn the_avd_home_constructor_follows_the_folder_the_ini_declares() {
        // An AVD whose name differs from its folder (`Medium_Phone_API_36.1` in `Medium_Phone.avd`).
        let home = sandbox();
        let folder = home.path().join("Medium_Phone.avd");
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("config.ini"), "avd.ini.displayname=Medium Phone\n").unwrap();
        std::fs::write(home.path().join("Medium_Phone_API_36.1.ini"), format!("path={}\n", folder.display())).unwrap();

        let file = AndroidEmulatorEnvironmentFile::for_avd("Medium_Phone_API_36.1", home.path());
        file.prepare_for_boot().unwrap();

        assert_eq!(file.url, folder.join("environment.ini"));
        assert!(folder.join("environment.ini").exists());
    }

    #[test]
    fn a_stale_path_in_the_ini_falls_back_to_the_avd_folder() {
        let home = sandbox();
        std::fs::write(home.path().join("Pixel.ini"), "path=/Users/someone-else/.android/avd/Pixel.avd\n").unwrap();

        let file = AndroidEmulatorEnvironmentFile::for_avd("Pixel", home.path());

        assert_eq!(file.url, home.path().join("Pixel.avd/environment.ini"));
    }

    #[test]
    fn writing_into_a_missing_directory_is_a_typed_transport_error() {
        let file = AndroidEmulatorEnvironmentFile::new(Path::new("/nonexistent/trail-x.avd"));
        let failure = file.write(&AndroidEmulatorCameraScene::Off).unwrap_err();
        assert_eq!(failure.code, TrailErrorCode::HostTransportUnavailable);
    }

    #[test]
    fn prepare_for_boot_creates_the_file_as_off_when_it_is_missing() {
        let directory = sandbox();
        let file = AndroidEmulatorEnvironmentFile::new(directory.path());
        assert_eq!(file.prepare_for_boot().unwrap(), AndroidEmulatorCameraScene::Off);
        assert_eq!(file.scene(), Some(AndroidEmulatorCameraScene::Off));
    }

    #[test]
    fn prepare_for_boot_keeps_off_webcam_and_readable_media() {
        let directory = sandbox();
        let file = AndroidEmulatorEnvironmentFile::new(directory.path());
        let media = directory.path().join("media.bin");
        std::fs::write(&media, [1]).unwrap();
        let path = media.to_string_lossy().into_owned();
        for scene in [
            AndroidEmulatorCameraScene::Off,
            AndroidEmulatorCameraScene::Webcam { id: "CAM".into() },
            AndroidEmulatorCameraScene::Image { path: path.clone() },
            AndroidEmulatorCameraScene::Video { path: path.clone() },
        ] {
            file.write(&scene).unwrap();
            assert_eq!(file.prepare_for_boot().unwrap(), scene);
            assert_eq!(file.scene(), Some(scene));
        }
    }

    #[test]
    fn prepare_for_boot_resets_vanished_media_and_a_foreign_scene_to_off() {
        let directory = sandbox();
        let file = AndroidEmulatorEnvironmentFile::new(directory.path());
        let gone = directory.path().join("gone.png").to_string_lossy().into_owned();
        for scene in [
            AndroidEmulatorCameraScene::Image { path: gone.clone() },
            AndroidEmulatorCameraScene::Video { path: gone.clone() },
            AndroidEmulatorCameraScene::Other { scene_mode: "scenefile:/room.obj".into() },
        ] {
            file.write(&scene).unwrap();
            assert_eq!(file.prepare_for_boot().unwrap(), AndroidEmulatorCameraScene::Off);
            assert_eq!(file.scene(), Some(AndroidEmulatorCameraScene::Off));
        }
    }
}

use std::path::Path;

use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_tools::{CameraSourceFit, CameraSourceKind};

use super::camera_support::{CANVAS, file_source, sandbox, sandboxed_storage, solid, webcam};
use super::support::AVD;
use crate::{AndroidCameraBackground::Black, AndroidCameraBackground::White, AndroidCameraPng, AndroidCameraStorage};

fn device(name: &str) -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidEmulator, name).unwrap()
}

fn folder_name(path: &Path) -> String {
    path.parent().unwrap().file_name().unwrap().to_string_lossy().into_owned()
}

#[test]
fn the_source_path_is_stable_by_avd() {
    let directory = sandbox();
    let id = device("Pixel 9/API 36");

    let first = sandboxed_storage(directory.path()).source_url(&id).unwrap();
    let second = sandboxed_storage(directory.path()).source_url(&id).unwrap();

    assert_eq!(first, second);
    assert!(first.starts_with(directory.path().join("interop")));
    assert!(folder_name(&first).starts_with("Pixel_9_API_36-"));
    assert_eq!(first.file_name().unwrap(), "source.png");
}

#[test]
fn sanitized_avd_names_keep_distinct_paths() {
    let directory = sandbox();
    let storage = sandboxed_storage(directory.path());

    let spaced = storage.source_url(&device("Pixel 9")).unwrap();
    let underscored = storage.source_url(&device("Pixel_9")).unwrap();

    assert_ne!(spaced, underscored);
    assert!(folder_name(&spaced).starts_with("Pixel_9-"));
    assert!(folder_name(&underscored).starts_with("Pixel_9-"));
}

#[test]
fn distinct_data_folders_keep_distinct_namespaces() {
    let directory = sandbox();
    let interop = directory.path().join("interop");
    let url = |profile: &str| {
        AndroidCameraStorage::with_interop_root(&directory.path().join(profile), CANVAS, &interop)
            .unwrap()
            .source_url(&device(AVD))
            .unwrap()
    };

    let (first, second) = (url("profile-a"), url("profile-b"));

    assert_ne!(first, second);
    assert!(first.starts_with(&interop) && second.starts_with(&interop));
}

#[test]
fn unsafe_interoperability_roots_fail_before_writing() {
    let directory = sandbox();
    for component in ["unsafe root", "unsafe\troot"] {
        let interop = directory.path().join(component);

        let error = AndroidCameraStorage::with_interop_root(directory.path(), CANVAS, &interop).unwrap_err();

        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
        assert_eq!(error.detail_value("field"), Some("interopRoot"));
        assert!(!interop.exists());
    }
}

#[test]
fn a_dot_only_avd_cannot_escape_its_folder() {
    let directory = sandbox();

    let source = sandboxed_storage(directory.path()).source_url(&device("..")).unwrap();

    assert!(source.starts_with(directory.path().join("interop")));
    assert!(folder_name(&source).starts_with("_device-"));
}

#[test]
fn preparing_an_image_composes_the_preview_and_a_content_named_scene() {
    let directory = sandbox();
    let input = directory.path().join("input.png");
    std::fs::write(&input, solid(12, 8, Black)).unwrap();
    let storage = sandboxed_storage(directory.path());
    let id = device(AVD);
    let source = file_source(CameraSourceKind::Image, &input, CameraSourceFit::Cover);

    let scene_path = storage.prepare_image_scene(&source, &id).unwrap();
    let composed = storage.read_source(&id).unwrap().unwrap();

    assert_eq!(AndroidCameraPng::dimensions(&composed), Some((CANVAS.width, CANVAS.height)));
    assert_eq!(std::fs::read(&scene_path).unwrap(), composed);
    let name = Path::new(&scene_path).file_name().unwrap().to_string_lossy().into_owned();
    assert!(name.starts_with("scene-") && name != "source.png");
    assert!(storage.is_scene_image(&scene_path, &id));
    assert_eq!(storage.prepare_image_scene(&source, &id).unwrap(), scene_path);
}

#[test]
fn the_scene_image_name_follows_its_content() {
    let directory = sandbox();
    let storage = sandboxed_storage(directory.path());
    let id = device(AVD);
    let (black, white) = (solid(8, 8, Black), solid(8, 8, White));

    let first = storage.scene_image_url(&black, &id).unwrap();

    assert_eq!(storage.scene_image_url(&black, &id).unwrap(), first);
    assert_ne!(storage.scene_image_url(&white, &id).unwrap(), first);
}

#[test]
fn removing_scene_files_keeps_the_named_one_and_the_preview() {
    let directory = sandbox();
    let storage = sandboxed_storage(directory.path());
    let (id, other) = (device(AVD), device("Other_AVD"));
    let tiny = solid(1, 1, Black);
    storage.write_source(&tiny, &id).unwrap();
    let folder = storage.source_url(&id).unwrap().parent().unwrap().to_path_buf();
    let kept = folder.join("scene-0000000000000001.png");
    let stale = folder.join("scene-0000000000000002.png");
    let unrelated = folder.join("notes.txt");
    for (path, byte) in [(&kept, 1), (&stale, 2), (&unrelated, 3)] {
        std::fs::write(path, [byte]).unwrap();
    }
    storage.write_source(&tiny, &other).unwrap();
    let other_scene = storage.source_url(&other).unwrap().with_file_name("scene-0000000000000009.png");
    std::fs::write(&other_scene, [9]).unwrap();

    storage.remove_scene_files(kept.to_str(), &id, 2).unwrap();

    assert!(kept.exists() && unrelated.exists() && other_scene.exists());
    assert!(!stale.exists());
    assert!(storage.source_url(&id).unwrap().exists());

    storage.remove_scene_files(None, &id, 2).unwrap();
    assert!(!kept.exists());
}

#[test]
fn removing_scene_files_before_any_exists_does_nothing() {
    let directory = sandbox();

    sandboxed_storage(directory.path()).remove_scene_files(None, &device(AVD), 2).unwrap();
}

#[test]
fn only_scene_files_of_the_avds_own_folder_are_scene_images() {
    let directory = sandbox();
    let storage = sandboxed_storage(directory.path());
    let id = device(AVD);
    let source = storage.source_url(&id).unwrap();

    assert!(storage.is_scene_image(source.with_file_name("scene-1.png").to_str().unwrap(), &id));
    assert!(!storage.is_scene_image(source.to_str().unwrap(), &id));
    assert!(!storage.is_scene_image("/elsewhere/scene-1.png", &id));
}

#[test]
fn an_image_scene_without_a_path_is_an_invalid_argument() {
    let directory = sandbox();

    let error = sandboxed_storage(directory.path())
        .prepare_image_scene(&webcam(None, CameraSourceFit::Contain), &device(AVD))
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.detail_value("field"), Some("path"));
}

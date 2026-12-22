use std::fs;
use std::os::unix::fs::symlink;

use plist::{Dictionary, Value};
use trail_base::TrailErrorCode;

use crate::application_details::{clear_data_container, directory_size, url_schemes, xcode_version};
use crate::application_provider::home_screen_application_ids;

fn strings(values: &[&str]) -> Value {
    Value::Array(values.iter().map(|value| Value::from(*value)).collect())
}

fn dictionary(entries: impl IntoIterator<Item = (&'static str, Value)>) -> Value {
    Value::Dictionary(entries.into_iter().map(|(key, value)| (key.to_owned(), value)).collect::<Dictionary>())
}

#[test]
fn url_schemes_come_from_every_url_type_without_web_schemes_or_repeats() {
    let types = Value::Array(vec![
        dictionary([("CFBundleURLSchemes", strings(&["trail-sample", "com.trail.sample"]))]),
        dictionary([("CFBundleURLSchemes", strings(&["https", "trail-sample"]))]),
    ]);
    let plist = dictionary([("CFBundleURLTypes", types)]).into_dictionary().unwrap();
    assert_eq!(url_schemes(&plist), ["trail-sample", "com.trail.sample"]);
}

#[test]
fn the_home_screen_apps_come_from_every_page_the_dock_and_folders() {
    let folder = dictionary([
        ("displayName", "Utilities".into()),
        ("iconLists", Value::Array(vec![strings(&["com.apple.Preferences"])])),
        ("listType", "folder".into()),
    ]);
    let widget = dictionary([
        ("iconType", "custom".into()),
        ("elements", Value::Array(vec![dictionary([("containerBundleIdentifier", "com.apple.Maps".into())])])),
    ]);
    let icon_state = dictionary([
        ("buttonBar", strings(&["com.apple.mobilesafari", "com.apple.MobileSMS"])),
        ("iconLists", Value::Array(vec![Value::Array(vec!["com.apple.mobilecal".into(), folder, widget])])),
    ]);
    let ids = home_screen_application_ids(&icon_state);
    for id in [
        "com.apple.mobilesafari",
        "com.apple.MobileSMS",
        "com.apple.mobilecal",
        "com.apple.Preferences",
        "com.apple.Maps",
    ] {
        assert!(ids.contains(id), "{id}");
    }
    assert!(!ids.contains("com.apple.CarPlayApp"));
}

#[test]
fn dtxcode_digits_read_as_an_xcode_version() {
    assert_eq!(xcode_version("2620").as_deref(), Some("26.2"));
    assert_eq!(xcode_version("1501").as_deref(), Some("15.0.1"));
    assert_eq!(xcode_version("0941").as_deref(), Some("9.4.1"));
    assert_eq!(xcode_version("26"), None);
    assert_eq!(xcode_version("abcd"), None);
}

#[test]
fn a_bundle_size_is_the_sum_of_its_files() {
    let root = tempfile::tempdir().unwrap();
    let bundle = root.path().join("App.app");
    fs::create_dir(&bundle).unwrap();
    assert_eq!(directory_size(&bundle), 0);
    fs::write(bundle.join("App"), [1; 10]).unwrap();
    assert!(directory_size(&bundle) >= 10);
}

#[test]
fn only_a_data_container_of_the_device_is_emptied() {
    let root = tempfile::tempdir().unwrap();
    let device = root.path().join("device");
    let containers = device.join("data/Containers/Data/Application");
    let container = containers.join("11111111-2222-3333-4444-555555555555");
    let outside = root.path().join("outside");
    fs::create_dir_all(container.join("Documents/nested")).unwrap();
    fs::create_dir_all(&outside).unwrap();
    fs::write(outside.join("kept"), b"x").unwrap();
    fs::write(container.join("stray"), b"x").unwrap();
    fs::write(container.join(".com.apple.mobile_container_manager.metadata.plist"), b"x").unwrap();
    symlink(&outside, container.join("Documents/link")).unwrap();

    for refused in [&containers, &outside, &containers.join("not-a-uuid")] {
        assert_eq!(clear_data_container(refused, &device).unwrap_err().code, TrailErrorCode::Forbidden);
    }
    clear_data_container(&container, &device).unwrap();

    assert!(outside.join("kept").exists());
    assert!(!container.join("stray").exists());
    assert!(container.join(".com.apple.mobile_container_manager.metadata.plist").exists());
    for preserved in ["Documents", "Library", "tmp", "SystemData"] {
        assert_eq!(fs::read_dir(container.join(preserved)).unwrap().count(), 0, "{preserved}");
    }
}

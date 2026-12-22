use std::sync::Arc;

use plist::{Dictionary, Value};
use trail_device::SimulatorHomeLayoutChange::{ClearAppleWidgets, Restore};

use super::support::*;
use crate::SimulatorHomeLayoutStore;

const UDID: &str = "SIM-HOME";

fn widget(container: &str) -> Value {
    dictionary([
        ("iconType", "custom".into()),
        ("elementType", "widget".into()),
        ("containerBundleIdentifier", container.into()),
    ])
}

fn element(container: &str) -> Value {
    dictionary([("elementType", "widget".into()), ("containerBundleIdentifier", container.into())])
}

fn layout() -> Dictionary {
    let stack = dictionary([
        ("iconType", "custom".into()),
        ("gridSize", "small".into()),
        (
            "elements",
            Value::Array(vec![
                element("com.apple.mobilecal"),
                element("com.apple.news"),
                element("com.example.app"),
            ]),
        ),
    ]);
    let page = Value::Array(vec![
        widget("com.apple.Maps"),
        stack,
        "com.apple.mobilecal".into(),
        widget("com.example.app"),
        "com.apple.Preferences".into(),
    ]);
    dictionary([
        ("iconLists", Value::Array(vec![page])),
        ("today", Value::Array(vec![widget("com.apple.Batteries"), widget("com.apple.news")])),
        ("buttonBar", Value::Array(vec!["com.apple.mobilesafari".into()])),
    ])
    .into_dictionary()
    .unwrap()
}

fn first_page(layout: &Dictionary) -> &Vec<Value> {
    layout.get("iconLists").unwrap().as_array().unwrap()[0].as_array().unwrap()
}

fn container(widget: &Value) -> Option<&str> {
    widget.as_dictionary()?.get("containerBundleIdentifier")?.as_string()
}

struct World {
    root: tempfile::TempDir,
    store: SimulatorHomeLayoutStore,
}

impl World {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let devices = root.path().join("devices");
        let store = SimulatorHomeLayoutStore::with_device_data_directory(
            root.path().join("trail"),
            Arc::new(move |udid| devices.join(udid)),
        );
        Self { root, store }
    }

    fn write_layout(&self) {
        let springboard = self.root.path().join("devices").join(UDID).join("Library/SpringBoard");
        std::fs::create_dir_all(&springboard).unwrap();
        for name in SimulatorHomeLayoutStore::LAYOUT_FILES {
            Value::Dictionary(layout()).to_file_binary(springboard.join(name)).unwrap();
        }
    }
}

#[test]
fn only_apples_widgets_go() {
    let (stripped, removed) = SimulatorHomeLayoutStore::stripping_apple_widgets(&layout());

    let first = first_page(&stripped);
    let apps: Vec<_> = first.iter().filter_map(Value::as_string).collect();
    assert_eq!(apps, ["com.apple.mobilecal", "com.apple.Preferences"]);
    let widgets: Vec<_> = first.iter().filter(|entry| entry.as_dictionary().is_some()).collect();
    assert_eq!(widgets.len(), 2);
    assert!(widgets.iter().any(|widget| container(widget) == Some("com.example.app")));
    assert!(stripped.get("today").unwrap().as_array().unwrap().is_empty());
    assert_eq!(removed, 5);
}

#[test]
fn a_stack_loses_only_apples_elements() {
    let (stripped, _) = SimulatorHomeLayoutStore::stripping_apple_widgets(&layout());

    let elements = first_page(&stripped)
        .iter()
        .find_map(|entry| entry.as_dictionary()?.get("elements")?.as_array())
        .unwrap();
    assert_eq!(elements.len(), 1);
    assert_eq!(container(&elements[0]), Some("com.example.app"));
}

#[test]
fn counting_sees_every_apple_widget() {
    assert_eq!(SimulatorHomeLayoutStore::apple_widget_count(&layout()), 5);
}

#[test]
fn a_clear_waits_for_the_boot_and_keeps_a_copy() {
    let world = World::new();
    world.write_layout();

    let requested = world.store.request(ClearAppleWidgets, UDID).unwrap();
    assert_eq!(requested.pending, Some(ClearAppleWidgets));
    assert_eq!(requested.apple_widgets, Some(5));
    assert_eq!(world.store.apple_widgets(UDID), Some(5));

    assert_eq!(world.store.apply_pending(UDID), Some(ClearAppleWidgets));
    let after = world.store.status(UDID);
    assert_eq!(after.apple_widgets, Some(0));
    assert_eq!(after.pending, None);
    assert!(after.can_restore);
}

#[test]
fn restore_puts_the_original_back() {
    let world = World::new();
    world.write_layout();
    world.store.request(ClearAppleWidgets, UDID).unwrap();
    world.store.apply_pending(UDID);

    world.store.request(Restore, UDID).unwrap();
    assert_eq!(world.store.apple_widgets(UDID), Some(0));
    assert_eq!(world.store.apply_pending(UDID), Some(Restore));

    let after = world.store.status(UDID);
    assert_eq!(after.apple_widgets, Some(5));
    assert!(!after.can_restore);
}

#[test]
fn a_change_taken_back_never_lands() {
    let world = World::new();
    world.write_layout();
    world.store.request(ClearAppleWidgets, UDID).unwrap();

    let status = world.store.cancel_pending(UDID).unwrap();

    assert_eq!(status.pending, None);
    assert_eq!(world.store.apply_pending(UDID), None);
    assert_eq!(world.store.apple_widgets(UDID), Some(5));
}

#[test]
fn a_second_clear_keeps_the_first_copy() {
    let world = World::new();
    world.write_layout();
    for change in [ClearAppleWidgets, ClearAppleWidgets, Restore] {
        world.store.request(change, UDID).unwrap();
        world.store.apply_pending(UDID);
    }

    assert_eq!(world.store.apple_widgets(UDID), Some(5));
}

#[test]
fn restoring_with_nothing_saved_is_refused() {
    let world = World::new();
    world.write_layout();

    assert!(world.store.request(Restore, UDID).is_err());
    assert_eq!(world.store.pending(UDID), None);
}

#[test]
fn no_layout_is_not_zero_widgets() {
    assert_eq!(World::new().store.status(UDID).apple_widgets, None);
}

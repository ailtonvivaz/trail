use std::path::Path;
use std::sync::Arc;

use trail_runtime::{
    DeviceFrameCornerRadii, DeviceFrameLayerRole, DevicePhysicalOrientation, HardwareButton, ScreenGeometry,
};

use super::support::*;
use crate::{IosDeviceFrameResolver, IosDeviceFrameResolving, IosDeviceFrameRotation};

fn responses(chrome: &str) -> [String; 3] {
    [
        r#"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-0":[{"udid":"SIM-1","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"}]}}"#.to_owned(),
        r#"{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","bundlePath":"/tmp/fake-device-type"}]}"#.to_owned(),
        format!(r#"{{"chromeIdentifier":"com.apple.dt.devicekit.chrome.{chrome}"}}"#),
    ]
}

struct Fixture {
    root: tempfile::TempDir,
    executor: Arc<FakeExecutor>,
    renderer: Arc<RecordingRenderer>,
    resolver: IosDeviceFrameResolver,
}

fn fixture(chrome: &str, manifest: &str, composite: (i64, i64)) -> Fixture {
    let root = tempfile::tempdir().expect("a root");
    write_manifest(root.path(), chrome, manifest);
    let executor = FakeExecutor::new(responses(chrome));
    let renderer = RecordingRenderer::new(size(composite.0, composite.1));
    let resolver = IosDeviceFrameResolver::for_simulator("SIM-1", "/test/xcrun", executor.clone())
        .chrome_root(root.path())
        .renderer(renderer.clone());
    Fixture { root, executor, renderer, resolver }
}

fn portrait(width: f64, height: f64, scale: f64) -> ScreenGeometry {
    geometry(width, height, scale, DevicePhysicalOrientation::Portrait)
}

fn radii(radius: f64) -> DeviceFrameCornerRadii {
    DeviceFrameCornerRadii::new(radius, radius, radius, radius).expect("radii")
}

const PHONE11: &str = r#"{
  "identifier": "com.apple.dt.devicekit.chrome.phone11",
  "images": { "composite": "PhoneComposite" },
  "paths": { "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 } }
}"#;

/// The eight edge and corner pieces, with `sizing` points of bezel and optional extra members.
fn nine_slice(sizing: u32, radius: u32, composite: bool, extra_images: &str, inputs: &str) -> String {
    let composite = if composite { r#""composite": "PhoneComposite","# } else { "" };
    format!(
        r#"{{
          "images": {{
            {composite}
            "topLeft": "TL", "top": "Top", "topRight": "TR", "right": "Right",
            "bottomRight": "BR", "bottom": "Bottom", "bottomLeft": "BL", "left": "Left",
            "sizing": {{ "leftWidth": {sizing}, "rightWidth": {sizing}, "topHeight": {sizing}, "bottomHeight": {sizing} }}
            {extra_images}
          }},
          "inputs": [{inputs}],
          "paths": {{ "simpleOutsideBorder": {{ "cornerRadiusX": {radius}, "cornerRadiusY": {radius} }} }}
        }}"#
    )
}

const PADDING: &str = r#", "devicePadding": { "top": 0, "left": 9, "bottom": 0, "right": 9 }"#;

#[tokio::test]
async fn resolves_one_composite_shell_preserves_geometry_and_memoizes_it() {
    let fixture = fixture("phone11", PHONE11, (872, 1816));
    let geometry = portrait(402.0, 874.0, 3.0);

    let (first, second) = tokio::join!(fixture.resolver.resolve(&geometry), fixture.resolver.resolve(&geometry));
    let (first, second) = (first.expect("first"), second.expect("second"));

    assert_eq!(first, second);
    let frame = first.expect("a frame");
    assert_eq!(frame.screen_geometry, geometry);
    assert_eq!(frame.frame_size, size(872, 1816));
    assert_eq!(frame.display_rect, rect(34.0, 34.0, 804.0, 1748.0));
    assert_eq!(frame.corner_radii, radii(126.0));
    assert_eq!(frame.layers.len(), 1);
    assert_eq!(frame.layers[0].role, DeviceFrameLayerRole::ShellUnderlay);
    assert_eq!(frame.layers[0].mask_polarity, None);
    assert_eq!(frame.layers[0].destination_rect, rect(0.0, 0.0, 872.0, 1816.0));
    assert!(!frame.source_revision.contains(&fixture.root.path().display().to_string()));
    // devices, devicetypes, profile, capabilities (panel radii are looked up even without a lit
    // panel).
    assert_eq!(fixture.executor.command_count(), 4);
    let recorded = fixture.renderer.recorded();
    assert_eq!(recorded.rendered_names, ["PhoneComposite"]);
    assert_eq!(recorded.rotations.len(), 1);
    assert_eq!(recorded.compositions.len(), 0);
}

#[tokio::test]
async fn insets_the_body_by_the_device_padding_and_draws_under_body_buttons_first() {
    let inputs = r#"
        { "image": "Under", "onTop": false, "anchor": "left", "align": "leading",
          "offsets": { "normal": { "x": 8, "y": 40 } } },
        { "image": "Over", "onTop": true, "anchor": "right", "align": "leading",
          "offsets": { "normal": { "x": -8, "y": 60 } } }"#;
    let fixture = fixture("phone13", &nine_slice(17, 40, false, PADDING, inputs), (1, 1));

    let frame = fixture.resolver.resolve(&portrait(100.0, 200.0, 2.0)).await.expect("resolved").expect("a frame");

    // 200 x 400 screen + 34 px bezel per side + 18 px of padding left and right.
    assert_eq!(frame.frame_size, size(304, 468));
    assert_eq!(frame.display_rect, rect(52.0, 34.0, 200.0, 400.0));
    // The screen is 34 px inside the body, the outer radius is 80 px.
    assert_eq!(frame.corner_radii, radii(46.0));
    let recorded = fixture.renderer.recorded();
    assert_eq!(recorded.compositions.len(), 2);
    // The case alone first: it tiles the frame minus the padding, its top-left corner past it.
    let case = &recorded.compositions[0].pieces;
    assert_eq!(case.len(), 8);
    assert_eq!((case[4].destination_rect.x, case[4].destination_rect.y), (18.0, 0.0));
    // Then the buttons around it: the under-body one first, anchored to the whole frame, the case
    // over it, the over-body one last.
    let pieces = &recorded.compositions[1].pieces;
    assert_eq!(pieces.len(), 3);
    assert_eq!(pieces[0].raster.png, b"png-Under");
    assert_eq!(pieces[0].destination_rect, rect(16.0, 80.0, 8.0, 8.0));
    assert_eq!(pieces[1].raster.png, b"nine-304x468");
    assert_eq!(pieces[2].raster.png, b"png-Over");
    assert_eq!(pieces[2].destination_rect, rect(280.0, 120.0, 8.0, 8.0));
}

#[tokio::test]
async fn a_pressable_button_keeps_its_cap_apart_never_baked_into_the_shell() {
    let inputs = r#"
        { "name": "volume-up", "type": "button", "image": "Vol", "imageDown": "VolDn",
          "onTop": false, "anchor": "left", "align": "leading",
          "offsets": { "normal": { "x": 8, "y": 40 }, "rollover": { "x": 3, "y": 40 } } }"#;
    let fixture = fixture("phone13", &nine_slice(17, 40, false, PADDING, inputs), (1, 1));

    let frame = fixture.resolver.resolve(&portrait(100.0, 200.0, 2.0)).await.expect("resolved").expect("a frame");

    // Only the case is composed: the cap is not part of the shell.
    assert_eq!(fixture.renderer.recorded().compositions.len(), 1);
    let button = frame.buttons.first().expect("a button");
    assert_eq!(button.button, HardwareButton::VolumeUp);
    let artwork = button.artwork.as_ref().expect("artwork");
    assert_eq!(artwork.rest_rect, rect(16.0, 80.0, 8.0, 8.0));
    assert_eq!(artwork.revealed_rect, rect(6.0, 80.0, 8.0, 8.0));
    assert_eq!(artwork.image.data, b"png-Vol");
    assert_eq!(artwork.pressed_image.as_ref().map(|image| image.data.as_slice()), Some(&b"png-VolDn"[..]));
    // The recording renderer reads no pixels, so it has no well to give.
    assert_eq!(artwork.well, None);
}

#[tokio::test]
async fn falls_back_to_the_nine_slice_when_the_composite_was_drawn_for_another_aspect() {
    let fixture = fixture("phone12", &nine_slice(18, 80, true, "", ""), (948, 1980));

    // 474 x 990 pt composite (the 17 Pro Max's) around a 420 x 912 pt screen (the Air's): the
    // centred screen would sit 27 pt from the sides and 39 pt from the top and bottom.
    let frame = fixture.resolver.resolve(&portrait(420.0, 912.0, 2.0)).await.expect("resolved").expect("a frame");

    assert_eq!(frame.frame_size, size(912, 1896));
    assert_eq!(frame.display_rect, rect(36.0, 36.0, 840.0, 1824.0));
    assert_eq!(fixture.renderer.recorded().compositions.len(), 1);
}

#[tokio::test]
async fn keeps_an_evenly_framed_composite_even_when_the_chrome_also_ships_a_nine_slice() {
    let fixture = fixture("phone12", &nine_slice(18, 80, true, "", ""), (948, 1980));

    // The 17 Pro Max's own screen: 17 pt of bezel on every side.
    let frame = fixture.resolver.resolve(&portrait(440.0, 956.0, 2.0)).await.expect("resolved").expect("a frame");

    assert_eq!(frame.frame_size, size(948, 1980));
    assert_eq!(fixture.renderer.recorded().compositions.len(), 0);
}

#[tokio::test]
async fn sets_a_composite_inside_the_device_padding_so_a_slid_out_button_lies_past_the_case() {
    // The 17 Pro's phone11: a composite that is the body alone, 9 pt of padding left and right.
    let manifest = r#"{
      "images": { "composite": "PhoneComposite",
                  "devicePadding": { "top": 0, "left": 9, "bottom": 0, "right": 9 } },
      "inputs": [
        { "name": "power", "type": "button", "image": "Power", "onTop": false, "anchor": "right",
          "align": "leading",
          "offsets": { "normal": { "x": -8, "y": 262 }, "rollover": { "x": -3, "y": 262 } } }
      ],
      "paths": { "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 } }
    }"#;
    let fixture = fixture("phone11", manifest, (872, 1816));

    let frame = fixture.resolver.resolve(&portrait(402.0, 874.0, 3.0)).await.expect("resolved").expect("a frame");

    assert_eq!(frame.frame_size, size(908, 1816));
    assert_eq!(frame.display_rect, rect(52.0, 34.0, 804.0, 1748.0));
    let recorded = fixture.renderer.recorded();
    assert_eq!(recorded.compositions.len(), 1);
    let destinations: Vec<_> = recorded.compositions[0].pieces.iter().map(|piece| piece.destination_rect).collect();
    assert_eq!(destinations, [rect(18.0, 0.0, 872.0, 1816.0)]);
    // The case ends at 890; slid out, the cap reaches past it into the padding.
    let artwork = frame.buttons.first().and_then(|button| button.artwork.as_ref()).expect("artwork");
    assert!(artwork.revealed_rect.x + artwork.revealed_rect.width > 890.0);
}

#[tokio::test]
async fn uses_the_nine_slice_when_there_is_no_composite() {
    let fixture = fixture("phone13", &nine_slice(17, 40, false, "", ""), (1, 1));

    let frame = fixture.resolver.resolve(&portrait(100.0, 200.0, 2.0)).await.expect("resolved").expect("a frame");

    assert_eq!(frame.frame_size, size(268, 468));
    assert_eq!(frame.display_rect, rect(34.0, 34.0, 200.0, 400.0));
    assert_eq!(frame.layers[0].role, DeviceFrameLayerRole::ShellUnderlay);
    assert_eq!(frame.layers[0].pixel_size, frame.frame_size);
    let recorded = fixture.renderer.recorded();
    assert_eq!(recorded.compositions.len(), 1);
    assert_eq!(recorded.compositions[0].pieces.len(), 8);
    let mut names = recorded.rendered_names.clone();
    names.sort();
    assert_eq!(names, ["BL", "BR", "Bottom", "Left", "Right", "TL", "TR", "Top"]);
}

#[tokio::test]
async fn rotates_the_shell_with_the_live_landscape_geometry() {
    let fixture = fixture("phone11", PHONE11, (872, 1816));
    let geometry = geometry(874.0, 402.0, 3.0, DevicePhysicalOrientation::LandscapeLeft);

    let frame = fixture.resolver.resolve(&geometry).await.expect("resolved").expect("a frame");

    assert_eq!(frame.screen_geometry, geometry);
    assert_eq!(frame.frame_size, size(1816, 872));
    assert_eq!(frame.display_rect, rect(34.0, 34.0, 1748.0, 804.0));
    assert!(frame.source_revision.ends_with("counterclockwise"));
    assert_eq!(fixture.renderer.recorded().rotations.last(), Some(&IosDeviceFrameRotation::Counterclockwise));
}

#[tokio::test]
async fn answers_nothing_for_incomplete_artwork_and_looks_again_at_the_next_request() {
    let fixture = fixture("phone13", r#"{ "images": { "topLeft": "TL" } }"#, (1, 1));
    let geometry = portrait(100.0, 200.0, 2.0);

    assert_eq!(fixture.resolver.resolve(&geometry).await.expect("resolved"), None);
    assert!(fixture.renderer.recorded().rendered_names.is_empty());

    let before = fixture.executor.command_count();
    fixture.executor.push(responses("phone13"));
    assert_eq!(fixture.resolver.resolve(&geometry).await.expect("resolved"), None);
    assert!(fixture.executor.command_count() > before);
}

#[test]
fn the_chrome_root_is_read_without_dot_parts() {
    assert_eq!(
        crate::chrome_source::standardized(Path::new("/Users/dev/./a/../Chrome")),
        Path::new("/Users/dev/Chrome")
    );
}

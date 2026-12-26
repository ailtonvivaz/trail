use std::path::Path;
use std::sync::Arc;

use trail_runtime::{DeviceFrameCornerRadii, DevicePhysicalOrientation, DevicePosture, ScreenDisplay, ScreenGeometry};

use super::support::*;
use crate::error::FrameResult;
use crate::{
    DeviceFrameNativeRadii, FoundationIosDeviceKitPlistReader, IosDeviceFrameNineSliceComposition,
    IosDeviceFrameRaster, IosDeviceFrameRendering, IosDeviceFrameResolver, IosDeviceFrameResolving,
    IosDeviceFrameRotation, IosDeviceKitPlistReading,
};

/// Returns an oversized composite for any artwork so the lit panel's geometry always fits.
struct PanelRenderer;

impl IosDeviceFrameRendering for PanelRenderer {
    fn render_pdf(&self, path: &Path, _scale: f64) -> FrameResult<IosDeviceFrameRaster> {
        Ok(IosDeviceFrameRaster { png: format!("png-{}", stem(path)).into_bytes(), pixel_size: size(2_000, 3_000) })
    }

    fn compose_nine_slice(
        &self,
        composition: &IosDeviceFrameNineSliceComposition,
    ) -> FrameResult<IosDeviceFrameRaster> {
        Ok(IosDeviceFrameRaster { png: b"nine".to_vec(), pixel_size: composition.frame_size })
    }

    fn rotate(
        &self,
        raster: &IosDeviceFrameRaster,
        rotation: IosDeviceFrameRotation,
    ) -> FrameResult<IosDeviceFrameRaster> {
        Ok(turned(raster, rotation))
    }
}

const FAKE_CAPABILITIES: &str = r#"{"capabilities":{"displays":[
  {"screenID":1,"chromeIdentifier":"com.apple.dt.devicekit.chrome.phone15",
   "cornerRadiusUL":8,"cornerRadiusUR":59,"cornerRadiusLR":59,"cornerRadiusLL":8},
  {"screenID":3,"chromeIdentifier":"com.apple.dt.devicekit.chrome.phone14",
   "cornerRadiusUL":55,"cornerRadiusUR":55,"cornerRadiusLR":55,"cornerRadiusLL":55},
  {"screenID":2,"displayName":"TVOut"}
]}}"#;

fn duo_responses(capabilities: &str) -> [String; 4] {
    [
        r#"{"devices":{"rt":[{"udid":"SIM-1","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"}]}}"#.to_owned(),
        r#"{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-Duo","bundlePath":"/tmp/fake-duo"}]}"#.to_owned(),
        r#"{"chromeIdentifier":"com.apple.dt.devicekit.chrome.phone15"}"#.to_owned(),
        capabilities.to_owned(),
    ]
}

fn write_composite_manifest(root: &Path, chrome: &str) {
    write_manifest(
        root,
        chrome,
        r#"{"images":{"composite":"PhoneComposite"},
            "paths":{"simpleOutsideBorder":{"cornerRadiusX":80,"cornerRadiusY":80}}}"#,
    );
}

fn resolver(root: &Path, executor: Arc<FakeExecutor>) -> IosDeviceFrameResolver {
    IosDeviceFrameResolver::for_simulator("SIM-1", "/test/xcrun", executor)
        .chrome_root(root)
        .renderer(Arc::new(PanelRenderer))
}

fn panel(screen: i64, posture: DevicePosture, width: f64, height: f64, rotation: i64) -> ScreenGeometry {
    ScreenGeometry::new(
        rect(0.0, 0.0, width, height),
        None,
        3.0,
        Some(DevicePhysicalOrientation::Portrait),
        Some(ScreenDisplay::new(screen, 2, Some(posture), size(1_398, 2_034), rotation).expect("a display")),
        None,
    )
    .expect("a geometry")
}

fn corners(top_left: f64, top_right: f64, bottom_right: f64, bottom_left: f64) -> DeviceFrameCornerRadii {
    DeviceFrameCornerRadii::new(top_left, top_right, bottom_right, bottom_left).expect("radii")
}

#[test]
fn radii_turn_clockwise_with_the_content_rotation_and_scale_to_frame_pixels() {
    let native = DeviceFrameNativeRadii { upper_left: 1.0, upper_right: 2.0, lower_right: 3.0, lower_left: 4.0 };
    let expected = [(1.0, 2.0, 3.0, 4.0), (4.0, 1.0, 2.0, 3.0), (3.0, 4.0, 1.0, 2.0), (2.0, 3.0, 4.0, 1.0)];
    for (turns, (a, b, c, d)) in (0..).zip(expected) {
        let radii = native.upright_corner_radii(turns, 2.0).expect("radii");
        assert_eq!(radii, corners(a * 2.0, b * 2.0, c * 2.0, d * 2.0), "quarter turns: {turns}");
    }
    assert_eq!(
        native.upright_corner_radii(5, 1.0).expect("radii"),
        native.upright_corner_radii(1, 1.0).expect("radii")
    );
}

#[tokio::test]
async fn a_folded_cover_uses_its_own_chrome_and_radii_and_unfolding_swaps_the_frame() {
    let root = tempfile::tempdir().expect("a root");
    write_composite_manifest(root.path(), "phone14");
    write_composite_manifest(root.path(), "phone15");
    let executor = FakeExecutor::new(duo_responses(FAKE_CAPABILITIES));
    let resolver = resolver(root.path(), executor.clone());

    let cover = resolver.resolve(&panel(1, DevicePosture::Folded, 466.0, 678.0, 0)).await.expect("cover");
    let inner = resolver.resolve(&panel(3, DevicePosture::Unfolded, 678.0, 466.0, 1)).await.expect("inner");
    let (cover, inner) = (cover.expect("a cover"), inner.expect("an inner frame"));

    assert_eq!(cover.corner_radii, corners(16.0, 118.0, 118.0, 16.0));
    assert!(cover.source_revision.starts_with("devicekit-com.apple.dt.devicekit.chrome.phone15-display1-"));
    assert_eq!(inner.corner_radii, corners(110.0, 110.0, 110.0, 110.0));
    assert!(inner.source_revision.starts_with("devicekit-com.apple.dt.devicekit.chrome.phone14-display3-"));
    assert_ne!(cover.source_revision, inner.source_revision);
    // devices, devicetypes, profile, capabilities: the plist is read once for both panels.
    assert_eq!(executor.command_count(), 4);
}

#[tokio::test]
async fn before_a_panel_is_known_the_shell_takes_the_default_chromes_panel_radii() {
    let root = tempfile::tempdir().expect("a root");
    write_composite_manifest(root.path(), "phone15");
    let resolver = resolver(root.path(), FakeExecutor::new(duo_responses(FAKE_CAPABILITIES)));
    // A cached shell while the device boots or the mirror connects: no display yet.
    let geometry = ScreenGeometry::new(
        rect(0.0, 0.0, 466.0, 678.0),
        None,
        3.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .expect("a geometry");

    let shell = resolver.resolve(&geometry).await.expect("resolved").expect("a shell");

    // The cover's own corners (square on the hinge side), not one radius for all four.
    assert_eq!(shell.corner_radii, corners(16.0, 118.0, 118.0, 16.0));
}

#[tokio::test]
async fn without_per_corner_radii_the_chrome_derivation_applies() {
    let root = tempfile::tempdir().expect("a root");
    write_composite_manifest(root.path(), "phone15");
    let capabilities =
        r#"{"capabilities":{"displays":[{"screenID":1,"chromeIdentifier":"com.apple.dt.devicekit.chrome.phone15"}]}}"#;
    let resolver = resolver(root.path(), FakeExecutor::new(duo_responses(capabilities)));

    let frame = resolver.resolve(&panel(1, DevicePosture::Folded, 466.0, 678.0, 0)).await.expect("resolved");

    // 80 pt * 2 - inset ((2000 - 932) / 2 = 534) clamps to zero on this oversized fake art.
    assert_eq!(frame.expect("a frame").corner_radii, corners(0.0, 0.0, 0.0, 0.0));
}

#[tokio::test]
async fn the_installed_duo_cover_resolves_its_asymmetric_radii() {
    let capabilities = Path::new(
        "/Library/Developer/CoreSimulator/Profiles/DeviceTypes/iPhone Duo.simdevicetype/Contents/Resources/capabilities.plist",
    );
    let chrome = Path::new("/Library/Developer/DeviceKit/Chrome/phone15.devicechrome");
    if !capabilities.exists() || !chrome.exists() {
        return;
    }
    let Some(json) =
        FoundationIosDeviceKitPlistReader.json(capabilities, "DeviceKit capabilities").await.expect("read")
    else {
        return;
    };
    let json = String::from_utf8(json).expect("text");
    let resolver =
        IosDeviceFrameResolver::for_simulator("SIM-1", "/test/xcrun", FakeExecutor::new(duo_responses(&json)))
            .renderer(Arc::new(PanelRenderer));

    let frame = resolver.resolve(&panel(1, DevicePosture::Folded, 466.0, 678.0, 0)).await.expect("resolved");

    assert_eq!(frame.expect("a frame").corner_radii, corners(16.0, 118.0, 118.0, 16.0));
}

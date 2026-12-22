use std::path::Path;
use std::sync::Arc;

use trail_runtime::{DevicePhysicalOrientation, HardwareButton, PlatformDeviceFrame};

use super::model_source::write_bundle;
use super::support::*;
use crate::error::FrameResult;
use crate::{
    IosDeviceFrameNineSliceComposition, IosDeviceFrameRaster, IosDeviceFrameRendering, IosDeviceFrameResolver,
    IosDeviceFrameResolving, IosDeviceFrameRotation, IosModelDeviceTypeSource,
};

const MANIFEST: &str = r#"{
  "identifier": "com.apple.dt.devicekit.chrome.phone11",
  "images": { "composite": "PhoneComposite",
              "devicePadding": { "top": 0, "left": 9, "bottom": 0, "right": 9 } },
  "inputs": [
    { "name": "volume-up", "type": "button", "image": "Vol", "imageDown": "VolDn",
      "onTop": false, "anchor": "left", "align": "leading", "usagePage": 12, "usage": 233,
      "offsets": { "normal": { "x": 8, "y": 40 }, "rollover": { "x": 3, "y": 40 } } }
  ],
  "paths": { "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 } }
}"#;

/// Renders every PDF as a small stand-in; the composite is the size the 402x874 screen needs.
struct FixtureRenderer;

impl IosDeviceFrameRendering for FixtureRenderer {
    fn render_pdf(&self, path: &Path, _scale: f64) -> FrameResult<IosDeviceFrameRaster> {
        let name = stem(path);
        let pixel_size = if name == "PhoneComposite" { size(872, 1816) } else { size(8, 8) };
        Ok(IosDeviceFrameRaster { png: format!("png-{name}").into_bytes(), pixel_size })
    }

    fn compose_nine_slice(
        &self,
        composition: &IosDeviceFrameNineSliceComposition,
    ) -> FrameResult<IosDeviceFrameRaster> {
        Ok(IosDeviceFrameRaster { png: b"composed".to_vec(), pixel_size: composition.frame_size })
    }

    fn rotate(
        &self,
        raster: &IosDeviceFrameRaster,
        _rotation: IosDeviceFrameRotation,
    ) -> FrameResult<IosDeviceFrameRaster> {
        Ok(raster.clone())
    }
}

fn resolver(pressable: bool) -> (tempfile::TempDir, IosDeviceFrameResolver) {
    let root = tempfile::tempdir().expect("a root");
    write_bundle("iPhone 17 Pro.simdevicetype", "iPhone18,1", "phone11", root.path());
    let chrome_root = root.path().join("Chrome");
    write_manifest(&chrome_root, "phone11", MANIFEST);
    let source = IosModelDeviceTypeSource::with_directories("iPhone18,1", vec![root.path().to_path_buf()]);
    let resolver = IosDeviceFrameResolver::new("PHYSICAL-1", Arc::new(source))
        .pressable_buttons(pressable)
        .chrome_root(&chrome_root)
        .renderer(Arc::new(FixtureRenderer));
    (root, resolver)
}

async fn frame(pressable: bool) -> PlatformDeviceFrame {
    let (_root, resolver) = resolver(pressable);
    let geometry = geometry(402.0, 874.0, 3.0, DevicePhysicalOrientation::Portrait);
    resolver.resolve(&geometry).await.expect("resolved").expect("a frame")
}

#[tokio::test]
async fn a_source_that_presses_keeps_the_button_as_artwork_one_that_does_not_draws_it_into_the_shell() {
    let pressing = frame(true).await;
    let drawn = frame(false).await;

    let buttons: Vec<_> = pressing.buttons.iter().map(|button| button.button).collect();
    assert_eq!(buttons, [HardwareButton::VolumeUp]);
    assert!(drawn.buttons.is_empty());
}

#[tokio::test]
async fn without_pressable_buttons_no_hardware_button_usage_is_exposed() {
    let (_root, pressing) = resolver(true);
    let (_other, drawn) = resolver(false);

    assert_eq!(pressing.hardware_buttons(None).await.expect("usages").len(), 1);
    assert!(drawn.hardware_buttons(None).await.expect("usages").is_empty());
}

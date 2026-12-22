use std::path::Path;
use std::sync::Arc;

use trail_device::{DeviceDescriptor, DeviceTransport};
use trail_ios_frame::{
    IosDeviceFrameNineSliceComposition, IosDeviceFrameRaster, IosDeviceFrameRendering, IosDeviceFrameResolutionError,
    IosDeviceFrameRotation,
};
use trail_runtime::{ScreenPixelSize, ScreenRect};

use crate::descriptor_mapper::{IosDeviceDescriptorMapper, IosLockdownOutcome};
use crate::device_registry::IosPresentDevice;
use crate::frame_resolvers::IosDeviceFrameResolvers;
use crate::lockdown::IosLockdownValues;

const UDID: &str = "00008130-001A2B3C4D5E6F78";

const MANIFEST: &str = r#"{
  "identifier": "com.apple.dt.devicekit.chrome.phone11",
  "images": { "composite": "PhoneComposite" },
  "paths": { "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 } }
}"#;

const PROFILE: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>modelIdentifier</key><string>iPhone18,1</string>
<key>chromeIdentifier</key><string>com.apple.dt.devicekit.chrome.phone11</string>
</dict></plist>"#;

const CAPABILITIES: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>capabilities</key><dict><key>displays</key><array><dict>
<key>displayType</key><string>integrated</string>
<key>width</key><integer>1206</integer>
<key>height</key><integer>2622</integer>
<key>scale</key><integer>3</integer>
</dict></array></dict></dict></plist>"#;

struct StubRenderer;

impl IosDeviceFrameRendering for StubRenderer {
    fn render_pdf(&self, _: &Path, _: f64) -> Result<IosDeviceFrameRaster, IosDeviceFrameResolutionError> {
        let pixel_size = ScreenPixelSize::new(872, 1816).unwrap();
        Ok(IosDeviceFrameRaster { png: b"png".to_vec(), pixel_size })
    }

    fn compose_nine_slice(
        &self,
        composition: &IosDeviceFrameNineSliceComposition,
    ) -> Result<IosDeviceFrameRaster, IosDeviceFrameResolutionError> {
        Ok(IosDeviceFrameRaster { png: b"composed".to_vec(), pixel_size: composition.frame_size })
    }

    fn rotate(
        &self,
        raster: &IosDeviceFrameRaster,
        _: IosDeviceFrameRotation,
    ) -> Result<IosDeviceFrameRaster, IosDeviceFrameResolutionError> {
        Ok(raster.clone())
    }
}

/// A DeviceTypes directory and a chrome root on disk, with a renderer that needs no real PDFs.
fn fixture() -> (tempfile::TempDir, IosDeviceFrameResolvers) {
    let root = tempfile::tempdir().unwrap();
    let bundle = root.path().join("DeviceTypes/iPhone 17 Pro.simdevicetype/Contents/Resources");
    std::fs::create_dir_all(&bundle).unwrap();
    std::fs::write(bundle.join("profile.plist"), PROFILE).unwrap();
    std::fs::write(bundle.join("capabilities.plist"), CAPABILITIES).unwrap();
    let resources = root.path().join("Chrome/phone11.devicechrome/Contents/Resources");
    std::fs::create_dir_all(&resources).unwrap();
    std::fs::write(resources.join("chrome.json"), MANIFEST).unwrap();
    let resolvers = IosDeviceFrameResolvers::new(
        vec![root.path().join("DeviceTypes")],
        Some(root.path().join("Chrome")),
        Some(Arc::new(StubRenderer)),
    );
    (root, resolvers)
}

fn descriptor(model: &str) -> DeviceDescriptor {
    let values = IosLockdownValues {
        device_name: Some("Test iPhone".to_owned()),
        product_type: Some(model.to_owned()),
        product_version: Some("27.0".to_owned()),
        password_protected: Some(true),
        developer_mode_enabled: Some(true),
        ..IosLockdownValues::default()
    };
    let present = IosPresentDevice::new(UDID, vec![DeviceTransport::Usb], 1, None);
    IosDeviceDescriptorMapper::descriptor(&present, &IosLockdownOutcome::Values(values), None, false, false, 1).unwrap()
}

#[tokio::test]
async fn the_shell_of_a_model_with_a_chrome_is_drawn_without_a_session() {
    let (_root, resolvers) = fixture();
    let frame = resolvers.frame(&descriptor("iPhone18,1")).unwrap();

    let shell = frame.resolve_shell().await.unwrap().unwrap();

    assert_eq!(shell.frame_size, ScreenPixelSize::new(872, 1816).unwrap());
    assert_eq!(shell.display_rect, ScreenRect::new(34.0, 34.0, 804.0, 1748.0).unwrap());
    assert!(shell.buttons.is_empty());
}

#[tokio::test]
async fn an_unknown_model_has_no_frame_and_a_model_without_a_bundle_resolves_to_none() {
    let (_root, resolvers) = fixture();

    assert!(resolvers.frame(&descriptor("unknown")).is_none());
    let frame = resolvers.frame(&descriptor("iPhone99,9")).unwrap();
    assert!(frame.resolve_shell().await.unwrap().is_none());
}

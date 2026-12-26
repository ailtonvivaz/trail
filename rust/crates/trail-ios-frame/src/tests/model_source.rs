use std::path::Path;

use trail_runtime::ScreenPixelSize;

use super::support::{rect, size};
use crate::{IosDeviceTypeSource, IosModelDeviceTypeSource};

pub(super) fn write_bundle(name: &str, model: &str, chrome: &str, root: &Path) {
    let resources = root.join(name).join("Contents/Resources");
    std::fs::create_dir_all(&resources).expect("resources");
    let chrome = format!("com.apple.dt.devicekit.chrome.{chrome}");
    let profile = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
        <key>modelIdentifier</key><string>{model}</string>
        <key>chromeIdentifier</key><string>{chrome}</string>
        </dict></plist>"#
    );
    let capabilities = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
        <key>capabilities</key><dict><key>displays</key><array>
        <dict><key>displayType</key><string>integrated</string><key>width</key><integer>1206</integer>
        <key>height</key><integer>2622</integer><key>scale</key><integer>3</integer>
        <key>screenID</key><integer>1</integer><key>chromeIdentifier</key><string>{chrome}</string></dict>
        <dict><key>displayType</key><string>tvOut</string><key>width</key><integer>720</integer>
        <key>height</key><integer>480</integer><key>scale</key><integer>1</integer>
        <key>screenID</key><integer>2</integer></dict>
        </array></dict></dict></plist>"#
    );
    std::fs::write(resources.join("profile.plist"), profile).expect("a profile");
    std::fs::write(resources.join("capabilities.plist"), capabilities).expect("capabilities");
}

async fn bundle_name(model: &str, directory: &Path) -> Option<String> {
    let source = IosModelDeviceTypeSource::with_directories(model, vec![directory.to_path_buf()]);
    let bundle = source.device_type().await.expect("scanned")?;
    Some(bundle.bundle_path.file_name()?.to_string_lossy().into_owned())
}

#[tokio::test]
async fn picks_the_bundle_whose_model_identifier_equals_the_product_type() {
    let root = tempfile::tempdir().expect("a root");
    write_bundle("iPhone 16.simdevicetype", "iPhone17,3", "phone9", root.path());
    write_bundle("iPhone 17 Pro.simdevicetype", "iPhone18,1", "phone11", root.path());

    assert_eq!(bundle_name("iPhone18,1", root.path()).await.as_deref(), Some("iPhone 17 Pro.simdevicetype"));
}

#[tokio::test]
async fn no_bundle_for_the_model_is_no_device_type_and_case_matters() {
    let root = tempfile::tempdir().expect("a root");
    write_bundle("iPhone 17 Pro.simdevicetype", "iPhone18,1", "phone11", root.path());

    assert_eq!(bundle_name("iPhone99,9", root.path()).await, None);
    assert_eq!(bundle_name("iphone18,1", root.path()).await, None);
    assert_eq!(bundle_name("iPhone18,1", &root.path().join("missing")).await, None);
}

#[tokio::test]
async fn a_bundle_with_a_malformed_or_missing_profile_is_skipped() {
    let root = tempfile::tempdir().expect("a root");
    // Sorts before the good one, so the scan must get past it.
    let broken = root.path().join("A broken.simdevicetype/Contents/Resources");
    std::fs::create_dir_all(&broken).expect("resources");
    std::fs::write(broken.join("profile.plist"), "not a plist").expect("a file");
    std::fs::create_dir_all(root.path().join("B empty.simdevicetype")).expect("a folder");
    write_bundle("C iPhone.simdevicetype", "iPhone18,1", "phone11", root.path());

    assert_eq!(bundle_name("iPhone18,1", root.path()).await.as_deref(), Some("C iPhone.simdevicetype"));
}

#[tokio::test]
async fn the_upright_shell_geometry_comes_from_the_first_integrated_display() {
    let root = tempfile::tempdir().expect("a root");
    write_bundle("iPhone 17 Pro.simdevicetype", "iPhone18,1", "phone11", root.path());
    let source = IosModelDeviceTypeSource::with_directories("iPhone18,1", vec![root.path().to_path_buf()]);

    let geometry = source.portrait_screen_geometry().await.expect("read").expect("a geometry");

    let pixels: ScreenPixelSize = size(1206, 2622);
    assert_eq!(geometry.pixel_size, Some(pixels));
    assert_eq!(geometry.scale, 3.0);
    assert_eq!(geometry.viewport_in_screen_points, rect(0.0, 0.0, 402.0, 874.0));
}

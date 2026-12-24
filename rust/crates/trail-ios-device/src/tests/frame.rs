//! The device frame a Session connection resolves from the live screen geometry.

use std::path::Path;
use std::sync::Arc;

use trail_base::{ContinuousRuntimeClock, DeviceId, DeviceNamespace};
use trail_device::DeviceTransport;
use trail_ios_device_contracts::{IosDeviceDisplayGeometry, IosDeviceGeneration, IosDeviceMediaMarker};
use trail_ios_device_link::{IosDeviceDescriptorMapper, IosDeviceFrameResolvers, IosLockdownOutcome, IosPresentDevice};
use trail_ios_device_stream::{IosDeviceScreenStreamHub, IosDeviceScreenStreamHubOptions};
use trail_ios_frame::{
    IosDeviceFrameNineSliceComposition, IosDeviceFrameRaster, IosDeviceFrameRendering, IosDeviceFrameResolutionError,
    IosDeviceFrameResolving, IosDeviceFrameRotation,
};
use trail_ios_shared::IosSignalBroadcast;
use trail_runtime::{
    DeviceFrameOutputConnection as _, DeviceSessionConnection as _, ScreenOutputConnection as _, ScreenPixelSize,
};

use super::fake_generation::FakeGeneration;
use super::fakes::{PHONE, ready_values};
use crate::{IosDeviceSessionConnection, IosDeviceSessionParts};

const MANIFEST: &str = r#"{
  "identifier": "com.apple.dt.devicekit.chrome.phone11",
  "images": { "composite": "PhoneComposite" },
  "paths": { "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 } }
}"#;

type Rendered = Result<IosDeviceFrameRaster, IosDeviceFrameResolutionError>;

fn frame_size() -> ScreenPixelSize {
    ScreenPixelSize::new(872, 1816).unwrap()
}

struct StubRenderer;

impl IosDeviceFrameRendering for StubRenderer {
    fn render_pdf(&self, _path: &Path, _scale: f64) -> Rendered {
        Ok(IosDeviceFrameRaster { png: b"png".to_vec(), pixel_size: frame_size() })
    }

    fn compose_nine_slice(&self, composition: &IosDeviceFrameNineSliceComposition) -> Rendered {
        Ok(IosDeviceFrameRaster { png: b"composed".to_vec(), pixel_size: composition.frame_size })
    }

    fn rotate(&self, raster: &IosDeviceFrameRaster, _rotation: IosDeviceFrameRotation) -> Rendered {
        Ok(raster.clone())
    }
}

fn dictionary(entries: Vec<(&str, plist::Value)>) -> plist::Value {
    plist::Value::Dictionary(entries.into_iter().map(|(key, value)| (key.to_owned(), value)).collect())
}

/// A DeviceTypes directory and a chrome root on disk.
fn fixture() -> (tempfile::TempDir, IosDeviceFrameResolvers) {
    let root = tempfile::tempdir().unwrap();
    let bundle = root.path().join("DeviceTypes/iPhone 17 Pro.simdevicetype/Contents/Resources");
    std::fs::create_dir_all(&bundle).unwrap();
    let profile = dictionary(vec![
        ("modelIdentifier", "iPhone18,1".into()),
        ("chromeIdentifier", "com.apple.dt.devicekit.chrome.phone11".into()),
    ]);
    let display = dictionary(vec![
        ("displayType", "integrated".into()),
        ("width", plist::Value::Integer(1206.into())),
        ("height", plist::Value::Integer(2622.into())),
        ("scale", plist::Value::Integer(3.into())),
    ]);
    let capabilities =
        dictionary(vec![("capabilities", dictionary(vec![("displays", plist::Value::Array(vec![display]))]))]);
    plist::to_file_xml(bundle.join("profile.plist"), &profile).unwrap();
    plist::to_file_xml(bundle.join("capabilities.plist"), &capabilities).unwrap();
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

fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, PHONE).unwrap()
}

fn connection(resolver: Option<Arc<dyn IosDeviceFrameResolving>>) -> Arc<IosDeviceSessionConnection> {
    let generation: Arc<dyn IosDeviceGeneration> = FakeGeneration::new();
    let geometry_source = generation.clone();
    let screen_stream = IosDeviceScreenStreamHub::new(
        generation.clone(),
        device_id(),
        Arc::new(IosDeviceMediaMarker::new(None, PHONE)),
        Arc::new(move || {
            let generation = geometry_source.clone();
            Box::pin(async move { IosDeviceDisplayGeometry::resolve(generation.as_ref(), &device_id()).await })
        }),
        IosDeviceScreenStreamHubOptions { clock: ContinuousRuntimeClock::shared(), ..Default::default() },
    );
    let mut parts = IosDeviceSessionParts::new(
        device_id(),
        PHONE.to_owned(),
        generation,
        Arc::new(IosSignalBroadcast::new()),
        screen_stream,
    );
    parts.device_frame_resolver = resolver;
    IosDeviceSessionConnection::new(parts)
}

#[tokio::test]
async fn a_session_connection_resolves_its_frame_from_the_live_screen_geometry() {
    let (_root, resolvers) = fixture();
    let present = IosPresentDevice::new(PHONE, vec![DeviceTransport::Usb], 1, None);
    let descriptor = IosDeviceDescriptorMapper::descriptor(
        &present,
        &IosLockdownOutcome::Values(ready_values()),
        None,
        false,
        false,
        1,
    )
    .unwrap();
    let physical = resolvers.frame(&descriptor).unwrap();
    let connection = connection(Some(physical.resolver.clone()));

    let frame = connection.resolve_device_frame().await.unwrap().unwrap();

    assert_eq!(frame.screen_geometry, connection.screen_geometry().await.unwrap());
    assert_eq!(frame.frame_size, frame_size());
    connection.shutdown().await;
}

#[tokio::test]
async fn a_connection_without_a_frame_resolver_answers_nothing() {
    let connection = connection(None);
    assert!(connection.resolve_device_frame().await.unwrap().is_none());
    connection.shutdown().await;
}

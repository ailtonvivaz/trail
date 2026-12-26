//! A foldable's 3D model over the operations: the descriptor, then a chunk with its range headers.

use std::collections::HashMap;
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, DeviceNamespace};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_operations::{OperationBody, OperationReply, OperationRequest, OperationServices, OperationTable};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::{
    DaemonDeviceModelFile, DaemonDeviceModelFormat, DaemonDeviceModelKind, DaemonDeviceModelSource,
};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceFoldState, DeviceObservedState, DevicePose};
use trail_runtime::DevicePosture;
use trail_session::testing::{FakeFoldFixture, FakeIdGenerator, FakeSessionAdapter};

use crate::support::client;

struct Source(std::path::PathBuf);

#[async_trait]
impl DaemonDeviceModelSource for Source {
    async fn model_file(&self, _: &DeviceId, _: Option<&str>, _: &DeviceFoldState) -> Option<DaemonDeviceModelFile> {
        Some(DaemonDeviceModelFile {
            path: self.0.clone(),
            kind: DaemonDeviceModelKind::Foldable3d,
            format: DaemonDeviceModelFormat::Usdz,
            source_description: "xcode-17A1:SharedFrameworks/Fake/V68.usdz".to_owned(),
            variants: vec!["Dark".to_owned(), "Light".to_owned()],
        })
    }
}

#[tokio::test]
async fn the_descriptor_and_a_chunk_carry_the_range_headers() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("V68.usdz");
    let contents: Vec<u8> = (0..3_000_u32).map(|index| (index.wrapping_mul(31).wrapping_add(7)) as u8).collect();
    std::fs::write(&path, &contents).unwrap();

    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "model-fixture").unwrap();
    let mut device = DeviceDescriptorInit::new(device_id.clone(), "Duo", "iOS Test", DeviceObservedState::Started, 1);
    device.boot_identity = Some("model-boot".to_owned());
    let unfolded = DeviceFoldState::new(DevicePosture::Unfolded, Some(180.0), 1, 2, None, DevicePose::ALL).unwrap();
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-device-model",
        DeviceNamespace::IosSimulator,
        vec![DeviceDescriptor::new(device).unwrap()],
        None,
        None,
        Some(Arc::new(FakeFoldFixture::new(unfolded, |_, current| Ok(current.clone())))),
    ));
    let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-device-model", vec![adapter]);
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let mut configuration =
        DaemonApplicationConfiguration::new(runtime, directory.path().join("data"), directory.path().join("cache"));
    configuration.device_model_source = Arc::new(Source(path));
    let application = DaemonApplication::new(configuration);
    let table = OperationTable::new(OperationServices { application: application.clone(), remote_access: None });
    let ask = async |operation: &str, extra: Value| {
        let mut body = client(extra);
        body["deviceId"] = json!(device_id.to_string());
        let request = OperationRequest {
            path: HashMap::new(),
            query: HashMap::new(),
            body: body.to_string().into_bytes(),
            correlation_id: "corr-device-model".to_owned(),
            protocol_version: ProtocolVersion::CURRENT,
            client_name: None,
            through_remote: false,
        };
        table.serve(operation, request).expect("the daemon serves this operation").await.unwrap()
    };

    let descriptor = match ask("resolveDeviceModel", json!({})).await {
        OperationReply { status: 200, body: OperationBody::Json(body), .. } => body,
        other => panic!("expected a JSON body, got {other:?}"),
    };
    assert_eq!(descriptor["byteCount"], 3_000);
    let sha256 = descriptor["sha256"].as_str().unwrap().to_owned();

    let chunk = ask("readDeviceModelAsset", json!({ "sha256": sha256, "offset": 1_000, "length": 4_000 })).await;
    let header = |name: &str| {
        chunk.headers.iter().find(|(header, _)| header.eq_ignore_ascii_case(name)).map(|(_, value)| value.as_str())
    };
    assert_eq!(header("Content-Range"), Some("bytes%201000-2999%2F3000"));
    assert_eq!(header("Content-Length"), Some("2000"));
    assert_eq!(header("X-Trail-Asset-SHA256"), Some(sha256.as_str()));
    assert_eq!(header("X-Trail-Device-ID"), Some("ios-simulator%3Amodel-fixture"));
    assert_eq!(
        chunk.body,
        OperationBody::Bytes { content_type: "application/octet-stream".to_owned(), data: contents[1_000..].to_vec() }
    );
    application.begin_shutdown().await;
}

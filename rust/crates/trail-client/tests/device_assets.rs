//! The frame and the 3D model of a device: what the daemon describes, and the bytes that must match
//! the description before the client hands them out.

use crate::support;

use serde_json::{Value, json};
use support::{FakeDaemon, Raw, metadata};
use trail_api::{ClientKind, ProtocolVersion};
use trail_client::{TrailClient, TrailClientErrorCode as Code};
use trail_client_models::{
    DeviceFrameCornerRadii, DeviceFrameLayerRole, DeviceFrameReference, DeviceModelDescriptor, DeviceModelFormat,
    DeviceModelKind, ScreenPixelSize, ScreenRect, check_device_model_chunk,
};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const MODEL_DEVICE: &str = "ios-simulator:model-device";
const REVISION: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const ASSET: [u8; 3] = [1, 2, 3];
const ASSET_SHA256: &str = "039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81";
/// Of the twelve bytes `model_bytes(12)`.
const MODEL_SHA256: &str = "992772647ebbae8ce9555f3f5b82ebb6fc63f451acfd4dcb678d9c01fa77537e";
const CHUNK: usize = 4 * 1_024 * 1_024;

fn frame_descriptor() -> Value {
    let whole = json!({ "x": 0, "y": 0, "width": 240, "height": 480 });
    json!({
        "deviceId": DEVICE,
        "sessionId": "session-device-frame",
        "generation": 7,
        "resolvedAtMonotonicNanoseconds": 900,
        "sourceRevision": "fixture-frame-v1",
        "revision": REVISION,
        "screenGeometry": {
            "viewportInScreenPoints": { "x": 0, "y": 0, "width": 100, "height": 200 },
            "pixelSize": { "width": 200, "height": 400 },
            "scale": 2,
            "orientation": "portrait",
            "devicePhysicalOrientation": "portrait",
        },
        "frameSize": { "width": 240, "height": 480 },
        "displayRect": { "x": 20, "y": 40, "width": 200, "height": 400 },
        "cornerRadii": { "topLeft": 16, "topRight": 16, "bottomRight": 18, "bottomLeft": 18 },
        "layers": [{
            "role": "shell_underlay",
            "pixelSize": { "width": 240, "height": 480 },
            "sourceRect": whole.clone(),
            "destinationRect": whole,
            "contentType": "image/png",
            "sha256": ASSET_SHA256,
            "byteCount": ASSET.len(),
        }],
        "metadata": metadata(),
    })
}

/// What the daemon gets wrong in its answer.
#[derive(Debug, Clone, Copy, PartialEq)]
enum AssetFailure {
    Header,
    Length,
    Digest,
}

async fn frame_daemon(failure: Option<AssetFailure>) -> FakeDaemon {
    FakeDaemon::start_raw(move |path, _| {
        if !path.contains("asset") {
            return Some(Raw::json(200, &frame_descriptor()));
        }
        let device = if failure == Some(AssetFailure::Header) { "ios-simulator:other" } else { DEVICE };
        let body = match failure {
            Some(AssetFailure::Length) => vec![1, 2, 3, 4],
            Some(AssetFailure::Digest) => vec![3, 2, 1],
            _ => ASSET.to_vec(),
        };
        let headers = [
            ("X-Trail-Device-ID", device),
            ("X-Trail-Frame-Revision", REVISION),
            ("X-Trail-Asset-SHA256", ASSET_SHA256),
            ("X-Trail-Asset-Content-Type", "image/png"),
            ("Content-Type", "image/png"),
        ];
        let headers = headers.into_iter().map(|(name, value)| (name, value.to_owned())).collect();
        Some(Raw { status: 200, headers, body })
    })
    .await
}

fn client_of(daemon: &FakeDaemon, kind: ClientKind, instance: &str) -> TrailClient {
    let (mut client, _) = daemon.client();
    client.client_kind = kind;
    client.client_instance_id = instance.to_owned();
    client
}

#[tokio::test]
async fn a_descriptor_and_its_content_addressed_asset_materialize_one_validated_frame() {
    let daemon = frame_daemon(None).await;
    let client = client_of(&daemon, ClientKind::Desktop, "desktop-frame-test");

    let frame = client.resolve_device_frame(DEVICE).await.unwrap();

    let requests = daemon.requests();
    let version = ProtocolVersion::CURRENT.to_string();
    assert_eq!(requests.len(), 2);
    for request in &requests {
        assert_eq!(request.header("X-Trail-Protocol-Version"), Some(version.as_str()));
        assert_eq!(request.body["deviceId"], DEVICE);
        assert_eq!(request.body["clientKind"], "desktop");
        assert_eq!(request.body["clientInstanceId"], "desktop-frame-test");
    }
    assert_eq!(requests[1].body["revision"], REVISION);
    assert_eq!(requests[1].body["sha256"], ASSET_SHA256);

    assert_eq!(frame.device_id, DEVICE);
    assert_eq!(frame.session_id.as_deref(), Some("session-device-frame"));
    assert_eq!(frame.generation, Some(7));
    assert_eq!(frame.resolved_at_monotonic_nanoseconds, 900);
    assert_eq!(frame.source_revision, "fixture-frame-v1");
    assert_eq!(frame.revision, REVISION);
    assert_eq!(frame.screen_geometry.pixel_size, Some(ScreenPixelSize { width: 200, height: 400 }));
    assert_eq!(frame.frame_size, ScreenPixelSize { width: 240, height: 480 });
    assert_eq!(frame.display_rect, ScreenRect { x: 20.0, y: 40.0, width: 200.0, height: 400.0 });
    let radii = DeviceFrameCornerRadii { top_left: 16.0, top_right: 16.0, bottom_right: 18.0, bottom_left: 18.0 };
    assert_eq!(frame.corner_radii, radii);
    assert_eq!(frame.layers.len(), 1);
    let layer = &frame.layers[0];
    assert_eq!(layer.role, DeviceFrameLayerRole::ShellUnderlay);
    assert_eq!(layer.mask_polarity, None);
    assert_eq!(layer.content_type, "image/png");
    assert_eq!(layer.data, ASSET);
    assert_eq!(layer.sha256, ASSET_SHA256);
    assert_eq!(
        serde_json::to_value(frame.metadata.protocol_version).unwrap(),
        serde_json::to_value(ProtocolVersion::CURRENT).unwrap()
    );
    assert_eq!(frame.metadata.correlation_id, metadata()["correlationId"].as_str().unwrap());
}

#[test]
fn a_shell_without_a_session_names_neither_session_nor_generation_and_half_provenance_fails() {
    let mapped = |descriptor: Value| {
        let wire: trail_api::DeviceFrameDescriptor = serde_json::from_value(descriptor).unwrap();
        DeviceFrameReference::try_from(wire)
    };
    let mut shell = frame_descriptor();
    shell.as_object_mut().unwrap().remove("sessionId");
    shell.as_object_mut().unwrap().remove("generation");
    let reference = mapped(shell).unwrap();
    assert_eq!(reference.session_id, None);
    assert_eq!(reference.generation, None);

    let mut half = frame_descriptor();
    half.as_object_mut().unwrap().remove("generation");
    let failure = mapped(half).unwrap_err();
    assert_eq!(failure.code.as_str(), Code::ProtocolMismatch.as_str());
    let values: Vec<&str> = failure.details.iter().map(|detail| detail.value.as_str()).collect();
    assert_eq!(values, ["descriptor.provenance"]);
}

#[tokio::test]
async fn mismatched_frame_asset_metadata_or_bytes_fail_closed() {
    let cases = [
        (AssetFailure::Header, "asset.headers"),
        (AssetFailure::Length, "asset.headers"),
        (AssetFailure::Digest, "asset.integrity"),
    ];
    for (failure, field) in cases {
        let daemon = frame_daemon(Some(failure)).await;
        let client = client_of(&daemon, ClientKind::Test, "device-frame-failure-test");

        let error = client.resolve_device_frame(DEVICE).await.unwrap_err();

        assert_eq!(error.code, Code::ProtocolMismatch, "{failure:?}");
        let details: Vec<(&str, &str)> =
            error.details.iter().map(|detail| (detail.key.as_str(), detail.value.as_str())).collect();
        assert_eq!(details, [("field", field)], "{failure:?}");
    }
}

fn model_bytes(count: usize) -> Vec<u8> {
    (0..count).map(|index| (index * 17 % 256) as u8).collect()
}

fn model_descriptor(byte_count: usize, sha256: &str) -> Value {
    json!({
        "deviceId": MODEL_DEVICE,
        "kind": "foldable3d",
        "format": "usdz",
        "sha256": sha256,
        "byteCount": byte_count,
        "sourceRevision": "xcode-17A1:SharedFrameworks/V68.usdz@1700000000",
        "variants": ["Dark", "Light"],
        "metadata": metadata(),
    })
}

fn mapped_model(descriptor: Value) -> Result<DeviceModelDescriptor, trail_client_models::TrailClientError> {
    DeviceModelDescriptor::try_from(serde_json::from_value::<trail_api::DeviceModelDescriptor>(descriptor).unwrap())
}

#[test]
fn the_model_descriptor_maps_and_a_path_like_revision_or_a_bad_digest_is_refused() {
    let model = mapped_model(model_descriptor(12, MODEL_SHA256)).unwrap();
    assert_eq!(model.device_id, MODEL_DEVICE);
    assert_eq!(model.kind, DeviceModelKind::Foldable3d);
    assert_eq!(model.format, DeviceModelFormat::Usdz);
    assert_eq!(model.byte_count, 12);
    assert_eq!(model.sha256, MODEL_SHA256);
    assert_eq!(model.variants, ["Dark", "Light"]);
    assert_eq!(model.metadata.correlation_id, metadata()["correlationId"].as_str().unwrap());

    let mut leaking = model_descriptor(12, MODEL_SHA256);
    leaking["sourceRevision"] = json!("/Applications/Xcode.app/Contents/SharedFrameworks/V68.usdz");
    assert!(mapped_model(leaking).is_err());

    assert!(mapped_model(model_descriptor(12, &"A".repeat(64))).is_err());

    let too_large = usize::try_from(DeviceModelDescriptor::MAXIMUM_BYTE_COUNT + 1).unwrap();
    assert!(mapped_model(model_descriptor(too_large, MODEL_SHA256)).is_err());
}

/// The answer to a chunk request: the range, size and digest headers, and the bytes.
fn chunk(data: &[u8], sha256: &str, offset: usize, count: usize) -> Raw {
    let headers = [
        ("X-Trail-Device-ID", MODEL_DEVICE.to_owned()),
        ("X-Trail-Asset-SHA256", sha256.to_owned()),
        ("X-Trail-Asset-Byte-Count", data.len().to_string()),
        ("Content-Range", format!("bytes {offset}-{}/{}", offset + count - 1, data.len())),
    ];
    Raw { status: 200, headers: headers.into_iter().collect(), body: data[offset..offset + count].to_vec() }
}

#[test]
fn a_chunk_must_carry_the_range_size_and_digest_it_was_asked_for() {
    let model = mapped_model(model_descriptor(12, MODEL_SHA256)).unwrap();
    let data = model_bytes(12);
    let check = |answer: &Raw, offset, length| {
        let header = |name: &str| {
            if name == "Content-Length" {
                return Some(answer.body.len().to_string());
            }
            answer.headers.iter().find(|(key, _)| *key == name).map(|(_, value)| value.clone())
        };
        check_device_model_chunk(header, &answer.body, &model, offset, length)
    };

    let good = chunk(&data, MODEL_SHA256, 4, 6);
    assert!(check(&good, 4, 6).is_ok());
    assert_eq!(good.body, data[4..10]);

    // The last chunk is short: asking for more than remains is answered with what remains.
    let tail = chunk(&data, MODEL_SHA256, 8, 4);
    assert!(check(&tail, 8, 4_096).is_ok());
    assert_eq!(tail.body, data[8..12]);

    assert!(check(&chunk(&data, MODEL_SHA256, 0, 6), 4, 6).is_err());
    assert!(check(&chunk(&data, &"0".repeat(64), 4, 6), 4, 6).is_err());
}

/// Serves `data` in the chunks asked for, with the first byte at `corrupted` flipped.
async fn model_daemon(data: Vec<u8>, sha256: &'static str, corrupted: Option<usize>) -> FakeDaemon {
    FakeDaemon::start_raw(move |_, body| {
        let offset = usize::try_from(body["offset"].as_u64().unwrap()).unwrap();
        let length = usize::try_from(body["length"].as_u64().unwrap()).unwrap();
        let count = length.min(data.len() - offset);
        let mut answer = chunk(&data, sha256, offset, count);
        if let Some(index) = corrupted.and_then(|index| index.checked_sub(offset))
            && let Some(byte) = answer.body.get_mut(index)
        {
            *byte ^= 0xff;
        }
        Some(answer)
    })
    .await
}

#[tokio::test]
async fn model_chunks_assemble_into_a_file_that_matches_the_descriptor() {
    // Two whole chunks and two bytes more.
    const SHA256: &str = "391371cf7f58c41be88733ca850610b57e9a5514190f04f785967404d64aa9f2";
    let data = model_bytes(2 * CHUNK + 2);
    let model = mapped_model(model_descriptor(data.len(), SHA256)).unwrap();
    let daemon = model_daemon(data.clone(), SHA256, None).await;
    let (client, _) = daemon.client();
    let directory = tempfile::tempdir().unwrap();

    let file = client.download_device_model(&model, Some(directory.path())).await.unwrap();

    assert!(std::fs::read(&file).unwrap() == data);
    assert_eq!(file.extension().and_then(|extension| extension.to_str()), Some("usdz"));
    let asked: Vec<(u64, u64)> = daemon
        .requests()
        .iter()
        .map(|request| (request.body["offset"].as_u64().unwrap(), request.body["length"].as_u64().unwrap()))
        .collect();
    let chunk = CHUNK as u64;
    assert_eq!(asked, [(0, chunk), (chunk, chunk), (2 * chunk, 2)]);
}

#[tokio::test]
async fn a_wrong_model_digest_fails_integrity_and_leaves_no_file_behind() {
    let model = mapped_model(model_descriptor(12, MODEL_SHA256)).unwrap();
    let daemon = model_daemon(model_bytes(12), MODEL_SHA256, Some(4)).await;
    let (client, _) = daemon.client();
    let directory = tempfile::tempdir().unwrap();

    let error = client.download_device_model(&model, Some(directory.path())).await.unwrap_err();

    assert_eq!(error.code, Code::ProtocolMismatch);
    assert_eq!(error.detail_value("reason"), Some("integrity"));
    assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 0);
}

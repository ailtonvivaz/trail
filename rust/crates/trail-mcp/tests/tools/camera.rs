//! `get_camera`, `set_camera_source`, `reset_camera_runtime` and `confirm_camera_active`.

use std::sync::Arc;

use async_trait::async_trait;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde_json::{Value, json};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;

use crate::tools::daemon::{model, tool};
use crate::tools::more_support::{Log, Session, branches, property_names, response_metadata, set};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const APPLICATION: &str = "com.example.CameraFixture";
const SOURCE_PATH: &str = "/does/not/exist/trail-camera-fixture.png";
const TOOLS: [&str; 4] = ["get_camera", "set_camera_source", "reset_camera_runtime", "confirm_camera_active"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Describe(String),
    SetSource(String, CameraSourceSelection),
    Clear(String),
    RuntimeHealth(String),
    Restart(String),
    Release(String),
    Confirm(String),
    Preview(String, Option<i64>, CameraPreviewFormat),
    Codes(String),
    HostCameras(String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
    preview: Option<Value>,
    preview_fails: bool,
}

/// A result of one device's camera: the fields every result carries, plus `fields`.
fn result<T: serde::de::DeserializeOwned>(fields: Value) -> T {
    let mut result = json!({
        "deviceId": DEVICE,
        "sessionId": "camera-session",
        "generation": 7,
        "metadata": serde_json::to_value(response_metadata("mcp-camera-test")).unwrap(),
    });
    result.as_object_mut().unwrap().extend(fields.as_object().unwrap().clone());
    model(result)
}

fn source() -> Value {
    json!({ "kind": "image", "path": SOURCE_PATH, "fit": "cover", "mirror": false })
}

fn inactive() -> Value {
    json!({ "state": "off" })
}

fn active() -> Value {
    json!({ "state": "active", "activeSource": source(), "applicationId": APPLICATION, "processId": 42 })
}

fn mutation(operation: &str, previous: Value, current: Value) -> CameraMutationResult {
    let report =
        json!({ "operation": operation, "disposition": "committed", "previous": previous, "current": current });
    result(json!({ "report": report }))
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn describe_camera(&self, device_id: &str) -> TrailClientResult<CameraDescriptionResult> {
        self.log.push(Invocation::Describe(device_id.into()));
        Ok(result(json!({
            "description": {
                "supportedSources": ["image", "video", "webcam"],
                "requiresColdBoot": [],
                "coldBootPolicy": "unsupported",
                "appliesOn": "immediate",
                "surfaces": [
                    { "id": "preview", "supported": true },
                    { "id": "movie-file", "supported": false, "note": "unsupported" },
                ],
                "previewOrigin": "device-frame",
                "frame": {
                    "width": 1080,
                    "height": 1440,
                    "safeArea": { "x": 0, "y": 136, "width": 1080, "height": 1168 },
                    "source": "trail-canonical",
                },
                "runtime": active(),
                "warnings": [{
                    "code": "camera-test-warning",
                    "message": "Camera test warning.",
                    "fields": [{ "key": "source", "value": "fixture" }],
                }],
            },
        })))
    }

    async fn set_camera_source(
        &self,
        device_id: &str,
        selection: &CameraSourceSelection,
    ) -> TrailClientResult<CameraMutationResult> {
        self.log.push(Invocation::SetSource(device_id.into(), selection.clone()));
        Ok(mutation("set_source", inactive(), active()))
    }

    async fn clear_camera(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        self.log.push(Invocation::Clear(device_id.into()));
        Ok(mutation("clear", active(), inactive()))
    }

    async fn camera_runtime_health(&self, device_id: &str) -> TrailClientResult<CameraRuntimeHealthResult> {
        self.log.push(Invocation::RuntimeHealth(device_id.into()));
        Ok(result(json!({ "healthy": true, "runtime": active() })))
    }

    async fn restart_camera_runtime(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        self.log.push(Invocation::Restart(device_id.into()));
        Ok(mutation("restart_runtime", active(), active()))
    }

    async fn release_camera_runtime(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        self.log.push(Invocation::Release(device_id.into()));
        Ok(mutation("release_runtime", active(), inactive()))
    }

    async fn confirm_camera_active(&self, device_id: &str) -> TrailClientResult<CameraActivationConfirmationResult> {
        self.log.push(Invocation::Confirm(device_id.into()));
        Ok(result(json!({ "confirmed": true, "runtime": active() })))
    }

    async fn capture_camera_preview(
        &self,
        device_id: &str,
        max_width: Option<i64>,
        format: CameraPreviewFormat,
    ) -> TrailClientResult<CameraPreviewResult> {
        self.log.push(Invocation::Preview(device_id.into(), max_width, format));
        if self.preview_fails {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Camera preview width exceeds the supported range.",
            ));
        }
        Ok(result(match &self.preview {
            Some(frame) => json!({ "frame": frame }),
            None => json!({}),
        }))
    }

    async fn read_camera_codes(&self, device_id: &str) -> TrailClientResult<CameraCodesResult> {
        self.log.push(Invocation::Codes(device_id.into()));
        Ok(result(json!({ "codes": [{ "payload": "trail-camera-code", "symbology": "qr" }] })))
    }

    async fn host_cameras(&self, device_id: &str) -> TrailClientResult<HostCameraCatalogResult> {
        self.log.push(Invocation::HostCameras(device_id.into()));
        Ok(result(json!({
            "catalog": {
                "authorization": "authorized",
                "devices": [{
                    "id": "host-camera",
                    "name": "FaceTime HD Camera",
                    "kind": "built-in",
                    "supported": true,
                    "selected": true,
                    "isDefault": true,
                    "diagnostics": [],
                }],
                "diagnostics": [],
            },
        })))
    }
}

async fn session(client: &Arc<Client>) -> Session {
    Session::start(client.clone(), None).await
}

#[tokio::test]
async fn each_camera_operation_dispatches_once_and_matches_the_output_schema() {
    let device = || DEVICE.to_owned();
    let image =
        CameraSource::new(CameraSourceKind::Image, Some(SOURCE_PATH.into()), None, CameraSourceFit::Cover, None)
            .unwrap();
    let selection = CameraSourceSelection::new(image, APPLICATION).unwrap();
    let cases = [
        (json!({ "operation": "describe" }), Invocation::Describe(device())),
        (
            json!({
                "operation": "set_source",
                "selection": {
                    "source": { "kind": "image", "path": SOURCE_PATH, "fit": "cover" },
                    "applicationId": APPLICATION,
                },
            }),
            Invocation::SetSource(device(), selection),
        ),
        (
            json!({"operation":"set_source","selection":{"source":{"kind":"blue"},"applicationId":APPLICATION,"qr":"sample"}}),
            Invocation::SetSource(
                device(),
                CameraSourceSelection::new(
                    CameraSource::new(CameraSourceKind::Blue, None, None, CameraSourceFit::Contain, None).unwrap(),
                    APPLICATION,
                )
                .unwrap()
                .with_qr(Some("sample".into()))
                .unwrap(),
            ),
        ),
        (json!({ "operation": "clear" }), Invocation::Clear(device())),
        (json!({ "operation": "runtime_health" }), Invocation::RuntimeHealth(device())),
        (json!({ "operation": "restart_runtime" }), Invocation::Restart(device())),
        (json!({ "operation": "release_runtime" }), Invocation::Release(device())),
        (json!({ "operation": "confirm_active" }), Invocation::Confirm(device())),
        (
            json!({ "operation": "preview", "maxWidth": 320, "format": "jpeg" }),
            Invocation::Preview(device(), Some(320), CameraPreviewFormat::Jpeg),
        ),
        (json!({ "operation": "codes" }), Invocation::Codes(device())),
        (json!({ "operation": "host_cameras" }), Invocation::HostCameras(device())),
    ];
    for (mut arguments, expected) in cases {
        arguments["deviceId"] = DEVICE.into();
        let client = Arc::new(Client::default());
        session(&client).await.routed(&TOOLS, arguments).await.output();
        assert_eq!(client.log.entries(), [expected]);
    }
}

#[tokio::test]
async fn branch_leaks_and_nested_unknown_fields_are_rejected_before_dispatch() {
    let setting = |source: Value| json!({ "operation": "set_source", "selection": { "source": source, "applicationId": APPLICATION } });
    let mut unknown_in_selection = setting(json!({ "kind": "webcam" }));
    unknown_in_selection["selection"]["token"] = "secret".into();
    let cases = [
        (json!({ "operation": "clear", "maxWidth": 320 }), "Unknown argument: maxWidth."),
        (unknown_in_selection, "Unknown argument: selection.token."),
        (
            setting(json!({ "kind": "webcam", "endpoint": "http://127.0.0.1" })),
            "Unknown argument: selection.source.endpoint.",
        ),
        (
            setting(json!({ "kind": "image", "path": SOURCE_PATH, "webcamId": "host-camera" })),
            "Unknown argument: selection.source.webcamId.",
        ),
        (
            json!({ "operation": "list_webcams" }),
            "get_camera operation must be one of: describe, runtime_health, preview, codes, host_cameras.",
        ),
    ];
    let client = Arc::new(Client::default());
    let mut session = session(&client).await;
    for (arguments, message) in cases {
        assert_eq!(session.routed(&TOOLS, arguments).await.refusal(), message);
    }
    assert_eq!(client.log.entries(), []);
}

fn only_closed_objects(value: &Value) -> bool {
    match value {
        Value::Object(object) => {
            (value["type"] != "object" || value["additionalProperties"] == false)
                && object.values().all(only_closed_objects)
        }
        Value::Array(array) => array.iter().all(only_closed_objects),
        _ => true,
    }
}

fn contains_property(name: &str, value: &Value) -> bool {
    match value {
        Value::Object(object) => {
            value["properties"].get(name).is_some() || object.values().any(|one| contains_property(name, one))
        }
        Value::Array(array) => array.iter().any(|one| contains_property(name, one)),
        _ => false,
    }
}

#[test]
fn the_camera_tools_publish_closed_discriminated_schemas() {
    let published = TOOLS.map(tool);
    let inputs: Vec<Value> = published.iter().flat_map(|one| branches(&one.input_schema)).collect();
    assert!(published.iter().all(|one| one.input_schema["$schema"] == DIALECT));
    assert_eq!(inputs.len(), 10);
    assert!(inputs.iter().all(only_closed_objects));

    let setting = inputs.iter().find(|input| input["properties"]["operation"]["const"] == "set_source").unwrap();
    let selection = &setting["properties"]["selection"];
    let sources = selection["properties"]["source"]["oneOf"].as_array().unwrap();
    assert_eq!(selection["additionalProperties"], false);
    assert!(selection["properties"].get("qr").is_some());
    for kind in CameraSourceKind::ALL {
        let variant_count = sources
            .iter()
            .filter(|source| {
                let discriminator = &source["properties"]["kind"];
                discriminator["const"] == kind.as_str()
                    || discriminator["enum"]
                        .as_array()
                        .is_some_and(|values| values.iter().any(|item| item == kind.as_str()))
            })
            .count();
        assert_eq!(variant_count, 1, "one closed schema for {kind:?}");
    }
    assert!(sources.iter().all(only_closed_objects));
    assert!(sources.iter().any(|source| source["properties"].get("path").is_some()));

    let outputs: Vec<Value> = published.iter().map(|one| one.output_schema.clone().unwrap()).collect();
    assert!(outputs.iter().all(|output| output["$schema"] == DIALECT));
    let mut results: Vec<Value> = Vec::new();
    for mut result in outputs.iter().flat_map(branches) {
        result.as_object_mut().unwrap().remove("$schema");
        if !results.contains(&result) {
            results.push(result);
        }
    }
    assert_eq!(results.len(), 7);
    assert!(results.iter().all(only_closed_objects));
    assert!(outputs.iter().all(|output| !contains_property("data", output)));

    let preview = results.iter().find(|result| result["properties"].get("frame").is_some()).unwrap();
    assert_eq!(
        property_names(&preview["properties"]["frame"]),
        set(["format", "width", "height", "origin", "safeArea"])
    );
}

#[tokio::test]
async fn png_jpeg_and_absent_previews_are_projected_without_duplicating_bytes() {
    type Preview = Option<(&'static str, &'static [u8])>;
    let cases: [(Preview, &str); 3] = [
        (Some(("png", &[0x89, 0x50, 0x4E, 0x47])), "jpeg"),
        (Some(("jpeg", &[0xFF, 0xD8, 0xFF, 0xD9])), "png"),
        (None, "png"),
    ];
    for (frame, requested) in cases {
        let client = Arc::new(Client {
            preview: frame.map(|(format, data)| {
                json!({
                    "format": format,
                    "data": STANDARD.encode(data),
                    "width": 320,
                    "height": 426,
                    "origin": "device-frame",
                    "safeArea": { "x": 0, "y": 38, "width": 320, "height": 350 },
                })
            }),
            ..Client::default()
        });
        let arguments = json!({ "operation": "preview", "deviceId": DEVICE, "maxWidth": 320, "format": requested });
        let result = session(&client).await.routed(&TOOLS, arguments).await;

        let structured = result.output();
        let expected_format = CameraPreviewFormat::from_raw(requested).unwrap();
        assert_eq!(client.log.entries(), [Invocation::Preview(DEVICE.into(), Some(320), expected_format)]);
        let content = result.result["content"].as_array().unwrap();
        let images: Vec<&Value> = content.iter().filter(|item| item["type"] == "image").collect();
        let Some((format, data)) = frame else {
            assert_eq!(images, Vec::<&Value>::new());
            assert_eq!(content.len(), 1);
            assert!(structured.get("frame").is_none());
            continue;
        };
        let encoded = STANDARD.encode(data);
        let expected = json!({ "type": "image", "data": encoded, "mimeType": format!("image/{format}") });
        assert_eq!(images, [&expected]);
        assert_eq!(structured["frame"]["format"], format);
        assert!(structured["frame"].get("data").is_none());
        let text = structured.to_string();
        assert!(!text.contains(&encoded));
        assert!(!text.contains("\"data\""));
    }
}

#[tokio::test]
async fn semantic_preview_bounds_are_left_to_the_client_through_one_dispatch() {
    let client = Arc::new(Client { preview_fails: true, ..Client::default() });
    let arguments = json!({ "operation": "preview", "deviceId": DEVICE, "maxWidth": 4_097 });
    assert!(session(&client).await.routed(&TOOLS, arguments).await.is_error());
    assert_eq!(client.log.entries(), [Invocation::Preview(DEVICE.into(), Some(4_097), CameraPreviewFormat::Png)]);
}

use crate::support::Daemon;
use serde_json::json;
use trail_base::TrailErrorCode;
use trail_daemon_operations::OperationFailure;

#[tokio::test]
async fn a_saved_device_is_listed_without_the_access_key_and_only_on_this_computer() {
    let data = tempfile::tempdir().unwrap();
    let daemon = Daemon::with_appium(data.path());
    let server = json!({
        "name": "lab", "url": "https://appium.example.com/wd/hub", "username": "ada", "accessKey": "grace-hopper-key",
    });

    let saved = daemon.json("addAppiumServer", &server).await;
    let devices = daemon
        .json(
            "addAppiumDevice",
            &json!({ "name": "Pixel", "server": "lab", "platform": "android", "environment": "physical" }),
        )
        .await;
    let listed = daemon.json("listDevices", &json!({})).await;
    let remote = daemon.serve_remote("listAppiumServers", &json!({})).await;

    assert_eq!(saved["servers"][0]["username"], "ada");
    assert!(!saved.to_string().contains("grace-hopper-key"));
    let id = devices["devices"][0]["deviceId"].as_str().unwrap().to_owned();
    assert!(id.starts_with("android-appium-device:"), "{id}");
    assert!(listed["devices"].as_array().unwrap().iter().any(|device| device["deviceId"] == id.as_str()), "{listed}");
    match remote {
        Err(OperationFailure::Trail(error)) => assert_eq!(error.code, TrailErrorCode::Forbidden),
        other => panic!("expected a refusal, got {other:?}"),
    }

    let left = daemon.json("removeAppiumDevice", &json!({ "deviceId": id })).await;
    assert_eq!(left["devices"], json!([]));
    daemon.application.begin_shutdown().await;
}

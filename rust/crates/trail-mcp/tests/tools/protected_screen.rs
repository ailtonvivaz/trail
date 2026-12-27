//! The protected screen in `get_screen` and `take_screenshot`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{metadata, model};
use crate::tools::more_support::{Log, Session};

const DEVICE: &str = "android-emulator:Pixel_API_36";

#[derive(Default)]
struct Client {
    device: &'static str,
    screen: Option<ProtectedScreen>,
    capture_shows: bool,
    fails: bool,
    reads: Log<String>,
}

fn screen(
    kind: ProtectedScreenKind,
    credential: Option<ProtectedScreenCredential>,
    package_name: Option<&str>,
) -> ProtectedScreen {
    ProtectedScreen { kind, credential, package_name: package_name.map(str::to_owned), keyboard_shown: false }
}

fn client(screen: Option<ProtectedScreen>) -> Client {
    Client { device: DEVICE, screen, ..Client::default() }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn protected_screen_result(&self, device_id: &str) -> TrailClientResult<ProtectedScreenResult> {
        self.reads.push(device_id.into());
        if self.fails {
            return Err(TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "old daemon"));
        }
        Ok(ProtectedScreenResult {
            device_id: device_id.into(),
            session_id: "session".into(),
            generation: 1,
            protected_screen: self.screen.clone(),
            capture_shows_protected_screens: self.capture_shows,
            metadata: model(metadata()),
        })
    }

    async fn capture_screen_image(&self, _device_id: &str) -> TrailClientResult<ScreenCapture> {
        Ok(ScreenCapture {
            device_id: self.device.into(),
            png: vec![0x89, 0x50, 0x4E, 0x47],
            geometry: model(json!({
                "viewportInScreenPoints": { "x": 0, "y": 0, "width": 4, "height": 4 },
                "pixelSize": { "width": 4, "height": 4 },
                "scale": 1,
                "orientation": "portrait",
                "devicePhysicalOrientation": "portrait",
            })),
            sha256: "a".repeat(64),
            session_id: "session".into(),
            generation: 1,
            captured_at_monotonic_nanoseconds: 1,
            metadata: model(metadata()),
        })
    }
}

/// The answer of `get_screen` protection, held by the session to the output schema, and its text.
async fn protection(client: Client) -> (Value, String) {
    let mut session = Session::start(Arc::new(client), Some(DEVICE)).await;
    let result = session.call("get_screen", json!({ "operation": "protection" })).await;
    (result.output().clone(), result.text())
}

#[tokio::test]
async fn get_screen_protection_returns_the_screen_and_what_the_agent_should_do() {
    let lock = screen(ProtectedScreenKind::LockScreen, Some(ProtectedScreenCredential::Pin), None);
    let (content, text) = protection(client(Some(lock))).await;
    assert_eq!(content["protectedScreen"]["kind"], "lockScreen");
    assert_eq!(content["protectedScreen"]["credential"], "pin");
    assert!(content["guidance"].as_str().unwrap().contains("Let the owner unlock the device privately."));
    assert_eq!(text, format!("The screen is protected (lockScreen) on {DEVICE}."));
}

#[tokio::test]
async fn nothing_protected_answers_so_with_no_protected_screen() {
    let (content, _) = protection(client(None)).await;
    assert!(content.get("protectedScreen").is_none());
    assert!(content["guidance"].as_str().unwrap().starts_with("Nothing on the screen is protected"));
}

#[tokio::test]
async fn an_android_screenshot_of_a_protected_screen_says_why_it_is_black() {
    let prompt = screen(ProtectedScreenKind::BiometricPrompt, None, Some("com.example.app"));
    let mut session = Session::start(Arc::new(client(Some(prompt))), Some("unused")).await;
    let result = session.call("take_screenshot", json!({ "resolution": "native" })).await;
    let content = result.output();
    assert_eq!(content["protectedScreen"]["kind"], "biometricPrompt");
    assert!(content["guidance"].as_str().unwrap().contains("A fingerprint prompt for com.example.app is showing"));
    assert!(result.text().contains("Protected screen: biometricPrompt."));
}

#[tokio::test]
async fn ios_screenshots_never_read_it_and_a_failed_android_read_leaves_the_screenshot_as_is() {
    let ios = Arc::new(Client { device: "ios-simulator:A", ..Client::default() });
    let mut session = Session::start(ios.clone(), Some("unused")).await;
    session.call("take_screenshot", json!({ "resolution": "native" })).await.output();
    assert_eq!(ios.reads.entries(), Vec::<String>::new());

    let failing = Arc::new(Client { fails: true, ..client(None) });
    let mut session = Session::start(failing, Some("unused")).await;
    let result = session.call("take_screenshot", json!({ "resolution": "native" })).await;
    assert!(result.output().get("protectedScreen").is_none());
    assert!(!result.is_error());
}

#[tokio::test]
async fn only_the_owner_handles_device_credentials_even_when_they_are_visible() {
    for capture_shows in [false, true] {
        for protected in [
            screen(ProtectedScreenKind::LockScreen, Some(ProtectedScreenCredential::Pattern), None),
            screen(ProtectedScreenKind::LockScreen, Some(ProtectedScreenCredential::Password), None),
            screen(ProtectedScreenKind::CredentialConfirmation, Some(ProtectedScreenCredential::Pin), None),
        ] {
            let (content, _) = protection(Client { capture_shows, ..client(Some(protected)) }).await;
            let guidance = content["guidance"].as_str().unwrap();
            assert!(guidance.contains("Never request, enter or store the credential."), "{guidance}");
        }
    }
}

#[tokio::test]
async fn when_the_capture_shows_protected_screens_guidance_never_says_the_image_is_black() {
    for protected in [
        screen(ProtectedScreenKind::LockScreen, Some(ProtectedScreenCredential::Pin), None),
        screen(ProtectedScreenKind::LockScreen, Some(ProtectedScreenCredential::Pattern), None),
        screen(ProtectedScreenKind::BiometricPrompt, None, Some("com.example.app")),
        screen(ProtectedScreenKind::Application, None, Some("com.example.bank")),
    ] {
        let (content, _) = protection(Client { capture_shows: true, ..client(Some(protected)) }).await;
        let guidance = content["guidance"].as_str().unwrap();
        assert!(!guidance.contains("black"), "{guidance}");
        assert!(!guidance.contains("blind"), "{guidance}");
    }
}

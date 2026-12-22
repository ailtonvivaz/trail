//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::result::{self, ToolFailure};
use crate::schema;
use crate::tool::Annotations;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse, structured};
use crate::values::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::json;
use trail_api as api;
use trail_client::{ScreenCaptureDelivery as _, ScreenImageFormat, ScreenImageResolution};
use trail_client::{VisualAccessibilityLevel, VisualAccessibilityMode, VisualAccessibilitySimulation};
use trail_client_models::{
    PerceptionCompactRenderer, PerceptionFormat, ProtectedScreen, ProtectedScreenKind, ProtectedScreenResult,
    ResponseMetadata, ScreenBrief, ScreenCapture, ScreenGeometry, ScreenInfoBrief,
};
use trail_logging::{Area, LogValue, Logger};

pub(crate) fn get_screen() -> Tool {
    Tool {
        name: "get_screen".into(),
        title: "Get the screen".into(),
        description: "Reads the screen of a Trail device. info (the default) is its geometry and capture provenance. protection says whether the screen is one the device keeps out of every capture (Android FLAG_SECURE): screenshots and the stream show it black while tap/type/key input still reaches it; see take_screenshot, which adds the same note.".into(),
        input_schema: schema::root_object(&[("deviceId", device_id_schema()),("operation", schema::described_enumeration("info (default): geometry. protection: the protected-screen read.", &["info","protection"]))], &[]),
        annotations: Annotations { title: None, read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false },
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("orientation", schema::enumeration(&values::<ScreenOrientation>())),("scale", schema::number_range(Some(0.0), None)),("viewport", schema::array(schema::number_range(Some(0.0), None)))], &["viewport","scale","orientation"]),schema::object(&[("captureShowsProtectedScreens", schema::boolean()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("guidance", schema::string()),("metadata", common::response_metadata()),("protectedScreen", protected_screen_schema()),("sessionId", schema::string())], &["deviceId","guidance","sessionId","generation","metadata"])])),
        meta: None,
    }
}

pub(crate) fn take_screenshot() -> Tool {
    Tool {
        name: "take_screenshot".into(),
        title: "Take screenshot".into(),
        description: "The screen as it is now, to look at: a JPEG, longest side 1024 px (resolution native: the PNG), not saved (capture_screen keeps an image in the gallery), optionally as a vision difference sees it (blurred, protan, deutan, tritan, grayscale; level 0 through 10). sha256 is the captured frame's.".into(),
        input_schema: schema::root_object(&[("deviceId", device_id_schema()),("level", schema::integer_range(Some(0), Some(10))),("resolution", schema::described_enumeration("native: the full-size PNG.", &values::<ScreenImageResolution>())),("vision", schema::enumeration(&values::<VisualAccessibilityMode>()))], &[]),
        annotations: Annotations { title: None, read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false },
        output_schema: Some(schema::root_object(&[("captureShowsProtectedScreens", schema::boolean()),("capturedAtMonotonicNanoseconds", schema::integer_range(Some(0), None)),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("geometry", common::screen_geometry()),("guidance", schema::string()),("metadata", common::response_metadata()),("protectedScreen", protected_screen_schema()),("sessionId", schema::string()),("sha256", schema::string()),("vision", schema::enumeration(&values::<VisualAccessibilityMode>()))], &["deviceId","geometry","sessionId","generation","capturedAtMonotonicNanoseconds","metadata","sha256"])),
        meta: None,
    }
}

pub(crate) fn snapshot() -> Tool {
    Tool {
        name: "snapshot".into(),
        title: "Snapshot".into(),
        description: "Reads the focused surface or the app you name. Returns one line per element by default. Use format full for JSON with frames. A background or stopped app must be brought to the front first.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Omit to read the focused surface.")),("deviceId", device_id_schema()),("format", schema::described_enumeration("compact (default): one line per element (`e12 button \"Pay\" #pay [disabled]`) plus state. full: the elements as JSON with frames and stable IDs.", &values::<PerceptionFormat>())),("include", json!({"description": "Rarely needed. keyboard: the keyboard's keys as elements. offscreen: elements past the screen as elements with their side, instead of the [off-screen] summary.","items": schema::enumeration(&values::<PerceptionLayer>()),"type": "array"}))], &[]),
        annotations: Annotations { title: None, read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false },
        output_schema: Some(schema::root_object(&[("app", schema::string()),("elements", schema::bounded_array(common::agent_perception_element(), 128)),("keyboard", schema::boolean()),("lines", schema::array(schema::string())),("omitted", schema::integer_range(Some(1), None)),("presence", schema::enumeration(&values::<ApplicationPresence>())),("readiness", schema::enumeration(&values::<PerceptionReadiness>())),("screenReader", schema::enumeration(&values::<ScreenReaderKind>())),("truncated", schema::boolean())], &["app"])),
        meta: None,
    }
}

fn device_id_schema() -> Value {
    schema::described_string(
        "Device selector: canonical ID, short reference, exact name, or unique platform. Uses TRAIL_DEVICE or automatic selection when omitted.",
    )
}

fn protected_screen_schema() -> Value {
    schema::object(
        &[
            ("credential", schema::enumeration(&values::<ProtectedScreenCredential>())),
            ("keyboardShown", schema::boolean()),
            ("kind", schema::enumeration(&values::<ProtectedScreenKind>())),
            ("packageName", schema::string()),
        ],
        &["kind"],
    )
}

static LOG: Logger = Logger::new(Area::Mcp, "screenshot");

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_screen", read_screen);
    handlers.tool("take_screenshot", screenshot);
    handlers.tool("snapshot", read_snapshot);
}

async fn read_screen(context: ToolContext, mut arguments: ToolArguments) -> ToolAnswer {
    let protection = match arguments.remove("operation") {
        None => false,
        Some(operation) if operation == "info" => false,
        Some(operation) if operation == "protection" => true,
        Some(_) => return refuse("get_screen operation must be one of: info, protection."),
    };
    let device = context.only_device(arguments)?;
    if protection {
        return told_protection(&context.client.protected_screen_result(&device).await?);
    }
    let info = context.client.screen_info(&device).await?;
    answer(&format!("Read screen information for {}.", info.device_id), &ScreenInfoBrief::from(&info))
}

fn told_protection(result: &ProtectedScreenResult) -> ToolAnswer {
    let shows = result.capture_shows_protected_screens;
    let (summary, guidance) = match &result.protected_screen {
        Some(screen) => (
            format!("The screen is protected ({}) on {}.", screen.kind.as_str(), result.device_id),
            protected_screen_guidance(screen, shows),
        ),
        None => (
            format!("Nothing on the screen of {} is protected.", result.device_id),
            "Nothing on the screen is protected: screenshots show what is there.".to_owned(),
        ),
    };
    let mut output = json!({
        "deviceId": result.device_id,
        "captureShowsProtectedScreens": shows,
        "guidance": guidance,
        "sessionId": result.session_id,
        "generation": result.generation,
        "metadata": result.metadata,
    });
    if let Some(screen) = &result.protected_screen {
        output["protectedScreen"] = structured(screen)?;
    }
    answer(&summary, &output)
}

/// What an agent does about a protected screen: it never asks for the credential, and Trail never
/// unlocks a device.
fn protected_screen_guidance(screen: &ProtectedScreen, capture_shows: bool) -> String {
    if screen.is_swipe_lock() {
        return "The keyguard is up but the device is NOT locked (swipe up to continue; no credential is asked). It is not protected: screenshots show it. Trail never unlocks the device by itself; ask the user to swipe up before using applications.".to_owned();
    }
    let black = if capture_shows {
        "This device's screenshots and stream show it anyway; input reaches it."
    } else if screen.keyboard_shown {
        "Screenshots and the stream show it black; input still reaches it. The on-screen keyboard is up (hidden too): the first Back only closes it."
    } else {
        "Screenshots and the stream show it black; input still reaches it."
    };
    match screen.kind {
        ProtectedScreenKind::LockScreen => {
            "Stop. Let the owner unlock the device privately. Never request, enter or store the credential.".to_owned()
        }
        ProtectedScreenKind::CredentialConfirmation => {
            "Stop. Let the owner confirm privately on the device. Never request, enter or store the credential."
                .to_owned()
        }
        ProtectedScreenKind::BiometricPrompt => {
            let app = screen.package_name.as_ref().map(|name| format!(" for {name}")).unwrap_or_default();
            format!(
                "A fingerprint prompt{app} is showing and is protected. {black} Only simulate an authorized app challenge on a supported emulator. Otherwise leave it to the owner."
            )
        }
        ProtectedScreenKind::Application => {
            let app = screen.package_name.as_ref().map_or("An app's".to_owned(), |name| format!("{name}'s"));
            format!(
                "{app} screen is protected (FLAG_SECURE). {black} snapshot may still read its elements; otherwise ask the user what it shows."
            )
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScreenshotArguments {
    device_id: Option<String>,
    vision: Option<VisualAccessibilityMode>,
    level: Option<i64>,
    resolution: Option<api::ScreenImageResolution>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ScreenshotOutput<'a> {
    device_id: &'a str,
    geometry: &'a ScreenGeometry,
    sha256: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    vision: Option<VisualAccessibilityMode>,
    #[serde(skip_serializing_if = "Option::is_none")]
    protected_screen: Option<&'a ProtectedScreen>,
    #[serde(skip_serializing_if = "Option::is_none")]
    capture_shows_protected_screens: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    guidance: Option<String>,
    session_id: &'a str,
    generation: u64,
    captured_at_monotonic_nanoseconds: u64,
    metadata: &'a ResponseMetadata,
}

async fn screenshot(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: ScreenshotArguments = decode(arguments, &["deviceId", "vision", "level", "resolution"])?;
    let level = match arguments.level {
        None => None,
        Some(_) if arguments.vision.is_none() => return refuse("level requires vision."),
        Some(level) => match VisualAccessibilityLevel::new(level) {
            Some(level) => Some(level),
            None => return refuse("level must be 0 through 10."),
        },
    };
    let device = context.device(arguments.device_id.as_deref())?;
    let capture = context.client.capture_screen_image(&device).await?;
    let protection = protection_of(&context, &capture).await;
    let screen = protection.as_ref().and_then(|protection| protection.protected_screen.as_ref());
    let shows = protection.as_ref().map(|protection| protection.capture_shows_protected_screens);
    let simulation = arguments.vision.map(|mode| VisualAccessibilitySimulation::with_level(mode, level));
    let (resolution, format) = match arguments.resolution {
        Some(api::ScreenImageResolution::Native) => (ScreenImageResolution::Native, ScreenImageFormat::Png),
        _ => (ScreenImageResolution::Default, ScreenImageFormat::Jpeg),
    };
    // Decoding and drawing the picture takes long enough to hold up the other calls of the session.
    let drawn = tokio::task::spawn_blocking(move || {
        let image = capture.delivered_image(simulation.as_ref(), resolution, format);
        (capture, image)
    });
    let (capture, image) = drawn.await.map_err(|_| ToolFailure::Unexpected("ScreenImageError"))?;
    let image = image?;
    let output = ScreenshotOutput {
        device_id: &capture.device_id,
        geometry: &capture.geometry,
        sha256: &capture.sha256,
        vision: arguments.vision,
        protected_screen: screen,
        capture_shows_protected_screens: shows,
        guidance: screen.map(|screen| protected_screen_guidance(screen, shows.unwrap_or(false))),
        session_id: &capture.session_id,
        generation: capture.generation,
        captured_at_monotonic_nanoseconds: capture.captured_at_monotonic_nanoseconds,
        metadata: &capture.metadata,
    };
    let seen = match arguments.vision {
        Some(vision) => format!(" as {} vision sees it", vision.as_str()),
        None => String::new(),
    };
    let note = match screen {
        Some(screen) => format!(" Protected screen: {}.", screen.kind.as_str()),
        None => String::new(),
    };
    let text = format!("Read the screen of {}{seen}.{note}", capture.device_id);
    result::image(&text, &image.data, image.mime_type, structured(&output)?, Vec::new())
}

/// Whether part of the picture is black on purpose. Only an emulator is asked, and a failed read
/// leaves the picture without the note.
async fn protection_of(context: &ToolContext, capture: &ScreenCapture) -> Option<ProtectedScreenResult> {
    if !capture.device_id.starts_with("android-emulator:") {
        return None;
    }
    match context.client.protected_screen_result(&capture.device_id).await {
        Ok(result) => Some(result),
        Err(error) => {
            LOG.debug(
                "mcp_screenshot_protected_screen_read_failed",
                &[("device", LogValue::id(&capture.device_id)), ("error", LogValue::error(&error))],
            );
            None
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SnapshotArguments {
    device_id: Option<String>,
    application_id: Option<String>,
    format: Option<PerceptionFormat>,
    include: Option<Vec<api::PerceptionLayer>>,
}

async fn read_snapshot(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: SnapshotArguments = decode(arguments, &["deviceId", "applicationId", "format", "include"])?;
    let device = context.device(arguments.device_id.as_deref())?;
    let include = arguments.include.unwrap_or_default();
    let snapshot = context
        .client
        .capture_agent_perception_snapshot(&device, arguments.application_id.as_deref(), &include)
        .await?;
    context.observations.record_snapshot(&snapshot, Some(&device));
    let format = arguments.format.unwrap_or(PerceptionFormat::Compact);
    answer(&PerceptionCompactRenderer::summary(&snapshot), &ScreenBrief::new(&snapshot, format))
}

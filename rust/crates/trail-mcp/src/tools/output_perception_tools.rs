//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::tool::Annotations;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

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
            (
                "credential",
                schema::enumeration(&values::<ProtectedScreenCredential>()),
            ),
            ("keyboardShown", schema::boolean()),
            (
                "kind",
                schema::enumeration(&values::<ProtectedScreenKind>()),
            ),
            ("packageName", schema::string()),
        ],
        &["kind"],
    )
}

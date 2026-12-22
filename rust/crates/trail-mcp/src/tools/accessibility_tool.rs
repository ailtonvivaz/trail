//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::{self, decode};
use crate::common;
use crate::result::{MAXIMUM_STRUCTURED_CONTENT_BYTES, ToolFailure, success};
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{
    Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse, required, structured,
};
use crate::values::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::json;
use std::path::{Path, PathBuf};
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    AccessibilitySettingKey, AccessibilitySettingState, AccessibilitySettingsReadMode, AccessibilityTreeDetail,
    AccessibilityTreeLayer, AccessibilityTreeResult, NormalizedPoint, ResponseMetadata,
};

pub(crate) fn get_accessibility_tree() -> Tool {
    Tool {
        name: "get_accessibility_tree".into(),
        title: "Get Accessibility Tree".into(),
        description: "Reads the canonical accessibility tree of one device, for accessibility work (use snapshot to drive the app). operation tree: detail standard (default) or full, applicationId keeps one app's elements; a tree too large to return is written to a JSON file in Trail's temporary folder and the result says where. operation hit_test: the element at a point.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("applicationId", json!({"description": "Keep only elements of this bundle identifier or package. Omit for the whole screen.","maxLength": 255,"type": "string"})),("detail", schema::described_enumeration("standard (default): empty wrapper groups collapsed, no platform names. full: whole hierarchy and platform names.", &values::<AccessibilityTreeDetail>())),("deviceId", support::device_id_schema()),("include", json!({"description": "Layers to keep beside the lean default (rarely needed): keyboard, offscreen (each says which side), system (status bar).","items": schema::enumeration(&values::<AccessibilityTreeLayer>()),"type": "array"})),("operation", schema::constant_string("tree"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("hit_test")),("point", schema::object(&[("x", schema::number()),("y", schema::number())], &["x","y"]))], &["operation","point"])]),
        annotations: support::read_only_annotations("Get Accessibility Tree"),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("applicationId", schema::string()),("collapsedElements", schema::integer_range(Some(1), None)),("detail", schema::enumeration(&values::<AccessibilityTreeDetail>())),("deviceId", schema::string()),("elementCount", schema::integer_range(Some(0), None)),("elements", schema::array(schema::object(&[("applicationId", schema::string()),("children", schema::array(json!({"$ref": "#/anyOf/0/properties/elements/items"}))),("coveredBy", schema::string()),("frame", common::screen_rect()),("hint", schema::string()),("id", schema::string()),("identifier", schema::string()),("label", schema::string()),("nativeRole", schema::string()),("offscreen", schema::enumeration(&values::<PerceptionOffscreenSide>())),("placeholder", schema::string()),("readingOrder", schema::integer_range(Some(1), None)),("role", schema::enumeration(&values::<AccessibilityElementRole>())),("roleDescription", schema::string()),("traits", schema::array(schema::string())),("value", schema::string())], &["id","role"]))),("filter", schema::object(&[("applicationId", schema::string()),("excludedElements", schema::integer_range(Some(0), None))], &["applicationId","excludedElements"])),("generation", schema::integer_range(Some(0), None)),("geometry", common::screen_geometry()),("keyboardElements", schema::integer_range(Some(1), None)),("layers", schema::array(schema::enumeration(&values::<AccessibilityTreeLayer>()))),("metadata", common::response_metadata()),("observedTraits", schema::array(schema::string())),("offscreenElements", schema::integer_range(Some(1), None)),("platform", schema::enumeration(&values::<DevicePlatform>())),("schemaVersion", schema::integer_range(Some(1), Some(1))),("screen", schema::object(&[("height", schema::number()),("width", schema::number())], &["width","height"])),("sessionId", schema::string()),("systemElements", schema::integer_range(Some(1), None)),("truncation", schema::enumeration(&["node_limit","depth_limit","probe_limit"]))], &["deviceId","sessionId","generation","metadata","schemaVersion","platform","detail","screen","observedTraits","elementCount","elements"]),schema::object(&[("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("geometry", common::screen_geometry()),("metadata", common::response_metadata()),("node", schema::object(&[("checkable", schema::boolean()),("checked", schema::boolean()),("depth", schema::integer_range(Some(0), None)),("enabled", schema::boolean()),("focused", schema::boolean()),("frameInScreenPoints", common::screen_rect()),("heading", schema::boolean()),("help", schema::string()),("identifier", schema::string()),("index", schema::integer_range(Some(0), None)),("label", schema::string()),("parentIndex", schema::integer_range(Some(0), None)),("placeholder", schema::string()),("role", schema::string()),("roleDescription", schema::string()),("secure", schema::boolean()),("selected", schema::boolean()),("subrole", schema::string()),("traitsRaw", schema::integer_range(Some(0), None)),("value", schema::string())], &["index","depth","secure"])),("point", schema::object(&[("x", schema::number()),("y", schema::number())], &["x","y"])),("sessionId", schema::string())], &["deviceId","sessionId","generation","metadata","point","geometry"]),schema::object(&[("applicationId", schema::string()),("byteCount", schema::integer_range(Some(0), None)),("detail", schema::enumeration(&values::<AccessibilityTreeDetail>())),("deviceId", schema::string()),("elementCount", schema::integer_range(Some(0), None)),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("path", schema::described_string("JSON file holding the whole tree.")),("platform", schema::enumeration(&values::<DevicePlatform>())),("reason", schema::enumeration(&["too_large"])),("schemaVersion", schema::integer_range(Some(1), Some(1))),("sessionId", schema::string()),("truncation", schema::enumeration(&["node_limit","depth_limit","probe_limit"]))], &["deviceId","sessionId","generation","metadata","schemaVersion","platform","detail","elementCount","path","byteCount","reason"])])),
        meta: None,
    }
}

pub(crate) fn get_accessibility_settings() -> Tool {
    Tool {
        name: "get_accessibility_settings".into(),
        title: "Get Accessibility Settings".into(),
        description: "Reads the accessibility settings catalog and current values of one device. The catalog lists only what the platform has, with its own raw steps (iOS text size XS…AX5; Android text size 0.85x…2x, display size in dpi). Change them with set_accessibility_settings.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"mode": schema::described_enumeration("Settings read mode. Defaults to full when omitted.", &values::<AccessibilitySettingsReadMode>()),"operation": schema::constant_string("settings")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("Get Accessibility Settings"),
        output_schema: Some(schema::root_object(&[("catalog", catalog_schema()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("mode", schema::enumeration(&values::<AccessibilitySettingsReadMode>())),("sessionId", schema::string()),("settings", settings_schema())], &["deviceId","sessionId","generation","metadata","mode","catalog","settings"])),
        meta: None,
    }
}

pub(crate) fn set_accessibility_settings() -> Tool {
    Tool {
        name: "set_accessibility_settings".into(),
        title: "Set Accessibility Settings".into(),
        description: "Changes accessibility settings on one device. operation apply_setting sets key to a value from the steps get_accessibility_settings lists; restore_settings writes back settings read earlier. Ask the person first: the device's setting changes.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("key", key_schema()),("operation", schema::constant_string("apply_setting")),("value", schema::described_string("One of the setting's acceptedValues from the settings catalog."))], &["operation","key","value"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("restore_settings")),("settings", settings_schema())], &["operation","settings"])]),
        annotations: support::mutating_annotations("Set Accessibility Settings", true, false),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("current", settings_schema_2()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("previous", settings_schema_2()),("sessionId", schema::string())], &["deviceId","sessionId","generation","metadata","previous","current"]),schema::object(&[("catalog", catalog_schema()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("mode", schema::enumeration(&values::<AccessibilitySettingsReadMode>())),("sessionId", schema::string()),("settings", settings_schema())], &["deviceId","sessionId","generation","metadata","mode","catalog","settings"])])),
        meta: None,
    }
}

pub(crate) fn restart_accessibility_service() -> Tool {
    Tool {
        name: "restart_accessibility_service".into(),
        title: "Restart Accessibility Service".into(),
        description: "Restarts a physical iPhone's silent accessibility service and answers recovered and elapsedMilliseconds. It kills the iPhone's axauditd (accessibility_service_unresponsive), the screen may be unreadable for a few seconds, and it needs the person's yes (confirm: true).".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"operation": schema::constant_string("restart_service")}),"required": [],"type": "object"})),
        annotations: support::mutating_annotations("Restart Accessibility Service", true, false),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("elapsedMilliseconds", schema::integer_range(Some(0), None)),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("recovered", schema::described_boolean("Whether the accessibility service answered again within the wait.")),("sessionId", schema::string())], &["deviceId","sessionId","generation","metadata","recovered","elapsedMilliseconds"])),
        meta: None,
    }
}

fn catalog_schema() -> Value {
    schema::array(schema::object(
        &[
            ("acceptedValues", schema::array(schema::string())),
            ("key", key_schema()),
            ("kind", schema::enumeration(&["toggle", "choice"])),
            ("note", schema::string()),
        ],
        &["key", "kind", "acceptedValues"],
    ))
}

fn key_schema() -> Value {
    schema::enumeration(&[
        "appearance",
        "text-size",
        "display-size",
        "bold-text",
        "increase-contrast",
        "reduce-motion",
        "reduce-transparency",
        "button-shapes",
        "invert-colors",
        "color-filter",
    ])
}

fn settings_schema() -> Value {
    schema::array(settings_schema_2())
}

fn settings_schema_2() -> Value {
    schema::object(
        &[
            ("key", key_schema()),
            ("reason", schema::string()),
            ("supported", schema::boolean()),
            ("value", schema::string()),
        ],
        &["key", "supported"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_accessibility_tree", ToolSplit::of(&["tree", "hit_test"]), run);
    handlers.split("get_accessibility_settings", ToolSplit::of(&["settings"]), run);
    handlers.split("set_accessibility_settings", ToolSplit::of(&["apply_setting", "restore_settings"]), run);
    handlers.split("restart_accessibility_service", ToolSplit::of(&["restart_service"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    Tree,
    HitTest,
    Settings,
    ApplySetting,
    RestoreSettings,
    RestartService,
}

const OPERATIONS: &[(&str, Operation, &[&str])] = &[
    ("tree", Operation::Tree, &["deviceId", "detail", "applicationId", "include"]),
    ("hit_test", Operation::HitTest, &["deviceId", "point"]),
    ("settings", Operation::Settings, &["deviceId", "mode"]),
    ("apply_setting", Operation::ApplySetting, &["deviceId", "key", "value"]),
    ("restore_settings", Operation::RestoreSettings, &["deviceId", "settings"]),
    ("restart_service", Operation::RestartService, &["deviceId"]),
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    point: Option<PointArguments>,
    mode: Option<AccessibilitySettingsReadMode>,
    key: Option<AccessibilitySettingKey>,
    value: Option<String>,
    settings: Option<Vec<AccessibilitySettingState>>,
    detail: Option<AccessibilityTreeDetail>,
    application_id: Option<String>,
    include: Option<Vec<AccessibilityTreeLayer>>,
}

/// Read apart from the point itself, whose limits have a message of their own.
#[derive(Deserialize)]
struct PointArguments {
    x: f64,
    y: f64,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(&arguments, OPERATIONS, "Accessibility operation is invalid.")?;
    arguments::reject_unknown_keys(&arguments, &keys, None)?;
    match operation {
        Operation::HitTest => {
            arguments::object(arguments.get("point"), "point", &["x", "y"])?;
        }
        Operation::RestoreSettings => check_settings(arguments.get("settings"))?,
        _ => {}
    }
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    let client = &context.client;
    match operation {
        Operation::Tree => {
            let include =
                AccessibilityTreeLayer::wire_include(&arguments.include.unwrap_or_default()).unwrap_or_default();
            let detail = arguments.detail.unwrap_or(AccessibilityTreeDetail::Standard);
            let result = client
                .capture_accessibility_tree(&device, detail.into(), arguments.application_id.as_deref(), &include)
                .await?;
            tree_answer(&result)
        }
        Operation::HitTest => {
            let PointArguments { x, y } = required(arguments.point, "point")?;
            let result = client.accessibility_hit_test(&device, NormalizedPoint::new(x, y)?).await?;
            answer("Accessibility hit test completed.", &result)
        }
        Operation::Settings => {
            let mode = arguments.mode.unwrap_or(AccessibilitySettingsReadMode::Full);
            answer("Accessibility settings read.", &client.accessibility_settings(&device, mode.into()).await?)
        }
        Operation::ApplySetting => {
            let key = required(arguments.key, "key")?;
            let value = required(arguments.value, "value")?;
            let result = client.apply_accessibility_setting(&device, key.into(), &value).await?;
            answer("Accessibility setting applied.", &result)
        }
        Operation::RestoreSettings => {
            let settings = required(arguments.settings, "settings")?;
            let result = client.restore_accessibility_settings(&device, &settings).await?;
            answer("Accessibility settings restored.", &result)
        }
        Operation::RestartService => {
            let result = client.restart_accessibility_service(&device).await?;
            let text = if result.recovered {
                "Accessibility service restarted and answering again."
            } else {
                "Accessibility service restarted but did not answer again within the wait."
            };
            answer(text, &result)
        }
    }
}

fn check_settings(value: Option<&Value>) -> Result<(), ToolFailure> {
    let settings = match required(value, "settings")? {
        Value::Array(settings) => settings,
        _ => return refuse("Argument settings must be an array."),
    };
    for (index, setting) in settings.iter().enumerate() {
        arguments::object(Some(setting), &format!("settings[{index}]"), &["key", "value", "supported", "reason"])?;
    }
    Ok(())
}

/// The tree, or the file it was written to when it is larger than an answer can be.
fn tree_answer(result: &AccessibilityTreeResult) -> ToolAnswer {
    let output = structured(result)?;
    let data = output.to_string().into_bytes();
    let count = result.element_count;
    if data.len() <= MAXIMUM_STRUCTURED_CONTENT_BYTES {
        let subject = result.application_id.as_deref().unwrap_or(&result.platform);
        return success(&format!("{count} accessibility elements on {subject}."), output, Vec::new());
    }
    let path = tree_file(result)?;
    write_whole(&path, &data).map_err(|_| {
        TrailClientError::new(TrailClientErrorCode::Internal, "Trail could not write the accessibility tree file.")
            .detail("path", path.display().to_string())
    })?;
    let written = path.display().to_string();
    answer(
        &format!("Wrote {count} accessibility elements ({} bytes) to {written}.", data.len()),
        &TreeFileOutput {
            device_id: &result.device_id,
            session_id: &result.session_id,
            generation: result.generation,
            schema_version: result.schema_version,
            platform: &result.platform,
            application_id: result.application_id.as_deref(),
            detail: result.detail,
            element_count: count,
            truncation: result.truncation.as_deref(),
            path: &written,
            byte_count: data.len(),
            reason: "too_large",
            metadata: &result.metadata,
        },
    )
}

/// One file per device, session generation and detail, in a folder only this user reads.
fn tree_file(result: &AccessibilityTreeResult) -> Result<PathBuf, ToolFailure> {
    let folder = std::env::temp_dir().join("trail-accessibility-trees");
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(&folder).map_err(|_| {
        TrailClientError::new(
            TrailClientErrorCode::Internal,
            "Trail could not create the folder for the accessibility tree file.",
        )
        .detail("path", folder.display().to_string())
    })?;
    let device: String =
        result.device_id.chars().map(|character| if character.is_alphanumeric() { character } else { '-' }).collect();
    Ok(folder.join(format!("{device}-g{}-{}.json", result.generation, result.detail.as_str())))
}

/// Writes beside `path` and renames, so a reader never finds half a file.
fn write_whole(path: &Path, data: &[u8]) -> std::io::Result<()> {
    let partial = path.with_extension(format!("{}.partial", uuid::Uuid::new_v4()));
    let written = std::fs::write(&partial, data).and_then(|()| std::fs::rename(&partial, path));
    if written.is_err() {
        // The write already failed and is what the caller reports; the leftover may not exist.
        let _ = std::fs::remove_file(&partial);
    }
    written
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TreeFileOutput<'a> {
    device_id: &'a str,
    session_id: &'a str,
    generation: u64,
    schema_version: i64,
    platform: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    application_id: Option<&'a str>,
    detail: AccessibilityTreeDetail,
    element_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    truncation: Option<&'a str>,
    path: &'a str,
    byte_count: usize,
    reason: &'static str,
    metadata: &'a ResponseMetadata,
}

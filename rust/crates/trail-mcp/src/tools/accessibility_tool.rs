//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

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

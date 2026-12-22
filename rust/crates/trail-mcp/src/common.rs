//! Schemas several tools publish.

use serde_json::Value;

use crate::schema;
use crate::values::*;

/// The device's screen reader, as receipts, snapshots and the device list carry it.
pub fn screen_reader_state() -> Value {
    schema::object(
        &[
            ("enabled", schema::boolean()),
            ("reader", schema::enumeration(&values::<ScreenReaderKind>())),
            (
                "variant",
                schema::enumeration(&values::<ScreenReaderVariant>()),
            ),
            (
                "installedVariants",
                schema::array(schema::enumeration(&values::<ScreenReaderVariant>())),
            ),
        ],
        &["enabled", "reader"],
    )
}

pub fn response_metadata() -> Value {
    schema::object(
        &[
            (
                "protocolVersion",
                schema::object(
                    &[
                        ("major", schema::integer_range(Some(0), None)),
                        ("minor", schema::integer_range(Some(0), None)),
                    ],
                    &["major", "minor"],
                ),
            ),
            ("correlationId", schema::string()),
        ],
        &["protocolVersion", "correlationId"],
    )
}

/// Display a geometry was measured on (foldable posture, native-buffer rotation).
pub fn screen_display() -> Value {
    schema::object(
        &[
            ("identifier", schema::integer_range(Some(0), None)),
            ("panelCount", schema::integer_range(Some(1), None)),
            ("posture", schema::enumeration(&values::<DevicePosture>())),
            (
                "nativePixelSize",
                schema::object(
                    &[
                        ("width", schema::integer_range(Some(0), None)),
                        ("height", schema::integer_range(Some(0), None)),
                    ],
                    &["width", "height"],
                ),
            ),
            ("contentRotation", schema::integer_range(Some(0), None)),
        ],
        &[
            "identifier",
            "panelCount",
            "nativePixelSize",
            "contentRotation",
        ],
    )
}

/// The display's official rounded-corner radii in upright pixels.
pub fn screen_corner_radii() -> Value {
    schema::object(
        &[
            ("topLeft", schema::number_range(Some(0.0), None)),
            ("topRight", schema::number_range(Some(0.0), None)),
            ("bottomRight", schema::number_range(Some(0.0), None)),
            ("bottomLeft", schema::number_range(Some(0.0), None)),
        ],
        &["topLeft", "topRight", "bottomRight", "bottomLeft"],
    )
}

pub fn error_detail() -> Value {
    schema::object(
        &[("key", schema::string()), ("value", schema::string())],
        &["key", "value"],
    )
}

pub fn safe_diagnostic() -> Value {
    schema::object(
        &[
            ("code", schema::string()),
            ("message", schema::string()),
            ("fields", schema::array(error_detail())),
        ],
        &["code", "message", "fields"],
    )
}

pub fn diagnostics() -> Value {
    schema::array(safe_diagnostic())
}

pub fn screen_rect() -> Value {
    schema::object(
        &[
            ("x", schema::number()),
            ("y", schema::number()),
            ("width", schema::number_range(Some(0.0), None)),
            ("height", schema::number_range(Some(0.0), None)),
        ],
        &["x", "y", "width", "height"],
    )
}

pub fn screen_geometry() -> Value {
    schema::object(
        &[
            ("viewportInScreenPoints", screen_rect()),
            (
                "pixelSize",
                schema::object(
                    &[
                        ("width", schema::integer_range(Some(0), None)),
                        ("height", schema::integer_range(Some(0), None)),
                    ],
                    &["width", "height"],
                ),
            ),
            ("scale", schema::number_range(Some(0.0), None)),
            (
                "orientation",
                schema::enumeration(&values::<ScreenOrientation>()),
            ),
            (
                "devicePhysicalOrientation",
                schema::enumeration(&values::<DevicePhysicalOrientation>()),
            ),
            ("display", screen_display()),
            ("cornerRadii", screen_corner_radii()),
        ],
        &["viewportInScreenPoints", "scale", "orientation"],
    )
}

/// Text the agent projection shows is cut to 80 characters, ending in `…`.
const CLIPPED_TEXT: usize = 80;

pub fn agent_perception_element() -> Value {
    schema::object(
        &[
            ("elementId", schema::string()),
            ("stableId", schema::string()),
            ("index", schema::integer_range(Some(0), None)),
            ("depth", schema::integer_range(Some(0), Some(0))),
            ("role", schema::enumeration(&values::<PerceptionRole>())),
            ("platformRole", schema::bounded_string(CLIPPED_TEXT)),
            ("accessibilityIdentifier", schema::string()),
            ("label", schema::bounded_string(CLIPPED_TEXT)),
            ("title", schema::bounded_string(CLIPPED_TEXT)),
            ("value", schema::bounded_string(CLIPPED_TEXT)),
            ("placeholder", schema::bounded_string(CLIPPED_TEXT)),
            ("frameInScreenPoints", screen_rect()),
            ("enabled", schema::boolean()),
            ("focused", schema::boolean()),
            ("selected", schema::boolean()),
            ("heading", schema::boolean()),
            ("checkable", schema::boolean()),
            ("checked", schema::boolean()),
            // Only on a `window`: who draws the system surface whose elements follow it.
            ("systemOwner", schema::string()),
            (
                "clippedFields",
                schema::bounded_array(
                    schema::enumeration(&values::<PerceptionClippedField>()),
                    PerceptionClippedField::ALL.len(),
                ),
            ),
            // Whether a tap reaches it now: past the screen (scroll first) or under something.
            (
                "offscreen",
                schema::enumeration(&values::<PerceptionOffscreenSide>()),
            ),
            ("coveredBy", schema::string()),
        ],
        &[
            "elementId",
            "stableId",
            "role",
            "platformRole",
            "frameInScreenPoints",
            "enabled",
        ],
    )
}

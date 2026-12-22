//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;

pub(crate) fn list_devices() -> Tool {
    Tool {
        name: "list_devices".into(),
        title: "List devices".into(),
        description: "Lists the devices Trail discovers. displayState is the state to show (starting, stopping, off, disconnected, inUseByOtherTrail, needsAttention, connected, on, opening, inUse, reconnecting, failed); A known physical device stays listed, with presence and lastSeenMilliseconds, until forget_device; use_device keeps one open. Start a simulator or emulator with start_device; stop or restart it with stop_device.".into(),
        input_schema: schema::root_object(&[("operation", schema::constant_string("list"))], &[]),
        annotations: support::read_only_annotations("List devices"),
        output_schema: Some(schema::root_object(&[("devices", schema::array(schema::object(&[("environment", schema::enumeration(&["simulator","emulator","physical"])),("lock", schema::enumeration(&values::<DeviceLockState>())),("model", schema::described_string("Absent when it is the name.")),("name", schema::string()),("platform", schema::enumeration(&values::<DevicePlatform>())),("ref", schema::string()),("screenReader", schema::enumeration(&values::<ScreenReaderKind>())),("state", schema::enumeration(&values::<DeviceBriefState>())),("transport", schema::enumeration(&values::<DeviceBriefTransport>())),("use", schema::enumeration(&values::<DeviceBriefUse>()))], &["ref","name","platform","environment","state","use"]))),("diagnostics", common::diagnostics()),("notConfigured", schema::array(schema::object(&[("adapterId", schema::string()),("platform", schema::enumeration(&values::<DevicePlatform>())),("reason", schema::enumeration(&values::<HostPlatformSetupReason>()))], &["adapterId","platform","reason"])))], &["devices"])),
        meta: None,
    }
}

pub(crate) fn start_device() -> Tool {
    Tool {
        name: "start_device".into(),
        title: "Start a device".into(),
        description: "Starts (boots) a simulator or emulator in any state; a device already started is left as it is. A device with a screen lock comes back locked.".into(),
        input_schema: schema::root_object(&[("coldBoot", schema::described_boolean("Power an Android Emulator on instead of restoring its saved quickboot snapshot (the default after its first boot). Use it when a snapshot restore leaves the guest in a bad state.")),("deviceId", schema::described_string("Device to start: canonical ID, short reference, exact name, or unique platform, in any state.")),("operation", schema::constant_string("start"))], &["deviceId"]),
        annotations: support::mutating_annotations("Start a device", false, true),
        output_schema: Some(schema::root_object(&[("device", schema::string()),("state", schema::enumeration(&values::<DeviceBriefState>()))], &["device","state"])),
        meta: None,
    }
}

pub(crate) fn stop_device() -> Tool {
    Tool {
        name: "stop_device".into(),
        title: "Stop or restart a device".into(),
        description: "Stops (shuts down) or restarts (reboots, with operation restart) a simulator or emulator. Each accepts a device in any state; restarting a stopped device only starts it. A device with a screen lock comes back locked after a restart.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", schema::described_string("Device to stop: canonical ID, short reference, exact name, or unique platform, in any state.")),("operation", schema::constant_string("stop"))], &["operation","deviceId"]),schema::object(&[("deviceId", schema::described_string("Device to restart: canonical ID, short reference, exact name, or unique platform, in any state.")),("operation", schema::constant_string("restart"))], &["operation","deviceId"])]),
        annotations: support::mutating_annotations("Stop or restart a device", true, false),
        output_schema: Some(schema::root_object(&[("device", schema::string()),("state", schema::enumeration(&values::<DeviceBriefState>()))], &["device","state"])),
        meta: None,
    }
}

pub(crate) fn get_device_model() -> Tool {
    Tool {
        name: "get_device_model".into(),
        title: "Get the device 3D model".into(),
        description: "Describes the 3D model the daemon serves for a running foldable (kind, format, sha256, byteCount, sourceRevision, variants) without its bytes; `trail devices model <device> --out <file>` downloads it. A device without a hinge fails capability_unavailable (reason device_not_foldable); a foldable whose model the Mac lacks fails capability_unavailable (reason model_unavailable).".into(),
        input_schema: schema::root_object(&[("deviceId", schema::described_string("Running foldable device whose 3D model to describe: canonical ID, short reference, exact name, or unique platform.")),("operation", schema::constant_string("model"))], &["deviceId"]),
        annotations: support::read_only_annotations("Get the device 3D model"),
        output_schema: Some(schema::root_object(&[("byteCount", schema::integer_range(Some(1), None)),("deviceId", schema::string()),("format", schema::enumeration(&values::<DeviceModelFormat>())),("kind", schema::enumeration(&values::<DeviceModelKind>())),("metadata", common::response_metadata()),("sha256", schema::string()),("sourceRevision", schema::string()),("variants", schema::array(schema::string()))], &["deviceId","kind","format","sha256","byteCount","sourceRevision","variants","metadata"])),
        meta: None,
    }
}

pub(crate) fn list_sessions() -> Tool {
    Tool {
        name: "list_sessions".into(),
        title: "List Trail sessions".into(),
        description: "Lists the device sessions currently visible to Trail.".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("List Trail sessions"),
        output_schema: Some(schema::root_object(
            &[
                ("metadata", common::response_metadata()),
                ("sessions", schema::array(sessions_schema())),
            ],
            &["sessions", "metadata"],
        )),
        meta: None,
    }
}

pub(crate) fn probe_session() -> Tool {
    Tool {
        name: "probe_session".into(),
        title: "Probe a Trail session".into(),
        description: "Acquires, probes, and releases a finite Trail session for a selected device. If deviceLock is locked, stop and let the owner unlock privately. Never request, enter or store the PIN. If unlocking, wait for the device to become ready.".into(),
        input_schema: schema::root_object(&[("deviceId", schema::described_string("Optional device selector: canonical ID, short reference, exact name, or unique platform. Overrides TRAIL_DEVICE and automatic selection."))], &[]),
        annotations: support::read_only_annotations("Probe a Trail session"),
        output_schema: Some(schema::root_object(&[("deviceLock", schema::described_enumeration("locked: the lock screen shows (screenshots and input work, the rest waits); unlocking: retry shortly; unlocked: fully usable. Absent when the platform has no such lock.", &values::<DeviceLockState>())),("metadata", common::response_metadata()),("released", schema::boolean()),("roundTripMilliseconds", schema::number_range(Some(0.0), None)),("session", sessions_schema())], &["session","released","roundTripMilliseconds","metadata"])),
        meta: None,
    }
}

fn sessions_schema() -> Value {
    schema::object(
        &[
            ("bootIdentity", schema::string()),
            (
                "claims",
                schema::array(schema::object(
                    &[
                        ("claimId", schema::string()),
                        ("kind", schema::string()),
                        ("ownerId", schema::string()),
                    ],
                    &["claimId", "kind", "ownerId"],
                )),
            ),
            (
                "createdMonotonicNanoseconds",
                schema::integer_range(Some(0), None),
            ),
            ("daemonBootId", schema::string()),
            ("deviceId", schema::string()),
            ("generation", schema::integer_range(Some(0), None)),
            (
                "health",
                schema::enumeration(&["healthy", "degraded", "failed", "unknown"]),
            ),
            (
                "idleSinceMonotonicNanoseconds",
                schema::integer_range(Some(0), None),
            ),
            (
                "lastFailure",
                schema::enumeration(&values::<TrailClientErrorCode>()),
            ),
            (
                "owners",
                schema::array(schema::object(
                    &[
                        (
                            "acquiredMonotonicNanoseconds",
                            schema::integer_range(Some(0), None),
                        ),
                        ("clientInstanceId", schema::string()),
                        (
                            "clientKind",
                            schema::enumeration(&values::<TrailClientKind>()),
                        ),
                        ("correlationId", schema::string()),
                        ("operation", schema::string()),
                        ("ownerId", schema::string()),
                    ],
                    &[
                        "ownerId",
                        "clientKind",
                        "clientInstanceId",
                        "operation",
                        "correlationId",
                        "acquiredMonotonicNanoseconds",
                    ],
                )),
            ),
            (
                "readiness",
                schema::enumeration(&["notProbed", "probing", "ready", "failed"]),
            ),
            ("refcount", schema::integer_range(Some(0), None)),
            ("sessionId", schema::string()),
            ("staleReleaseCount", schema::integer_range(Some(0), None)),
            (
                "state",
                schema::enumeration(&["creating", "ready", "retiring", "quarantined"]),
            ),
        ],
        &[
            "deviceId",
            "sessionId",
            "daemonBootId",
            "generation",
            "state",
            "readiness",
            "owners",
            "claims",
            "refcount",
            "health",
            "createdMonotonicNanoseconds",
            "staleReleaseCount",
        ],
    )
}

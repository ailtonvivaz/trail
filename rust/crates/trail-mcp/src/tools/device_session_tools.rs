//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, no_arguments, refuse};
use crate::values::*;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use trail_client_models::{DeviceDescriptor, DeviceListBrief, DeviceLockState, DevicePowerBrief};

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
            &[("metadata", common::response_metadata()), ("sessions", schema::array(sessions_schema()))],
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
                    &[("claimId", schema::string()), ("kind", schema::string()), ("ownerId", schema::string())],
                    &["claimId", "kind", "ownerId"],
                )),
            ),
            ("createdMonotonicNanoseconds", schema::integer_range(Some(0), None)),
            ("daemonBootId", schema::string()),
            ("deviceId", schema::string()),
            ("generation", schema::integer_range(Some(0), None)),
            ("health", schema::enumeration(&["healthy", "degraded", "failed", "unknown"])),
            ("idleSinceMonotonicNanoseconds", schema::integer_range(Some(0), None)),
            ("lastFailure", schema::enumeration(&values::<TrailClientErrorCode>())),
            (
                "owners",
                schema::array(schema::object(
                    &[
                        ("acquiredMonotonicNanoseconds", schema::integer_range(Some(0), None)),
                        ("clientInstanceId", schema::string()),
                        ("clientKind", schema::enumeration(&values::<TrailClientKind>())),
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
            ("readiness", schema::enumeration(&["notProbed", "probing", "ready", "failed"])),
            ("refcount", schema::integer_range(Some(0), None)),
            ("sessionId", schema::string()),
            ("staleReleaseCount", schema::integer_range(Some(0), None)),
            ("state", schema::enumeration(&["creating", "ready", "retiring", "quarantined"])),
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

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("list_devices", ToolSplit::of(&["list"]), run);
    handlers.split("start_device", ToolSplit::of(&["start"]), run);
    handlers.split("stop_device", ToolSplit::of(&["stop", "restart"]), run);
    handlers.split("get_device_model", ToolSplit::of(&["model"]), run);
    handlers.tool("list_sessions", sessions);
    handlers.tool("probe_session", probe);
}

#[derive(Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Operation {
    List,
    Start,
    Stop,
    Restart,
    Model,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    operation: Option<Operation>,
    device_id: Option<String>,
    cold_boot: Option<bool>,
}

impl Arguments {
    /// These act on a device by name: none is chosen for the agent.
    fn device(&self, operation: &str) -> Result<&str, ToolFailure> {
        match self.device_id.as_deref() {
            Some(device) if !device.is_empty() => Ok(device),
            _ => refuse(format!("Device {operation} requires deviceId.")),
        }
    }
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let keys: &[&str] = match arguments.get("operation").map(|operation| operation.as_str()) {
        None | Some(Some("list")) => &["operation"],
        Some(Some("start")) => &["operation", "deviceId", "coldBoot"],
        Some(_) => &["operation", "deviceId"],
    };
    let arguments: Arguments = decode(arguments, keys)?;
    let client = &context.client;
    match arguments.operation.unwrap_or(Operation::List) {
        Operation::List => {
            let list = client.devices().await?;
            let text = format!("Found {}.", counted(list.devices.len(), "device"));
            answer(&text, &DeviceListBrief::new(&list, &BTreeMap::<String, DeviceLockState>::new()))
        }
        Operation::Start => {
            let cold = arguments.cold_boot.unwrap_or(false);
            let receipt = client.start_device(arguments.device("start")?, cold).await?;
            let state = if receipt.already_started { "was already started" } else { "started" };
            answer(&changed(&receipt.device, state), &DevicePowerBrief::from(&receipt))
        }
        Operation::Stop => {
            let receipt = client.stop_device(arguments.device("stop")?).await?;
            let state = if receipt.already_stopped { "was already stopped" } else { "stopped" };
            answer(&changed(&receipt.device, state), &DevicePowerBrief::from(&receipt))
        }
        Operation::Restart => {
            let receipt = client.restart_device(arguments.device("restart")?).await?;
            let state = if receipt.was_stopped { "was stopped and is now started" } else { "restarted" };
            answer(&changed(&receipt.device, state), &DevicePowerBrief::from(&receipt))
        }
        Operation::Model => {
            let model = client.resolve_device_model(arguments.device("model")?).await?;
            let (kind, format) = (model.kind.as_str(), model.format.as_str());
            answer(
                &format!("{kind} {format} model, {} bytes, sha256 {}.", model.byte_count, model.sha256),
                &json!({
                    "deviceId": model.device_id,
                    "kind": kind,
                    "format": format,
                    "sha256": model.sha256,
                    "byteCount": model.byte_count,
                    "sourceRevision": model.source_revision,
                    "variants": model.variants,
                    "metadata": model.metadata,
                }),
            )
        }
    }
}

fn changed(device: &DeviceDescriptor, state: &str) -> String {
    format!("{} ({}) {state}.", device.name, device.reference)
}

fn counted(count: usize, noun: &str) -> String {
    format!("{count} Trail {noun}{}", if count == 1 { "" } else { "s" })
}

async fn sessions(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    let list = context.client.sessions().await?;
    answer(&format!("Found {}.", counted(list.sessions.len(), "session")), &list)
}

async fn probe(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let device = context.only_device(arguments)?;
    let probe = context.client.probe_session(&device).await?;
    let lock = match probe.device_lock {
        Some(DeviceLockState::Locked) => {
            " The device is locked. Stop and ask the user to unlock it privately. Never request, enter or store the PIN."
        }
        Some(DeviceLockState::Unlocking) => " The device was just unlocked; Trail is preparing it, retry shortly.",
        Some(DeviceLockState::Unlocked) | None => "",
    };
    let session = &probe.session;
    answer(&format!("Probed Trail session {} for {}.{lock}", session.session_id, session.device_id), &probe)
}

//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments};
use crate::values::*;
use serde::Serialize;
use serde_json::Value;
use serde_json::json;
use trail_base::this_host;
use trail_client::modeled_error;
use trail_client_models::{
    DeviceEnvironment, HostReadinessProbe, HostReadinessReport, HostReadinessStatus, ReadinessCheckStatus,
    TrailPlatformSetupSnapshot, TrailPlatformSetupUnavailable,
};

pub(crate) fn run_doctor() -> Tool {
    Tool {
        name: "run_doctor".into(),
        title: concat!("Check ", this_host!(), " for Trail").into(),
        description: concat!("Read-only environment check, same result as `trail doctor`: whether Xcode (iOS) and the Android SDK (Android) can run Trail on ", this_host!(), ", how many devices each has, which toolchain was resolved, and the reason and setup step when a platform cannot run. `canUseTrail` is true when at least one platform is ready. When a check says the adb server was started by another program (fix adb-server, the CLI's `trail doctor --fix adb-server`), restart_adb_server restarts it; that needs the user's yes.").into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations(concat!("Check ", this_host!(), " for Trail")),
        output_schema: Some(schema::root_object(&[("canUseTrail", schema::boolean()),("configurationRequired", schema::boolean()),("metadata", common::response_metadata()),("pollExceptions", schema::array(schema::object(&[("code", schema::string()),("intervalMilliseconds", schema::integer_range(Some(1), None)),("platforms", schema::array(schema::enumeration(&values::<DevicePlatform>()))),("reason", schema::string()),("topics", schema::array(schema::string()))], &["code","topics","platforms","intervalMilliseconds","reason"]))),("probes", schema::array(schema::object(&[("adapterId", schema::string()),("availableDeviceCount", schema::integer_range(Some(0), None)),("diagnostic", common::safe_diagnostic()),("environment", schema::described_enumeration("physical: the adapter of real hardware.", &["simulator","emulator","physical"])),("hostChecks", host_checks_schema()),("physicalDevices", schema::array(schema::object(&[("checks", host_checks_schema()),("deviceId", schema::string()),("name", schema::string())], &["deviceId","name","checks"]))),("platform", schema::enumeration(&values::<DevicePlatform>())),("setupReason", schema::enumeration(&values::<HostPlatformSetupReason>())),("shellFrameAdvisories", schema::array(schema::object(&[("declaredSkinPath", schema::string()),("deviceId", schema::string()),("hardwareModel", schema::string()),("repair", schema::object(&[("artSource", schema::string()),("configPath", schema::string()),("lines", schema::array(schema::string())),("skinPath", schema::string())], &["configPath","lines","skinPath"])),("state", schema::enumeration(&values::<DeviceShellFrameState>())),("unrepairableReason", schema::enumeration(&values::<DeviceShellFrameUnrepairableReason>()))], &["deviceId","state"]))),("status", schema::enumeration(&["ready","blocked","unavailable","notConfigured"])),("toolchain", schema::object(&[("build", schema::string()),("path", schema::string()),("payloadSkew", schema::object(&[("installedVersion", schema::string()),("repairCommand", schema::string())], &["installedVersion","repairCommand"])),("selection", schema::enumeration(&["developer_dir","xcode_select","android_sdk"])),("version", schema::string())], &["selection","path","version"]))], &["adapterId","platform","status","availableDeviceCount"]))),("setup", schema::object(&[("disk", schema::object(&[("freeBytes", schema::integer_range(Some(0), None)),("volume", schema::string())], &["freeBytes","volume"])),("platforms", schema::array(schema::object(&[("catalog", schema::object(&[("models", schema::array(schema::object(&[("id", schema::string()),("name", schema::string())], &["id","name"]))),("systems", schema::array(schema::object(&[("build", schema::string()),("downloadBytes", schema::integer_range(Some(0), None)),("installed", schema::boolean()),("unsupportedReason", unsupported_reason_schema()),("version", schema::string())], &["version","installed"])))], &["models","systems"])),("components", schema::array(schema::object(&[("id", schema::string()),("installed", schema::boolean()),("path", schema::string()),("version", schema::string())], &["id","installed"]))),("device", schema::object(&[("exists", schema::boolean()),("modelID", schema::string()),("name", schema::string())], &["name","exists"])),("job", schema::object(&[("bytesDone", schema::integer_range(Some(0), None)),("bytesPerSecond", schema::number_range(Some(0.0), None)),("bytesResumedFrom", schema::integer_range(Some(0), None)),("bytesTotal", schema::integer_range(Some(0), None)),("consecutiveFailures", schema::integer_range(Some(0), None)),("id", schema::string()),("outcome", json!({"oneOf": [schema::object(&[("succeeded", schema::object(&[], &[]))], &["succeeded"]),schema::object(&[("cancelled", schema::object(&[], &[]))], &["cancelled"]),schema::object(&[("interrupted", schema::object(&[], &[]))], &["interrupted"]),schema::object(&[("failed", schema::object(&[("_0", schema::enumeration(&["network","server","timeout","disk","tool","integrity","unknown"]))], &["_0"]))], &["failed"])]})),("phase", schema::enumeration(&["preparing","downloading","waiting_network","stalled","installing","creating","cancelling"])),("platform", schema::enumeration(&values::<DevicePlatform>())),("resumable", schema::boolean()),("startedAt", schema::described_string("ISO 8601.")),("stepIndex", schema::integer_range(Some(0), None)),("steps", schema::array(schema::enumeration(&["download","install","create_device"]))),("updatedAt", schema::described_string("ISO 8601."))], &["id","platform","steps","phase","consecutiveFailures","startedAt","updatedAt","resumable"])),("licenses", schema::array(schema::object(&[("accepted", schema::boolean()),("id", schema::string())], &["id","accepted"]))),("plan", schema::array(schema::object(&[("blockedBy", json!({"oneOf": [schema::object(&[("insufficientDisk", schema::object(&[("freeBytes", schema::integer_range(Some(0), None)),("needBytes", schema::integer_range(Some(0), None))], &["needBytes","freeBytes"]))], &["insufficientDisk"]),schema::object(&[("toolchain", schema::object(&[("reason", unsupported_reason_schema())], &["reason"]))], &["toolchain"]),schema::object(&[("deviceInUse", schema::object(&[("deviceID", schema::string())], &["deviceID"]))], &["deviceInUse"])]})),("component", schema::string()),("downloadBytes", schema::integer_range(Some(0), None)),("kind", schema::enumeration(&["download","install","create_device"])),("peakDiskBytes", schema::integer_range(Some(0), None))], &["kind"]))),("platform", schema::enumeration(&values::<DevicePlatform>())),("reason", unsupported_reason_schema()),("status", schema::enumeration(&["checking","ready","needs_action","unsupported"])),("system", schema::object(&[("build", schema::string()),("installed", schema::boolean()),("name", schema::string()),("version", schema::string())], &["name","version","installed"])),("toolchain", schema::object(&[("minimumVersion", schema::string()),("name", schema::string()),("path", schema::string()),("version", schema::string())], &["name","version"]))], &["platform","status","plan","licenses","components"])))], &["platforms","disk"])),("setupUnavailable", schema::object(&[("code", schema::string()),("message", schema::string())], &["code","message"]))], &["canUseTrail","configurationRequired","probes","pollExceptions","metadata"])),
        meta: None,
    }
}

fn host_checks_schema() -> Value {
    schema::array(schema::object(
        &[
            ("code", schema::string()),
            ("diagnostic", common::safe_diagnostic()),
            ("status", schema::enumeration(&values::<ReadinessCheckStatus>())),
        ],
        &["code", "status"],
    ))
}

fn unsupported_reason_schema() -> Value {
    schema::enumeration(&[
        "xcode_not_installed",
        "xcode_unsupported",
        "xcode_needs_first_launch",
        "macos_unsupported",
        "runtime_missing",
        "device_missing",
        "tools_missing",
        "tools_outdated",
        "apple_usb_service_missing",
        "apple_usb_service_stopped",
        "administrator_unreachable",
    ])
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("run_doctor", run);
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Output {
    #[serde(flatten)]
    report: HostReadinessReport,
    #[serde(skip_serializing_if = "Option::is_none")]
    setup: Option<TrailPlatformSetupSnapshot>,
    #[serde(skip_serializing_if = "Option::is_none")]
    setup_unavailable: Option<TrailPlatformSetupUnavailable>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    let report = context.client.host_readiness().await?;
    // The same platform setup detection `get_platform_setup` reads; a failed read is stated in the
    // text, never dropped.
    let (setup, setup_unavailable) = match context.client.platform_setup().await {
        Ok(setup) => (Some(setup), None),
        Err(error) => (None, Some(TrailPlatformSetupUnavailable::from(&modeled_error(error)))),
    };
    let text = summary(&report) + &setup_summary(setup.as_ref(), setup_unavailable.as_ref());
    answer(&text, &Output { report, setup, setup_unavailable })
}

fn setup_summary(
    setup: Option<&TrailPlatformSetupSnapshot>,
    failure: Option<&TrailPlatformSetupUnavailable>,
) -> String {
    let Some(setup) = setup else {
        let cause = failure.map_or("unknown error", |failure| failure.message.as_str()).trim_matches('.');
        return format!(" Setup state unavailable: {cause}.");
    };
    if setup.platforms.is_empty() {
        return String::new();
    }
    let platforms: Vec<String> = setup
        .platforms
        .iter()
        .map(|entry| {
            let state = entry.reason.as_ref().map_or(entry.status.as_str(), |reason| reason.as_str());
            format!("{} {state}", entry.platform.as_str())
        })
        .collect();
    format!(" Setup: {}; get_platform_setup has the plan.", platforms.join(", "))
}

fn summary(report: &HostReadinessReport) -> String {
    let verdict = if report.can_use_trail {
        concat!("Trail can run on ", this_host!())
    } else {
        concat!("Trail cannot run on ", this_host!())
    };
    let platforms: Vec<String> = report.probes.iter().map(probe_summary).collect();
    let platforms = if platforms.is_empty() { "no platform adapters".to_owned() } else { platforms.join(", ") };
    let mut text = format!("{verdict}; platforms: {platforms}.");
    let without_shell: Vec<_> = report.probes.iter().flat_map(|probe| &probe.shell_frame_advisories).collect();
    if !without_shell.is_empty() {
        let repairable = without_shell.iter().filter(|advisory| advisory.repair.is_some()).count();
        text += &format!(
            " {} device(s) whose configuration lacks its frame ({repairable} shown by Trail anyway; repair_device_frame repairs the Emulator's window).",
            without_shell.len()
        );
    }
    if !report.poll_exceptions.is_empty() {
        let codes: Vec<&str> = report.poll_exceptions.iter().map(|exception| exception.code.as_str()).collect();
        text += &format!(" Read on a timer (no platform event): {}; see pollExceptions.", codes.join(", "));
    }
    text
}

fn probe_summary(probe: &HostReadinessProbe) -> String {
    let platform = probe.platform.as_str();
    let device = if probe.environment == DeviceEnvironment::Physical { " device" } else { "" };
    let mut line = format!("{platform}{device} {}", probe.status.as_str());
    if probe.status == HostReadinessStatus::Ready {
        let count = probe.available_device_count;
        line += &format!(" ({count} {})", if count == 1 { "device" } else { "devices" });
    } else if let Some(diagnostic) = &probe.diagnostic {
        line += &format!(" [{}]", diagnostic.code);
    }
    let checks = probe.host_checks.iter().chain(probe.physical_devices.iter().flat_map(|device| &device.checks));
    let need_attention = checks.filter(|check| check.status != ReadinessCheckStatus::Passed).count();
    if need_attention > 0 {
        line += &format!(", {need_attention} check(s) need attention");
    }
    line
}

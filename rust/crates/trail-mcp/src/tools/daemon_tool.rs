//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments};
use crate::values::*;
use serde::Serialize;
use serde_json::Value;
use trail_base::this_host;
use trail_client::mapped;
use trail_client_models::{DaemonHealth, HostReadinessReport};

pub(crate) fn get_daemon_status() -> Tool {
    Tool {
        name: "get_daemon_status".into(),
        title: "Inspect the Trail daemon".into(),
        description: concat!("Reports the running daemon's platform adapters (ready, degraded, unavailable, not configured) and whether ", this_host!(), " can run each platform, with the reason when it cannot.").into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("Inspect the Trail daemon"),
        output_schema: Some(schema::root_object(&[("health", schema::object(&[("adapters", schema::array(schema::object(&[("adapterId", schema::string()),("diagnostic", common::safe_diagnostic()),("status", schema::enumeration(&["ready","degraded","unavailable","notConfigured"]))], &["adapterId","status"]))),("daemonBootId", schema::string()),("metadata", common::response_metadata())], &["daemonBootId","adapters","metadata"])),("hostReadiness", schema::object(&[("canUseTrail", schema::boolean()),("configurationRequired", schema::boolean()),("metadata", common::response_metadata()),("pollExceptions", schema::array(schema::object(&[("code", schema::string()),("intervalMilliseconds", schema::integer_range(Some(1), None)),("platforms", schema::array(schema::enumeration(&values::<DevicePlatform>()))),("reason", schema::string()),("topics", schema::array(schema::string()))], &["code","topics","platforms","intervalMilliseconds","reason"]))),("probes", schema::array(schema::object(&[("adapterId", schema::string()),("availableDeviceCount", schema::integer_range(Some(0), None)),("diagnostic", common::safe_diagnostic()),("environment", schema::described_enumeration("physical: the adapter of real hardware.", &["simulator","emulator","physical"])),("hostChecks", host_checks_schema()),("physicalDevices", schema::array(schema::object(&[("checks", host_checks_schema()),("deviceId", schema::string()),("name", schema::string())], &["deviceId","name","checks"]))),("platform", schema::enumeration(&values::<DevicePlatform>())),("setupReason", schema::enumeration(&values::<HostPlatformSetupReason>())),("shellFrameAdvisories", schema::array(schema::object(&[("declaredSkinPath", schema::string()),("deviceId", schema::string()),("hardwareModel", schema::string()),("repair", schema::object(&[("artSource", schema::string()),("configPath", schema::string()),("lines", schema::array(schema::string())),("skinPath", schema::string())], &["configPath","lines","skinPath"])),("state", schema::enumeration(&values::<DeviceShellFrameState>())),("unrepairableReason", schema::enumeration(&values::<DeviceShellFrameUnrepairableReason>()))], &["deviceId","state"]))),("status", schema::enumeration(&["ready","blocked","unavailable","notConfigured"])),("toolchain", schema::object(&[("build", schema::string()),("path", schema::string()),("payloadSkew", schema::object(&[("installedVersion", schema::string()),("repairCommand", schema::string())], &["installedVersion","repairCommand"])),("selection", schema::enumeration(&["developer_dir","xcode_select","android_sdk"])),("version", schema::string())], &["selection","path","version"]))], &["adapterId","platform","status","availableDeviceCount"])))], &["canUseTrail","configurationRequired","probes","pollExceptions","metadata"]))], &["hostReadiness"])),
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

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_daemon_status", run);
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Output {
    #[serde(skip_serializing_if = "Option::is_none")]
    health: Option<DaemonHealth>,
    host_readiness: HostReadinessReport,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    let host_readiness = context.client.host_readiness().await?;
    let health: Option<DaemonHealth> = context.client.daemon_health().await?.map(mapped).transpose()?;
    let usable = if host_readiness.can_use_trail {
        concat!("Trail can run on ", this_host!())
    } else {
        concat!("Trail cannot run on ", this_host!())
    };
    let adapters = match &health {
        None => "daemon not running".to_owned(),
        Some(health) => {
            let adapters: Vec<String> = health
                .adapters
                .iter()
                .map(|adapter| format!("{} {}", adapter.adapter_id, adapter.status.as_str()))
                .collect();
            adapters.join(", ")
        }
    };
    answer(&format!("{usable}; adapters: {adapters}."), &Output { health, host_readiness })
}

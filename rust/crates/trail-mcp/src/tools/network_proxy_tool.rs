//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::{self, decode, reject_unknown_keys};
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, required};
use serde::Deserialize;
use trail_client_models::NetworkProxyConfiguration;

pub(crate) fn get_network_proxy() -> Tool {
    Tool {
        name: "get_network_proxy".into(),
        title: "Get Network Proxy".into(),
        description: "Probes the Trail network proxy for one device and application: whether its traffic goes through the proxy. Configure or clear it with set_network_proxy.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("probe")),("trafficId", schema::string())], &["trafficId","applicationId"]),
        annotations: support::read_only_annotations("Get Network Proxy"),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("processId", schema::integer()),("reason", schema::string()),("sessionId", schema::string()),("trafficId", schema::string()),("verified", schema::boolean())], &["deviceId","sessionId","generation","verified","metadata"])),
        meta: None,
    }
}

pub(crate) fn set_network_proxy() -> Tool {
    Tool {
        name: "set_network_proxy".into(),
        title: "Set Network Proxy".into(),
        description: "Configures or clears the Trail network proxy for one device. Check it with get_network_proxy."
            .into(),
        input_schema: schema::root_one_of(vec![
            schema::object(
                &[
                    (
                        "configuration",
                        schema::object(
                            &[
                                ("applicationId", schema::string()),
                                (
                                    "caCertificatePath",
                                    schema::described_string(
                                        "Domain path passed to the Trail daemon without being read by MCP.",
                                    ),
                                ),
                                ("host", schema::described_string("Proxy host. Defaults to 127.0.0.1 when omitted.")),
                                ("port", schema::integer()),
                                ("trafficId", schema::string()),
                            ],
                            &["port", "trafficId", "applicationId"],
                        ),
                    ),
                    ("deviceId", support::device_id_schema()),
                    ("operation", schema::constant_string("configure")),
                ],
                &["operation", "configuration"],
            ),
            schema::object(
                &[("deviceId", support::device_id_schema()), ("operation", schema::constant_string("clear"))],
                &["operation"],
            ),
        ]),
        annotations: support::mutating_annotations("Set Network Proxy", false, true),
        output_schema: Some(schema::root_any_of(vec![
            schema::object(
                &[
                    ("caInstalled", schema::boolean()),
                    ("deviceId", schema::string()),
                    ("generation", schema::integer_range(Some(0), None)),
                    ("mechanism", schema::string()),
                    ("metadata", common::response_metadata()),
                    ("proxy", schema::string()),
                    ("requiresRelaunch", schema::boolean()),
                    ("sessionId", schema::string()),
                ],
                &[
                    "deviceId",
                    "sessionId",
                    "generation",
                    "proxy",
                    "mechanism",
                    "caInstalled",
                    "requiresRelaunch",
                    "metadata",
                ],
            ),
            schema::object(
                &[
                    ("cleared", schema::boolean()),
                    ("deviceId", schema::string()),
                    ("generation", schema::integer_range(Some(0), None)),
                    ("metadata", common::response_metadata()),
                    ("sessionId", schema::string()),
                ],
                &["deviceId", "sessionId", "generation", "cleared", "metadata"],
            ),
        ])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_network_proxy", ToolSplit::of(&["probe"]), run);
    handlers.split("set_network_proxy", ToolSplit::of(&["configure", "clear"]), run);
}

#[derive(Clone, Copy, PartialEq)]
enum Operation {
    Configure,
    Clear,
    Probe,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    configuration: Option<Configuration>,
    traffic_id: Option<String>,
    application_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Configuration {
    host: Option<String>,
    port: i64,
    ca_certificate_path: Option<String>,
    traffic_id: String,
    application_id: String,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("configure", Operation::Configure, &["deviceId", "configuration"]),
            ("clear", Operation::Clear, &["deviceId"]),
            ("probe", Operation::Probe, &["deviceId", "trafficId", "applicationId"]),
        ],
        "Network proxy operation is invalid.",
    )?;
    reject_unknown_keys(&arguments, &keys, None)?;
    if operation == Operation::Configure {
        arguments::object(
            arguments.get("configuration"),
            "configuration",
            &["host", "port", "caCertificatePath", "trafficId", "applicationId"],
        )?;
    }
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    match operation {
        Operation::Configure => {
            let configuration = required(arguments.configuration, "configuration")?;
            let configuration = NetworkProxyConfiguration::new(
                configuration.host.as_deref().unwrap_or(NetworkProxyConfiguration::LOCAL_HOST),
                configuration.port,
                configuration.ca_certificate_path,
                configuration.traffic_id,
                configuration.application_id,
            )?;
            let result = context.client.configure_network_proxy(&device, &configuration).await?;
            answer("Network proxy configured.", &result)
        }
        Operation::Clear => answer("Network proxy cleared.", &context.client.clear_network_proxy(&device).await?),
        Operation::Probe => {
            let traffic = required(arguments.traffic_id, "trafficId")?;
            let application = required(arguments.application_id, "applicationId")?;
            let result = context.client.probe_network_proxy(&device, &traffic, &application).await?;
            answer("Network proxy probe completed.", &result)
        }
    }
}

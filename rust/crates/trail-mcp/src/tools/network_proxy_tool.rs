//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;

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

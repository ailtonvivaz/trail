//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

pub(crate) fn get_network_traffic() -> Tool {
    Tool {
        name: "get_network_traffic".into(),
        title: "Get Network Traffic".into(),
        description: "Reads the state of daemon-owned Trail network traffic. The source is always reported in `source`: `javascript` for a React Native app in Debug with a reachable Metro (read from its JavaScript, no proxy; `inspector` says which Metro), `proxy` for any other app. Start or stop it with set_network_traffic.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"operation": schema::constant_string("state")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("Get Network Traffic"),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("caInstalled", schema::boolean()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("inspector", inspector_schema()),("lifecycle", schema::enumeration(&values::<NetworkTrafficLifecycle>())),("mechanism", schema::string()),("metadata", common::response_metadata()),("openConnectionCount", schema::integer_range(Some(0), None)),("proxy", schema::string()),("reason", schema::string()),("requiresRelaunch", schema::boolean()),("sessionId", schema::string()),("source", schema::enumeration(&values::<NetworkTrafficSource>())),("trafficId", schema::string()),("verified", schema::boolean())], &["deviceId","lifecycle","openConnectionCount","metadata"])),
        meta: None,
    }
}

pub(crate) fn set_network_traffic() -> Tool {
    Tool {
        name: "set_network_traffic".into(),
        title: "Set Network Traffic".into(),
        description: "Starts or stops daemon-owned Trail network traffic. The source is automatic and always reported in `source`: `javascript` for a React Native app in Debug with a reachable Metro (read from its JavaScript, no proxy; `inspector` says which Metro), `proxy` for any other app. A proxy start may answer `reattach-required`: pass `relaunch: true` to relaunch the app and return once it intercepts. Network conditions exist only with the proxy.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("start")),("relaunch", schema::described_boolean("Relaunch the app when the traffic needs it to attach, then wait until it intercepts.")),("trafficId", schema::string())], &["operation","applicationId"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("stop"))], &["operation"])]),
        annotations: support::mutating_annotations("Set Network Traffic", false, false),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("caInstalled", schema::boolean()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("inspector", inspector_schema()),("lifecycle", schema::enumeration(&values::<NetworkTrafficLifecycle>())),("mechanism", schema::string()),("metadata", common::response_metadata()),("openConnectionCount", schema::integer_range(Some(0), None)),("proxy", schema::string()),("reason", schema::string()),("requiresRelaunch", schema::boolean()),("sessionId", schema::string()),("source", schema::enumeration(&values::<NetworkTrafficSource>())),("trafficId", schema::string()),("verified", schema::boolean())], &["deviceId","lifecycle","openConnectionCount","metadata"])),
        meta: None,
    }
}

fn inspector_schema() -> Value {
    schema::object(
        &[
            ("endpoint", schema::string()),
            ("reactNativeVersion", schema::string()),
            ("targetId", schema::string()),
        ],
        &["endpoint", "targetId"],
    )
}

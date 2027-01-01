//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, required};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use trail_client_models::NetworkTrafficLifecycle;

pub(crate) fn get_network_traffic() -> Tool {
    Tool {
        name: "get_network_traffic".into(),
        title: "Get Network Traffic".into(),
        description: "Reads the state of daemon-owned Trail network traffic. The source is always reported in `source`: `javascript` for React Native via Metro, `debug` for a running app that allows it on a phone (HttpURLConnection in a debuggable Android app, or the HTTP requests of an app signed for development on an iPhone or iPad), or `proxy` for intercepted traffic. Start or stop it with set_network_traffic.".into(),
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
        description: "Starts or stops daemon-owned Trail network traffic. The source is automatic and always reported in `source`: `javascript` for React Native via Metro, `debug` for a running app that allows it on a phone (HttpURLConnection in a debuggable Android app, or the HTTP requests of an app signed for development on an iPhone or iPad), or `proxy` for intercepted traffic. A proxy start may answer `reattach-required`: pass `relaunch: true` to relaunch the app and return once it intercepts. Network conditions exist only with the proxy. On an iPhone or iPad, Trail asks iOS to record only the selected app; requests of other apps that still come are discarded unread, before anything is saved, shown or logged.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("start")),("relaunch", schema::described_boolean("Relaunch the app when the traffic needs it to attach, then wait until it intercepts.")),("trafficId", schema::string())], &["operation","applicationId"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("stop"))], &["operation"])]),
        annotations: support::mutating_annotations("Set Network Traffic", false, false),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("caInstalled", schema::boolean()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("inspector", inspector_schema()),("lifecycle", schema::enumeration(&values::<NetworkTrafficLifecycle>())),("mechanism", schema::string()),("metadata", common::response_metadata()),("openConnectionCount", schema::integer_range(Some(0), None)),("proxy", schema::string()),("reason", schema::string()),("requiresRelaunch", schema::boolean()),("sessionId", schema::string()),("source", schema::enumeration(&values::<NetworkTrafficSource>())),("trafficId", schema::string()),("verified", schema::boolean())], &["deviceId","lifecycle","openConnectionCount","metadata"])),
        meta: None,
    }
}

fn inspector_schema() -> Value {
    schema::object(
        &[("endpoint", schema::string()), ("reactNativeVersion", schema::string()), ("targetId", schema::string())],
        &["endpoint", "targetId"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_network_traffic", ToolSplit::of(&["state"]), run);
    handlers.split("set_network_traffic", ToolSplit::of(&["start", "stop"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    Start,
    State,
    Stop,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    application_id: Option<String>,
    traffic_id: Option<String>,
    relaunch: Option<bool>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("start", Operation::Start, &["deviceId", "applicationId", "trafficId", "relaunch"]),
            ("state", Operation::State, &["deviceId"]),
            ("stop", Operation::Stop, &["deviceId"]),
        ],
        "Network traffic operation is invalid.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    let (state, text) = match operation {
        Operation::Start => {
            let application = required(arguments.application_id, "applicationId")?;
            let traffic = arguments.traffic_id.as_deref();
            let relaunch = arguments.relaunch.unwrap_or(false);
            let state = context.client.start_network_traffic(&device, &application, traffic, relaunch).await?;
            let text = if state.lifecycle == NetworkTrafficLifecycle::ReattachRequired {
                "Network traffic started; relaunch the app (relaunch: true) for its traffic to appear."
            } else {
                "Network traffic started."
            };
            (state, text)
        }
        Operation::State => (context.client.network_traffic_state(&device).await?, "Network traffic state read."),
        Operation::Stop => (context.client.stop_network_traffic(&device).await?, "Network traffic stopped."),
    };
    answer(text, &state)
}

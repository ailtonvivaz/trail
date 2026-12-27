//! The tools of this group: names, text, schemas and hints, and what each one does.

use serde::Deserialize;
use serde_json::Value;
use trail_base::this_host;
use trail_client_models::TrailWebMirrorStatus;

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments};

pub(crate) fn get_web() -> Tool {
    Tool {
        name: "get_web".into(),
        title: "Get Web Mirror".into(),
        description: concat!("Reads whether Trail's mirror page is on: a browser page on ", this_host!(), " where a person watches and controls the devices live. `url` is its address while it answers. Turn it on or off with set_web.").into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("Get Web Mirror"),
        output_schema: Some(status_schema()),
        meta: None,
    }
}

pub(crate) fn set_web() -> Tool {
    Tool {
        name: "set_web".into(),
        title: "Set Web Mirror".into(),
        description: concat!("Turns Trail's mirror page on or off, for a person to watch and control the devices in a browser on ", this_host!(), ". Open the returned `url` in your browser panel, or give it to the person. It answers only on ", this_host!(), ", without a password, and stays on after a restart. To read or drive a device yourself use snapshot and tap, not the page.").into(),
        input_schema: schema::root_object(&[("enabled", schema::described_boolean("True serves the page; false stops it and closes the open ones."))], &["enabled"]),
        annotations: support::mutating_annotations("Set Web Mirror", false, true),
        output_schema: Some(status_schema()),
        meta: None,
    }
}

fn status_schema() -> Value {
    schema::root_object(
        &[
            ("enabled", schema::boolean()),
            ("issue", schema::string()),
            ("listening", schema::boolean()),
            ("port", schema::integer_range(Some(1), None)),
            ("url", schema::string()),
        ],
        &["enabled", "listening", "port"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_web", read);
    handlers.tool("set_web", change);
}

async fn read(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    told(&context.client.web_mirror().await?)
}

#[derive(Deserialize)]
struct Arguments {
    enabled: bool,
}

async fn change(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["enabled"])?;
    told(&context.client.change_web_mirror(arguments.enabled).await?)
}

fn told(status: &TrailWebMirrorStatus) -> ToolAnswer {
    let text = match (&status.url, status.enabled) {
        (Some(url), _) => format!("The mirror page is on at {url}"),
        (None, true) => format!("The mirror page is on, but port {} is in use; set_web tries another.", status.port),
        (None, false) => "The mirror page is off.".to_owned(),
    };
    answer(&text, status)
}

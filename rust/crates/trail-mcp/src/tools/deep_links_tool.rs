//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use serde::Deserialize;
use serde_json::Value;

pub(crate) fn list_deep_links() -> Tool {
    Tool {
        name: "list_deep_links".into(),
        title: "List saved deep links".into(),
        description: "Lists the deep links saved for an application. Open one with open_url; save or delete with save_deep_link and delete_deep_link.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Application identifier (bundle ID on iOS, package name on Android).")),("operation", schema::constant_string("list"))], &["applicationId"]),
        annotations: support::read_only_annotations("List saved deep links"),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("links", links_schema()),("metadata", common::response_metadata())], &["applicationId","links","metadata"])),
        meta: None,
    }
}

pub(crate) fn save_deep_link() -> Tool {
    Tool {
        name: "save_deep_link".into(),
        title: "Save deep link".into(),
        description: "Saves a deep link for an application. Open one with open_url.".into(),
        input_schema: schema::root_object(
            &[
                (
                    "applicationId",
                    schema::described_string("Application identifier (bundle ID on iOS, package name on Android)."),
                ),
                ("name", schema::string()),
                ("operation", schema::constant_string("save")),
                ("url", schema::described_string("Absolute URL, including its scheme.")),
            ],
            &["applicationId", "name", "url"],
        ),
        annotations: support::mutating_annotations("Save deep link", false, true),
        output_schema: Some(schema::root_any_of(vec![output_schema_schema(), output_schema_schema_2()])),
        meta: None,
    }
}

pub(crate) fn delete_deep_link() -> Tool {
    Tool {
        name: "delete_deep_link".into(),
        title: "Delete deep link".into(),
        description: "Deletes a deep link saved for an application.".into(),
        input_schema: schema::root_object(
            &[
                (
                    "applicationId",
                    schema::described_string("Application identifier (bundle ID on iOS, package name on Android)."),
                ),
                ("linkId", schema::string()),
                ("operation", schema::constant_string("delete")),
            ],
            &["applicationId", "linkId"],
        ),
        annotations: support::mutating_annotations("Delete deep link", true, true),
        output_schema: Some(schema::root_any_of(vec![output_schema_schema(), output_schema_schema_2()])),
        meta: None,
    }
}

fn links_schema() -> Value {
    schema::array(schema::object(
        &[
            ("applicationId", schema::string()),
            ("createdAt", schema::string()),
            ("id", schema::string()),
            ("name", schema::string()),
            ("url", schema::string()),
        ],
        &["id", "applicationId", "name", "url", "createdAt"],
    ))
}

fn output_schema_schema() -> Value {
    schema::object(
        &[("applicationId", schema::string()), ("links", links_schema()), ("metadata", common::response_metadata())],
        &["applicationId", "links", "metadata"],
    )
}

fn output_schema_schema_2() -> Value {
    schema::object(
        &[
            ("applicationId", schema::string()),
            ("deleted", schema::boolean()),
            ("linkId", schema::string()),
            ("metadata", common::response_metadata()),
        ],
        &["applicationId", "linkId", "deleted", "metadata"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("list_deep_links", ToolSplit::of(&["list"]), run);
    handlers.split("save_deep_link", ToolSplit::of(&["save"]), run);
    handlers.split("delete_deep_link", ToolSplit::of(&["delete"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    List,
    Save,
    Delete,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    application_id: String,
    name: Option<String>,
    url: Option<String>,
    link_id: Option<String>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("list", Operation::List, &["applicationId"]),
            ("save", Operation::Save, &["applicationId", "name", "url"]),
            ("delete", Operation::Delete, &["applicationId", "linkId"]),
        ],
        "Deep link operation must be list, save, or delete.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let application = &arguments.application_id;
    match operation {
        Operation::List => {
            let links = context.client.saved_deep_links(application).await?;
            answer(&format!("Read {} saved deep links.", links.links.len()), &links)
        }
        Operation::Save => {
            let (Some(name), Some(url)) = (&arguments.name, &arguments.url) else {
                return refuse("Deep link save requires name and url.");
            };
            if !has_scheme(url) {
                return refuse("Deep link url must be absolute and include a scheme.");
            }
            let links = context.client.save_deep_link(application, name, url).await?;
            answer(&format!("Saved {name}."), &links)
        }
        Operation::Delete => {
            let Some(link) = &arguments.link_id else {
                return refuse("Deep link delete requires linkId.");
            };
            let deletion = context.client.delete_saved_deep_link(application, link).await?;
            let text = if deletion.deleted { format!("Deleted {link}.") } else { format!("No link {link} was saved.") };
            answer(&text, &deletion)
        }
    }
}

/// Whether `url` starts with a scheme, as every link an app opens does.
pub(super) fn has_scheme(url: &str) -> bool {
    url.split_once(':').is_some_and(|(scheme, _)| {
        scheme.starts_with(|first: char| first.is_ascii_alphabetic())
            && scheme.chars().all(|letter| letter.is_ascii_alphanumeric() || matches!(letter, '+' | '-' | '.'))
    })
}

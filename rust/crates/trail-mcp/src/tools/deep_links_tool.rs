//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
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
                    schema::described_string(
                        "Application identifier (bundle ID on iOS, package name on Android).",
                    ),
                ),
                ("name", schema::string()),
                ("operation", schema::constant_string("save")),
                (
                    "url",
                    schema::described_string("Absolute URL, including its scheme."),
                ),
            ],
            &["applicationId", "name", "url"],
        ),
        annotations: support::mutating_annotations("Save deep link", false, true),
        output_schema: Some(schema::root_any_of(vec![
            output_schema_schema(),
            output_schema_schema_2(),
        ])),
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
                    schema::described_string(
                        "Application identifier (bundle ID on iOS, package name on Android).",
                    ),
                ),
                ("linkId", schema::string()),
                ("operation", schema::constant_string("delete")),
            ],
            &["applicationId", "linkId"],
        ),
        annotations: support::mutating_annotations("Delete deep link", true, true),
        output_schema: Some(schema::root_any_of(vec![
            output_schema_schema(),
            output_schema_schema_2(),
        ])),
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
        &[
            ("applicationId", schema::string()),
            ("links", links_schema()),
            ("metadata", common::response_metadata()),
        ],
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

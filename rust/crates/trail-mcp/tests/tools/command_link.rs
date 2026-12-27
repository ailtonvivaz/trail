//! `get_command_link` and `set_command_link`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::TrailClientResult;
use trail_client::installation::{TrailCommandLinkAction, TrailCommandLinkReport};
use trail_mcp::client::TrailMcpClient;
use trail_mcp::{confirmation, human_input};

use crate::tools::daemon::{model, tool};
use crate::tools::more_support::{Log, Session};

#[derive(Default)]
struct Client {
    performed: Log<TrailCommandLinkAction>,
}

fn report(state: &str) -> TrailCommandLinkReport {
    model(json!({ "state": state, "directoryOnPath": true, "channel": "app" }))
}

#[async_trait]
impl TrailMcpClient for Client {
    fn command_link_report(&self) -> TrailClientResult<TrailCommandLinkReport> {
        Ok(report("absent"))
    }

    fn change_command_link(&self, action: TrailCommandLinkAction) -> TrailClientResult<TrailCommandLinkReport> {
        self.performed.push(action);
        Ok(report(if action == TrailCommandLinkAction::Remove { "absent" } else { "points_here" }))
    }
}

#[tokio::test]
async fn the_read_tool_is_read_only_and_the_change_tool_needs_the_users_yes() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;

    assert!(tool("get_command_link").annotations.read_only_hint);
    let read = session.call("get_command_link", json!({})).await;
    assert_eq!(read.output()["state"], "absent");
    session.call("get_command_link", json!({ "operation": "install" })).await.refusal();

    assert!(!tool("set_command_link").annotations.read_only_hint);
    assert!(confirmation::CONFIRMED_TOOLS.contains(&"set_command_link"));
    for operation in ["install", "replace", "remove"] {
        let arguments = json!({ "operation": operation, "confirm": true });
        session.call("set_command_link", arguments).await.output();
    }
    assert_eq!(
        client.performed.entries(),
        [TrailCommandLinkAction::Install, TrailCommandLinkAction::Replace, TrailCommandLinkAction::Remove]
    );
    session.call("set_command_link", json!({ "operation": "unlink", "confirm": true })).await.refusal();
    session.call("set_command_link", json!({ "confirm": true })).await.refusal();
}

#[test]
fn the_question_the_user_sees_says_what_changes_and_does_not_claim_it_cannot_be_undone() {
    let published = tool("set_command_link");
    let summary = |operation: &str| {
        let Value::Object(arguments) = json!({ "operation": operation }) else { unreachable!() };
        human_input::summary(&published, &arguments, "the shared domains")
    };
    assert_eq!(summary("install"), "Link this Trail as the terminal `trail` command");
    assert_eq!(summary("remove"), "Remove the `trail` command link from the terminal folder");
    let replace = summary("replace");
    assert!(replace.starts_with("Point the terminal `trail` command to this Trail"), "{replace}");
    assert!(confirmation::REVERSIBLE_CONFIRMED_TOOLS.contains(&"set_command_link"));
}

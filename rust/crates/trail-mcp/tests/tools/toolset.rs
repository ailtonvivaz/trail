//! Toolsets: reading and changing them, and a server that follows the daemon's.

use std::collections::{BTreeSet, HashSet};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use futures_util::StreamExt;
use serde_json::{Map, Value, json};
use tokio::sync::mpsc;
use trail_api as api;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult, TrailObserved};
use trail_client_models::{TrailToolset as SavedToolset, TrailToolsetSettings};
use trail_mcp::client::{Observations, TrailMcpClient};
use trail_mcp::publication::{Publication, SessionPublication};
use trail_mcp::result::ToolFailure;
use trail_mcp::tool_context::ToolContext;
use trail_mcp::toolsets;
use trail_mcp::{
    ServerOptions, ToolDefinition, TrailMcpServer, TrailMcpToolSelection, TrailMcpToolSelectionError, TrailToolset,
    catalog,
};

use crate::tools::daemon::{Server, metadata, model};

/// A daemon that only knows the toolsets.
#[derive(Default)]
struct Toolsets {
    /// `None` when the daemon does not answer.
    saved: Option<Vec<SavedToolset>>,
    written: Mutex<Vec<BTreeSet<SavedToolset>>>,
    changes: Mutex<Option<mpsc::UnboundedReceiver<Vec<&'static str>>>>,
}

#[async_trait]
impl TrailMcpClient for Toolsets {
    async fn toolsets(&self) -> TrailClientResult<TrailToolsetSettings> {
        match &self.saved {
            Some(saved) => Ok(TrailToolsetSettings::new(saved.iter().copied())),
            None => Err(TrailClientError::new(TrailClientErrorCode::CapabilityUnavailable, "no daemon")),
        }
    }

    async fn set_toolsets(&self, enabled: BTreeSet<SavedToolset>) -> TrailClientResult<TrailToolsetSettings> {
        self.written.lock().unwrap().push(enabled.clone());
        Ok(TrailToolsetSettings::new(enabled))
    }

    fn observe_toolsets(&self) -> Observations<api::ToolsetsResponse> {
        let changes = self.changes.lock().unwrap().take();
        let Some(changes) = changes else { return futures_util::stream::pending().boxed() };
        futures_util::stream::unfold((changes, 0), |(mut changes, revision)| async move {
            let enabled = changes.recv().await?;
            let value = model(json!({ "enabled": enabled, "metadata": metadata() }));
            Some((Ok(TrailObserved::Value { value, revision: revision + 1 }), (changes, revision + 1)))
        })
        .boxed()
    }
}

fn saved(toolsets: &[SavedToolset]) -> Arc<Toolsets> {
    Arc::new(Toolsets { saved: Some(toolsets.to_vec()), ..Toolsets::default() })
}

fn definition(daemon: Arc<Toolsets>, name: &str) -> ToolDefinition {
    catalog::definitions(ToolContext::new(daemon, None))
        .into_iter()
        .find(|definition| definition.tool.name == name)
        .unwrap()
}

/// Calls the handler and checks its structure against the published schema.
async fn structure(definition: &ToolDefinition, arguments: Value) -> Value {
    let arguments = arguments.as_object().cloned().unwrap();
    let result = definition.handler.call(arguments).await.unwrap();
    let structure = result.structured_content.unwrap();
    let schema = definition.tool.output_schema.as_ref().unwrap();
    assert_eq!(crate::tools::schema::violations(&structure, schema), Vec::<String>::new());
    structure
}

#[tokio::test]
async fn list_toolsets_reads_every_toolset_with_its_state_and_tool_count() {
    let definition = definition(saved(&[SavedToolset::Network]), "list_toolsets");
    assert!(definition.tool.annotations.read_only_hint);
    let output = structure(&definition, json!({})).await;
    let entries = output["toolsets"].as_array().unwrap();
    assert_eq!(entries.len(), TrailToolset::ALL.len());
    for (toolset, entry) in TrailToolset::ALL.iter().zip(entries) {
        let on = matches!(toolset.as_str(), "basic" | "network");
        assert_eq!(entry["id"], toolset.as_str());
        assert_eq!(entry["enabled"], on, "{}", toolset.as_str());
        assert_eq!(entry["saved"], on, "{}", toolset.as_str());
        assert_eq!(entry["tools"], toolset.tool_names().len(), "{}", toolset.as_str());
    }
    assert_eq!(output["howToEnable"], toolsets::HOW_TO_ENABLE);
}

/// A session of its own over the whole catalog, following the setting unless `toolset_names` pins it.
fn session(toolset_names: &[&str], enabled: &[TrailToolset]) -> Arc<SessionPublication> {
    let names: Vec<String> = toolset_names.iter().map(|name| (*name).to_owned()).collect();
    let selection = TrailMcpToolSelection::from_names(&names, Vec::new()).unwrap();
    let definitions = catalog::definitions(ToolContext::new(saved(&[]), None));
    SessionPublication::new(Publication::new(definitions, selection, enabled.iter().copied().collect()), || {})
}

#[tokio::test]
async fn set_toolsets_changes_this_session_only_and_the_saved_setting_only_with_save() {
    let daemon = saved(&[SavedToolset::Logs]);
    let set = definition(daemon.clone(), "set_toolsets");
    let session = session(&[], &[TrailToolset::Logs]);

    let here = session.clone().during(structure(&set, json!({ "enable": ["network"] }))).await;
    assert_eq!(here["enabled"], json!(["basic", "network", "logs"]));
    assert_eq!(here["changed"], true);
    assert!(here.get("saved").is_none());
    assert!(daemon.written.lock().unwrap().is_empty());

    let same = session.clone().during(structure(&set, json!({ "enable": ["network"] }))).await;
    assert_eq!(same["changed"], false);

    let everywhere = session.clone().during(structure(&set, json!({ "enable": ["device"], "save": true }))).await;
    assert_eq!(everywhere["enabled"], json!(["basic", "device", "network", "logs"]));
    assert_eq!(everywhere["saved"], json!(["basic", "device", "logs"]));
}

#[test]
fn a_change_of_the_saved_setting_keeps_what_the_session_chose_for_itself() {
    use TrailToolset::{Basic, Capture, Logs, Network};
    let session = session(&[], &[Logs]);
    session.apply(|_| Ok([Basic, Network].into())).unwrap();
    session.follow([Basic, Logs, Capture].into());
    assert_eq!(session.session().enabled, [Basic, Network, Capture].into());
    session.follow([Basic, Logs].into());
    assert_eq!(session.session().enabled, [Basic, Network].into());
}

#[tokio::test]
async fn set_toolsets_enables_and_disables_keeps_basic_and_says_whether_anything_changed() {
    use SavedToolset::{Basic, Capture, Device, Logs, Network};
    let daemon = saved(&[Network, Logs]);
    let definition = definition(daemon.clone(), "set_toolsets");
    let changed = structure(&definition, json!({ "enable": ["device"], "disable": ["logs"], "save": true })).await;
    assert_eq!(changed["saved"], json!(["basic", "device", "network"]));
    assert_eq!(changed["changed"], true);
    let same = structure(&definition, json!({ "enable": ["network"], "save": true })).await;
    assert_eq!(same["changed"], false);
    let only = structure(&definition, json!({ "only": ["capture"], "save": true })).await;
    assert_eq!(only["saved"], json!(["basic", "capture"]));
    assert_eq!(
        *daemon.written.lock().unwrap(),
        [
            BTreeSet::from([Basic, Device, Network]),
            BTreeSet::from([Basic, Network, Logs]),
            BTreeSet::from([Basic, Capture]),
        ]
    );
}

#[tokio::test]
async fn set_toolsets_refuses_basic_off_unknown_ids_no_arguments_and_only_with_enable() {
    let daemon = saved(&[]);
    let definition = definition(daemon.clone(), "set_toolsets");
    for arguments in [
        json!({ "disable": ["basic"], "save": true }),
        json!({ "enable": ["nope"], "save": true }),
        json!({ "save": true }),
        json!({ "only": ["network"], "enable": ["logs"], "save": true }),
    ] {
        let answer = definition.handler.call(arguments.as_object().cloned().unwrap()).await;
        assert!(matches!(answer, Err(ToolFailure::Arguments(_))), "{arguments}: {answer:?}");
    }
    assert!(daemon.written.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_pinned_session_says_it_is_fixed_and_changes_only_the_saved_setting() {
    let session = session(&["all"], TrailToolset::ALL);
    let list = definition(saved(&[SavedToolset::Basic]), "list_toolsets");
    let output = session.clone().during(structure(&list, json!({}))).await;
    assert!(output["toolsets"].as_array().unwrap().iter().all(|entry| entry["enabled"] == true));
    assert_eq!(output["pinned"], true);
    assert_eq!(output["howToEnable"], toolsets::PINNED_NOTE);

    let set = definition(saved(&[SavedToolset::Basic]), "set_toolsets");
    let here = json!({ "enable": ["network"] }).as_object().cloned().unwrap();
    let refused = session.clone().during(set.handler.call(here)).await;
    assert!(
        matches!(&refused, Err(ToolFailure::Arguments(text)) if text.message == toolsets::PINNED_NOTE),
        "{refused:?}"
    );
    let output = session.during(structure(&set, json!({ "enable": ["network"], "save": true }))).await;
    assert_eq!(output["saved"], json!(["basic", "network"]));
    assert_eq!(output["note"], toolsets::PINNED_NOTE);
}

/// A server over the whole catalog that publishes what `toolsets` selects.
async fn following(daemon: Arc<Toolsets>, toolset_names: &[&str]) -> Server {
    let names: Vec<String> = toolset_names.iter().map(|name| (*name).to_owned()).collect();
    let selection = TrailMcpToolSelection::from_names(&names, Vec::new()).unwrap();
    let definitions = catalog::definitions(ToolContext::new(daemon.clone(), None));
    let server = TrailMcpServer::following(definitions, selection, daemon, ServerOptions::default());
    Server::serving(server, None).await
}

async fn listed(server: &mut Server) -> HashSet<String> {
    let reply = server.request("tools/list", Value::Object(Map::new())).await;
    let tools = reply["result"]["tools"].as_array().unwrap();
    tools.iter().map(|tool| tool["name"].as_str().unwrap().to_owned()).collect()
}

fn names(toolsets: &[TrailToolset]) -> HashSet<String> {
    toolsets.iter().flat_map(|toolset| toolset.tool_names()).map(str::to_owned).collect()
}

#[tokio::test]
async fn the_server_follows_the_daemons_toolsets_and_says_how_to_reach_an_off_tool() {
    let (change, changes) = mpsc::unbounded_channel();
    let daemon = Arc::new(Toolsets {
        saved: Some(vec![SavedToolset::Basic]),
        changes: Mutex::new(Some(changes)),
        ..Toolsets::default()
    });
    let mut server = following(daemon, &[]).await;
    assert_eq!(server.initialized["capabilities"]["tools"]["listChanged"], true);
    let instructions = server.initialized["instructions"].as_str().unwrap();
    assert!(instructions.contains("network (") && instructions.contains("set_toolsets"));
    assert_eq!(listed(&mut server).await, names(&[TrailToolset::Basic]));

    // The same settings again change nothing; a new one publishes the toolset and tells the client.
    change.send(vec!["basic"]).unwrap();
    change.send(vec!["basic", "network"]).unwrap();
    assert_eq!(server.receive().await["method"], "notifications/tools/list_changed");
    assert_eq!(listed(&mut server).await, names(&[TrailToolset::Basic, TrailToolset::Network]));

    change.send(vec!["basic"]).unwrap();
    assert_eq!(server.receive().await["method"], "notifications/tools/list_changed");
    let off = server.request("tools/call", json!({ "name": "get_network_proxy", "arguments": {} })).await;
    let message = off["error"]["message"].as_str().unwrap();
    assert!(message.contains("network") && message.contains("set_toolsets"), "{message}");
}

#[tokio::test]
async fn a_daemon_that_does_not_answer_leaves_the_default_toolsets_without_claiming_others_off() {
    let mut server = following(Arc::new(Toolsets::default()), &[]).await;
    let instructions = server.initialized["instructions"].as_str().unwrap();
    assert!(instructions.contains(toolsets::UNKNOWN_LINE));
    assert!(!instructions.contains("Toolsets off in this session"));
    assert_eq!(listed(&mut server).await, names(&[TrailToolset::Basic]));
}

#[tokio::test]
async fn a_pinned_selection_does_not_read_the_daemons_toolsets() {
    let mut server = following(Arc::new(Toolsets::default()), &["all"]).await;
    assert_eq!(server.initialized["instructions"], trail_mcp::instructions::INSTRUCTIONS);
    assert_eq!(listed(&mut server).await.len(), catalog::current().len());
}

#[test]
fn toolsets_and_exact_tools_compose_and_unknown_names_fail() {
    let select = |toolsets: &[&str], tools: &[&str]| {
        let owned = |names: &[&str]| names.iter().map(|name| (*name).to_owned()).collect::<Vec<_>>();
        TrailMcpToolSelection::from_names(&owned(toolsets), owned(tools))
    };
    let composed = catalog::selected(&select(&["network"], &["get_logs"]).unwrap()).unwrap();
    let composed: HashSet<String> = composed.into_iter().map(|tool| tool.name).collect();
    let mut expected = names(&[TrailToolset::Basic, TrailToolset::Network]);
    expected.insert("get_logs".to_owned());
    assert_eq!(composed, expected);

    assert_eq!(select(&["unknown"], &[]), Err(TrailMcpToolSelectionError::UnknownToolset("unknown".into())));
    assert_eq!(
        catalog::selected(&select(&[], &["unknown_tool"]).unwrap()).map(|tools| tools.len()),
        Err(TrailMcpToolSelectionError::UnknownTool("unknown_tool".into()))
    );
}

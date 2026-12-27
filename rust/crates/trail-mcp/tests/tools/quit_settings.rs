//! `get_quit_settings` and `set_quit_settings`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_api as api;
use trail_client::TrailClientResult;
use trail_client_models::{TrailQuitDevicesPolicy, TrailQuitSettings};
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::tool;
use crate::tools::more_support::{Log, Session};

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Read,
    Change(Option<bool>, Option<api::QuitDevicesPolicy>),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn quit_settings(&self) -> TrailClientResult<TrailQuitSettings> {
        self.log.push(Invocation::Read);
        Ok(TrailQuitSettings::default())
    }

    async fn change_quit_settings(
        &self,
        keep_in_menu_bar: Option<bool>,
        devices_on_quit: Option<api::QuitDevicesPolicy>,
    ) -> TrailClientResult<TrailQuitSettings> {
        self.log.push(Invocation::Change(keep_in_menu_bar, devices_on_quit));
        let defaults = TrailQuitSettings::default();
        Ok(TrailQuitSettings {
            keep_in_menu_bar: keep_in_menu_bar.unwrap_or(defaults.keep_in_menu_bar),
            devices_on_quit: devices_on_quit.map_or(defaults.devices_on_quit, TrailQuitDevicesPolicy::from),
        })
    }
}

#[tokio::test]
async fn get_reads_set_changes_only_what_they_name_and_answers_inside_its_schema() {
    assert!(tool("get_quit_settings").annotations.read_only_hint);
    assert!(!tool("set_quit_settings").annotations.destructive_hint);

    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let read = session.call("get_quit_settings", json!({})).await;
    assert_eq!(read.output()["keepInMenuBar"], true);

    let arguments = json!({ "keepInMenuBar": false, "devicesOnQuit": "shutDown" });
    let changed = session.call("set_quit_settings", arguments).await;
    assert_eq!(changed.output()["devicesOnQuit"], "shutDown");

    assert_eq!(
        client.log.entries(),
        [Invocation::Read, Invocation::Change(Some(false), Some(api::QuitDevicesPolicy::ShutDown))]
    );
}

#[tokio::test]
async fn an_unknown_argument_or_policy_is_refused_before_anything_changes() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    assert!(session.call("set_quit_settings", json!({ "devicesOnQuit": "never" })).await.is_error());
    session.call("set_quit_settings", json!({ "quitNow": true })).await.refusal();
    session.call("set_quit_settings", json!({})).await.refusal();
    assert_eq!(client.log.entries(), []);
}

#[tokio::test]
async fn the_summary_says_what_command_q_does_and_the_devices_policy() {
    let mut session = Session::start(Arc::new(Client::default()), None).await;
    let arguments = json!({ "keepInMenuBar": false, "devicesOnQuit": "keepRunning" });
    let changed = session.call("set_quit_settings", arguments).await;
    assert_eq!(changed.text(), "\u{2318}Q quits Trail completely; devices on quit: keepRunning.");
}

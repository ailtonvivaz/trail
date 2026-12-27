//! `get_capture_settings` and `set_capture_settings`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_client_models::TrailCaptureSettings;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::tool;
use crate::tools::more_support::{Log, Session};

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Read,
    Change(Option<bool>, Option<bool>),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn capture_settings(&self) -> TrailClientResult<TrailCaptureSettings> {
        self.log.push(Invocation::Read);
        Ok(TrailCaptureSettings::default())
    }

    async fn change_capture_settings(
        &self,
        records_device_sound: Option<bool>,
        sound_reminder_suppressed: Option<bool>,
    ) -> TrailClientResult<TrailCaptureSettings> {
        self.log.push(Invocation::Change(records_device_sound, sound_reminder_suppressed));
        let defaults = TrailCaptureSettings::default();
        Ok(TrailCaptureSettings {
            records_device_sound: records_device_sound.unwrap_or(defaults.records_device_sound),
            sound_reminder_suppressed: sound_reminder_suppressed.unwrap_or(defaults.sound_reminder_suppressed),
            ..defaults
        })
    }
}

#[tokio::test]
async fn get_reads_set_changes_only_what_it_names_and_answers_inside_its_schema() {
    assert!(tool("get_capture_settings").annotations.read_only_hint);
    assert!(!tool("set_capture_settings").annotations.destructive_hint);

    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let read = session.call("get_capture_settings", json!({})).await;
    assert_eq!(read.output()["deviceSound"], false);
    let changed = session.call("set_capture_settings", json!({ "deviceSound": true })).await;
    assert_eq!(changed.output()["deviceSound"], true);

    assert_eq!(client.log.entries(), [Invocation::Read, Invocation::Change(Some(true), None)]);
}

#[tokio::test]
async fn an_unknown_argument_or_an_empty_change_is_refused_before_anything_changes() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    session.call("set_capture_settings", json!({ "sound": true })).await.refusal();
    session.call("set_capture_settings", json!({})).await.refusal();
    assert_eq!(client.log.entries(), []);
}

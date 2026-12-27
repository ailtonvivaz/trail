//! The web mirror: reading it and turning it on and off.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::TrailClientResult;
use trail_client_models::TrailWebMirrorStatus;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::model;
use crate::tools::more_support::{Log, Session};

#[derive(Default)]
struct Client {
    changes: Log<bool>,
}

fn status(enabled: bool) -> Value {
    if enabled {
        json!({ "enabled": true, "listening": true, "port": 7413, "url": "http://127.0.0.1:7413/" })
    } else {
        json!({ "enabled": false, "listening": false, "port": 7413 })
    }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn web_mirror(&self) -> TrailClientResult<TrailWebMirrorStatus> {
        Ok(model(json!({ "enabled": true, "listening": false, "issue": "port_unavailable", "port": 7413 })))
    }

    async fn change_web_mirror(&self, enabled: bool) -> TrailClientResult<TrailWebMirrorStatus> {
        self.changes.push(enabled);
        Ok(model(status(enabled)))
    }
}

#[tokio::test]
async fn an_agent_turns_the_page_on_and_off_and_gets_its_address() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let on = session.call("set_web", json!({ "enabled": true })).await;
    assert_eq!(on.output(), &status(true));
    assert_eq!(on.text(), "The mirror page is on at http://127.0.0.1:7413/");
    let off = session.call("set_web", json!({ "enabled": false })).await;
    assert_eq!(off.output(), &status(false));
    assert_eq!(client.changes.entries(), [true, false]);

    session.call("set_web", json!({})).await.refusal();
    assert_eq!(client.changes.entries().len(), 2);
}

#[tokio::test]
async fn reading_says_when_the_page_waits_for_its_port() {
    let mut session = Session::start(Arc::new(Client::default()), None).await;
    let result = session.call("get_web", json!({})).await;
    assert_eq!(result.output()["issue"], "port_unavailable");
    assert_eq!(result.text(), "The mirror page is on, but port 7413 is in use; set_web tries another.");
}

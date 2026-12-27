//! `list_deep_links`, `save_deep_link` and `delete_deep_link`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session, route};
use crate::tools::schema;

const APPLICATION: &str = "com.example.app";
const TOOLS: [&str; 3] = ["list_deep_links", "save_deep_link", "delete_deep_link"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    List(String),
    Save(String, String, String),
    Delete(String, String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn collection() -> SavedDeepLinkCollection {
    model(json!({
        "applicationId": APPLICATION,
        "links": [{
            "id": "link-1",
            "applicationId": APPLICATION,
            "name": "Checkout",
            "url": "sample://checkout",
            "createdAt": "2026-10-28T12:00:00Z",
        }],
        "metadata": metadata(),
    }))
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn saved_deep_links(&self, application_id: &str) -> TrailClientResult<SavedDeepLinkCollection> {
        self.log.push(Invocation::List(application_id.into()));
        Ok(collection())
    }

    async fn save_deep_link(
        &self,
        application_id: &str,
        name: &str,
        url: &str,
    ) -> TrailClientResult<SavedDeepLinkCollection> {
        self.log.push(Invocation::Save(application_id.into(), name.into(), url.into()));
        Ok(collection())
    }

    async fn delete_saved_deep_link(
        &self,
        application_id: &str,
        link_id: &str,
    ) -> TrailClientResult<SavedDeepLinkDeletion> {
        self.log.push(Invocation::Delete(application_id.into(), link_id.into()));
        Ok(model(json!({
            "applicationId": application_id,
            "linkId": link_id,
            "deleted": true,
            "metadata": metadata(),
        })))
    }
}

#[tokio::test]
async fn list_save_and_delete_dispatch_once_with_closed_iso_dated_outputs() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;

    let mut outputs = Vec::new();
    for arguments in [
        json!({ "operation": "list", "applicationId": APPLICATION }),
        json!({ "operation": "save", "applicationId": APPLICATION, "name": "Checkout", "url": "sample://checkout" }),
        json!({ "operation": "delete", "applicationId": APPLICATION, "linkId": "link-1" }),
    ] {
        let name = route(&TOOLS, &arguments);
        assert_eq!(schema::violations(&arguments, &tool(name).input_schema), Vec::<String>::new());
        // The session holds the answer to the output schema.
        outputs.push(session.call(name, arguments).await.output().clone());
    }

    assert_eq!(outputs[0]["links"][0]["createdAt"], "2026-10-28T12:00:00Z");
    assert_eq!(
        client.log.entries(),
        [
            Invocation::List(APPLICATION.into()),
            Invocation::Save(APPLICATION.into(), "Checkout".into(), "sample://checkout".into()),
            Invocation::Delete(APPLICATION.into(), "link-1".into()),
        ]
    );
}

#[tokio::test]
async fn rejects_a_missing_application_a_relative_url_and_cross_operation_fields() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    for arguments in [
        json!({ "operation": "list" }),
        json!({ "operation": "save", "applicationId": "a", "name": "n", "url": "checkout" }),
        json!({ "operation": "save", "applicationId": "a", "name": "n" }),
        json!({ "operation": "list", "applicationId": "a", "linkId": "link-1" }),
    ] {
        let result = session.routed(&TOOLS, arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}

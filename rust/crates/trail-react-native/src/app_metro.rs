//! A development server is explicitly authorized for one app instance.
//! It must identify this particular run before a debugger socket is opened.
use crate::metro_inspector_client::MetroInspectorClient;
use crate::{
    MetroEndpoint, MetroTarget, ReactNativeInspectionState as State, ReactNativeInspectorLocator, ReactNativeLocated,
};
use std::num::NonZeroU16;

/// This identity comes from the engine's authenticated control channel. A bundle
/// identifier or device name on its own cannot tell two copies of an app apart.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AppMetro {
    pub port: NonZeroU16,
    pub runtime_app_id: String,
    pub revision: u64,
    pub inspector_device_id: Option<String>,
}

impl AppMetro {
    fn valid_device(&self) -> Option<&str> {
        let id = self.inspector_device_id.as_deref()?;
        (self.revision > 0
            && !self.runtime_app_id.is_empty()
            && self.runtime_app_id.len() <= 255
            && self.runtime_app_id.bytes().all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, b'.' | b'-'))
            && id.len() == 32
            && id.bytes().all(|ch| ch.is_ascii_digit() || matches!(ch, b'a'..=b'f')))
        .then_some(id)
    }

    async fn locate(&self, client: &MetroInspectorClient) -> ReactNativeLocated {
        let Some(device) = self.valid_device() else { return ReactNativeLocated::without_target(State::NoMetro, None) };
        let endpoint = MetroEndpoint::new(self.port.get());
        let Some(pages) = client.app_pages(&endpoint).await else {
            return ReactNativeLocated::without_target(State::NoMetro, None);
        };
        let absent = |state| ReactNativeLocated::without_target(state, Some(endpoint.clone()));
        // Count all matches before validating any one page. Discarding a
        // malformed twin first would make an ambiguous identity look unique.
        let mut matching = pages.into_iter().filter(|page| {
            page["appId"].as_str() == Some(&self.runtime_app_id)
                && page["reactNative"]["logicalDeviceId"].as_str() == Some(device)
        });
        let Some(page) = matching.next() else { return absent(State::TargetNotFound) };
        if matching.next().is_some() {
            return absent(State::AmbiguousTarget);
        }
        if page["type"] != "node" {
            return absent(State::TargetNotFound);
        }
        let Ok(target) = serde_json::from_value::<MetroTarget>(page) else { return absent(State::TargetNotFound) };
        let Some(number) = target.id.strip_prefix(device).and_then(|part| part.strip_prefix('-')) else {
            return absent(State::TargetNotFound);
        };
        let valid =
            number.parse::<u64>().is_ok_and(|value| value <= 9_007_199_254_740_991 && value.to_string() == number);
        // Compare the complete URL, including its spelling and query. Never
        // follow a debugger address supplied by a page to another port or host.
        let expected = format!("ws://127.0.0.1:{}/inspector/debug?device={device}&page={number}", self.port);
        if !valid || target.web_socket_debugger_url != expected {
            return absent(State::TargetNotFound);
        }
        ReactNativeLocated::connected(&target, &endpoint)
    }
}

impl ReactNativeInspectorLocator {
    pub async fn locate_app(&self, app: &AppMetro) -> ReactNativeLocated {
        app.locate(&self.client).await
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use crate::{MetroHttpError, MetroHttpFetching};
    use serde_json::{Value, json};
    use std::sync::Arc;

    const LOGICAL: &str = "0123456789abcdef0123456789abcdef";
    struct Pages(Vec<u8>);
    #[async_trait::async_trait]
    impl MetroHttpFetching for Pages {
        async fn get(&self, url: &str) -> Result<(Vec<u8>, u16), MetroHttpError> {
            assert_eq!(url, "http://127.0.0.1:4001/json/list");
            Ok((self.0.clone(), 200))
        }
    }

    fn binding() -> AppMetro {
        AppMetro {
            port: NonZeroU16::new(4001).unwrap(),
            runtime_app_id: "com.example.runtime".into(),
            revision: 3,
            inspector_device_id: Some(LOGICAL.into()),
        }
    }

    fn target() -> Value {
        json!({"id":format!("{LOGICAL}-2"),"type":"node","appId":"com.example.runtime",
            "reactNative":{"logicalDeviceId":LOGICAL},
            "webSocketDebuggerUrl":format!("ws://127.0.0.1:4001/inspector/debug?device={LOGICAL}&page=2")})
    }

    async fn locate(pages: Value) -> ReactNativeLocated {
        binding().locate(&MetroInspectorClient::new(Arc::new(Pages(serde_json::to_vec(&pages).unwrap())))).await
    }

    #[tokio::test]
    async fn a_page_must_identify_both_the_runtime_app_and_the_live_copy() {
        let mut sibling = target();
        sibling["reactNative"]["logicalDeviceId"] = json!("11111111111111111111111111111111");
        let mut other = target();
        other["appId"] = json!("org.example.other");
        assert_eq!(locate(json!([other, sibling])).await.status.state, State::TargetNotFound);
        let live = locate(json!([other, sibling, target()])).await;
        assert_eq!(live.status.state, State::Connected);
        assert_eq!(live.target.unwrap().id, format!("{LOGICAL}-2"));
        let mut twin = target();
        twin["webSocketDebuggerUrl"] = Value::Null;
        assert_eq!(locate(json!([target(), twin])).await.status.state, State::AmbiguousTarget);
        let missing = AppMetro { inspector_device_id: None, ..binding() };
        assert!(missing.valid_device().is_none());
        assert!(AppMetro { revision: 0, ..binding() }.valid_device().is_none());
    }

    #[tokio::test]
    async fn a_debugger_cannot_redirect_to_a_different_target_or_port() {
        let page = target();
        let url = page["webSocketDebuggerUrl"].as_str().unwrap();
        for bad in [
            url.replace("4001", "4002"),
            url.replace("127.0.0.1", "localhost"),
            url.replace("page=2", "page=3"),
            url.replace("ws://", "wss://"),
            format!("{url}&page=2"),
            format!("{url}#token"),
        ] {
            let mut forged = page.clone();
            forged["webSocketDebuggerUrl"] = bad.into();
            assert!(locate(json!([forged])).await.target.is_none());
        }
        for id in ["0-2", "1", "-1", "02", "9007199254740992", "+2"] {
            let mut forged = page.clone();
            forged["id"] = format!("{LOGICAL}-{id}").into();
            forged["webSocketDebuggerUrl"] = url.replace("page=2", &format!("page={id}")).into();
            if id != "1" {
                assert!(locate(json!([forged])).await.target.is_none());
            } else {
                assert!(locate(json!([forged])).await.target.is_some());
            }
        }
        let mut forged = page.clone();
        forged["type"] = json!("browser");
        assert!(locate(json!([forged])).await.target.is_none());
        assert!(locate(json!([page, "x".repeat(256 * 1024)])).await.target.is_none());
    }
}

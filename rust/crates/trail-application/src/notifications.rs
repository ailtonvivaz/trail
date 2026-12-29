//! Directed test actions. Only the named app gets the message.

use std::collections::BTreeMap;

use trail_base::{TrailError, TrailErrorCode, TrailResult};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NotificationOperation {
    SendPush(PushMessage),
    OpenNotifications,
}

#[derive(Clone, PartialEq, Eq)]
pub struct PushMessage {
    pub application_id: String,
    pub content: PushContent,
}

/// A platform document is already a complete message. Never merge fields into it.
#[derive(Clone, PartialEq, Eq)]
pub enum PushContent {
    Fields(PushFields),
    Payload(BTreeMap<String, serde_json::Value>),
}

#[derive(Clone, Default, PartialEq, Eq)]
pub struct PushFields {
    pub title: Option<String>,
    pub body: Option<String>,
    pub data: BTreeMap<String, String>,
}

impl PushMessage {
    pub fn new(
        application_id: String,
        title: Option<String>,
        body: Option<String>,
        data: Option<BTreeMap<String, String>>,
        payload: Option<BTreeMap<String, serde_json::Value>>,
    ) -> TrailResult<Self> {
        let content = if let Some(payload) = payload {
            if title.is_some() || body.is_some() || data.is_some() {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Use a complete payload or provide title, body and data separately.",
                )
                .detail("field", "payload"));
            }
            PushContent::Payload(payload)
        } else {
            let data = data.unwrap_or_default();
            if title.is_none() && body.is_none() && data.is_empty() {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Provide a notification title, body, data or a complete payload.",
                ));
            }
            PushContent::Fields(PushFields { title, body, data })
        };
        Ok(Self { application_id, content })
    }
}

impl std::fmt::Debug for PushMessage {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("PushMessage").finish_non_exhaustive()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_platform_payload_is_exclusive_and_never_in_the_debug_output() {
        let raw = || Some([("private".into(), serde_json::json!({"order":42}))].into());
        let app = "com.example.app";
        let message = PushMessage::new(app.into(), None, None, None, raw()).unwrap();
        let debug = format!("{:?}", NotificationOperation::SendPush(message));
        assert!(!debug.contains("private") && !debug.contains("order") && !debug.contains("42"));
        for (title, body, data) in
            [(Some("Title".into()), None, None), (None, Some("Body".into()), None), (None, None, Some(BTreeMap::new()))]
        {
            let error = PushMessage::new(app.into(), title, body, data, raw()).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::InvalidArgument);
            assert_eq!(error.detail_value("field"), Some("payload"));
        }
    }
}

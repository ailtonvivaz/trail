//! Directed test actions. Only the named app gets the message.

use std::collections::BTreeMap;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NotificationOperation {
    SendPush(PushMessage),
    OpenNotifications,
}

#[derive(Clone, PartialEq, Eq)]
pub struct PushMessage {
    pub application_id: String,
    pub title: Option<String>,
    pub body: Option<String>,
    pub data: BTreeMap<String, String>,
}

impl std::fmt::Debug for PushMessage {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("PushMessage").field("data_fields", &self.data.len()).finish_non_exhaustive()
    }
}

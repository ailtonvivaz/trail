//! The same short receipt for the command line and MCP. Never echo a message payload.
use super::{TrailClient, TrailClientResult, protocol_mismatch, send, validate_resolved_device_id};
use trail_api as api;

pub enum NotificationAction {
    SendPush {
        application_id: String,
        title: Option<String>,
        body: Option<String>,
        data: Option<std::collections::BTreeMap<String, String>>,
        payload: Option<std::collections::BTreeMap<String, serde_json::Value>>,
    },
    OpenNotifications,
}

#[derive(serde::Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct NotificationReceipt {
    pub operation: String,
    pub device_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notifications_allowed: Option<bool>,
}

impl NotificationReceipt {
    pub fn text(&self) -> String {
        let Some(app) = &self.application_id else {
            return "Opened notifications. Use snapshot and tap with com.android.systemui.".to_owned();
        };
        if self.device_id.starts_with("ios-simulator:") {
            return format!(
                "The iOS Simulator accepted the push for {app}. Check the app or screen to confirm delivery."
            );
        }
        let permission = match self.notifications_allowed {
            Some(true) => "Notifications are allowed.",
            Some(false) => "Notifications are off. Allow them in the app's notification settings to see alerts.",
            None => "Check the app's notification settings before looking for an alert.",
        };
        format!("The Firebase receiver in {app} accepted the push. {permission}")
    }
}

impl TrailClient {
    pub async fn perform_notification(
        &self,
        device_id: &str,
        action: NotificationAction,
    ) -> TrailClientResult<NotificationReceipt> {
        self.validate_operation_identity(device_id)?;
        let mut request = api::NotificationOperationRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            operation: api::NotificationOperation::OpenNotifications,
            application_id: None,
            title: None,
            body: None,
            data: None,
            payload: None,
        };
        if let NotificationAction::SendPush { application_id, title, body, data, payload } = action {
            self.validate_application_identity(&application_id)?;
            request.operation = api::NotificationOperation::SendPush;
            request.application_id = Some(application_id);
            request.title = title;
            request.body = body;
            request.data = data;
            request.payload = payload;
        }
        let operation = request.operation;
        let application_id = request.application_id.clone();
        let response: api::NotificationOperationResponse = send!(self, perform_notification_operation, request);
        validate_resolved_device_id(&response.device_id, "notification.operation")?;
        if response.operation != operation || response.application_id != application_id {
            return Err(protocol_mismatch("The notification receipt does not match the requested action and app."));
        }
        Ok(NotificationReceipt {
            operation: response.operation.as_str().to_owned(),
            device_id: response.device_id,
            application_id: response.application_id,
            notifications_allowed: response.notifications_allowed,
        })
    }
}

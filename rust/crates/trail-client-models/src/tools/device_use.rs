//! Using a physical device on demand: what a settled use means for the caller.

use trail_api as api;

use crate::{
    DeviceUsage, DeviceUsageClient, DeviceUsageState, DeviceUseReceipt, DeviceUseReleaseReceipt,
    PhysicalDevicePreferences, TrailClientError, TrailClientErrorCode, TrailErrorDetail,
    invalid_wire_integer, wire_metadata,
};

/// The error a caller reports when the use settled as `failed`: the daemon's `failure_code` (else
/// `device_not_ready`) and its `failure_reason` when it named one, not retryable by repeating the
/// call. `None` for any other state.
pub fn device_use_failure(receipt: &DeviceUseReceipt) -> Option<TrailClientError> {
    if receipt.usage.state != DeviceUsageState::Failed {
        return None;
    }
    let code = receipt
        .usage
        .failure_code
        .as_deref()
        .and_then(TrailClientErrorCode::from_raw)
        .unwrap_or(TrailClientErrorCode::DeviceNotReady);
    let mut details = vec![
        TrailErrorDetail::new("deviceId", &receipt.device_id),
        TrailErrorDetail::new("reason", "use_failed"),
    ];
    if let Some(reason) = &receipt.usage.failure_reason {
        details.push(TrailErrorDetail::new("failureReason", reason));
    }
    Some(
        TrailClientError::new(
            code,
            "Trail could not open the device; it keeps the request until it is released.",
        )
        .with_correlation_id(&receipt.metadata.correlation_id)
        .with_details(details),
    )
}

impl TryFrom<api::DeviceUsage> for DeviceUsage {
    type Error = TrailClientError;

    fn try_from(source: api::DeviceUsage) -> Result<Self, Self::Error> {
        let state = DeviceUsageState::from_raw(source.state.as_str())
            .filter(|_| source.active_operations >= 0)
            .ok_or_else(|| invalid_wire_integer("deviceUsage"))?;
        Ok(Self {
            state,
            requested: source.requested,
            active_operations: source.active_operations,
            failure_code: source.failure_code.map(|code| code.as_str().to_owned()),
            failure_reason: source.failure_reason,
            clients: source
                .clients
                .into_iter()
                .map(|client| DeviceUsageClient {
                    kind: client.kind.as_str().to_owned(),
                    instance_id: client.instance_id,
                    name: client.name,
                    active: client.active.unwrap_or(true),
                })
                .collect(),
        })
    }
}

impl TryFrom<api::DeviceUseResponse> for DeviceUseReceipt {
    type Error = TrailClientError;

    fn try_from(source: api::DeviceUseResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device_id: source.device_id,
            usage: source.usage.try_into()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<api::DeviceUseReleaseResponse> for DeviceUseReleaseReceipt {
    fn from(source: api::DeviceUseReleaseResponse) -> Self {
        Self {
            device_id: source.device_id,
            released: source.released,
            metadata: wire_metadata(source.metadata),
        }
    }
}

impl From<api::PhysicalDevicePreferencesResponse> for PhysicalDevicePreferences {
    fn from(source: api::PhysicalDevicePreferencesResponse) -> Self {
        Self {
            turn_on_wireless_when_plugged: source.turn_on_wireless_when_plugged,
        }
    }
}

impl From<PhysicalDevicePreferences> for api::PhysicalDevicePreferencesChangeRequest {
    fn from(source: PhysicalDevicePreferences) -> Self {
        Self {
            turn_on_wireless_when_plugged: source.turn_on_wireless_when_plugged,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_use_maps_the_usage_failure_code_and_clients() {
        let response: api::DeviceUseResponse = serde_json::from_str(
            r#"{"deviceId":"ios-device:00008150-001A2B3C4D5E6F70",
                "usage":{"state":"failed","requested":true,"activeOperations":2,
                  "failureCode":"device_not_ready",
                  "clients":[{"kind":"cli","instanceId":"cli-1","name":"trail","active":false}]},
                "metadata":{"protocolVersion":{"major":0,"minor":5},"correlationId":"c"}}"#,
        )
        .unwrap();
        let receipt = DeviceUseReceipt::try_from(response).unwrap();
        assert_eq!(receipt.device_id, "ios-device:00008150-001A2B3C4D5E6F70");
        assert_eq!(receipt.usage.state, DeviceUsageState::Failed);
        assert!(receipt.usage.requested);
        assert_eq!(receipt.usage.active_operations, 2);
        assert_eq!(
            receipt.usage.failure_code.as_deref(),
            Some("device_not_ready")
        );
        assert_eq!(
            receipt.usage.clients,
            [DeviceUsageClient {
                kind: "cli".to_owned(),
                instance_id: "cli-1".to_owned(),
                name: Some("trail".to_owned()),
                active: false,
            }]
        );

        let failure = device_use_failure(&receipt).unwrap();
        assert_eq!(failure.code, TrailClientErrorCode::DeviceNotReady);
        assert!(!failure.retryable);
        assert_eq!(failure.correlation_id, "c");
        assert_eq!(failure.detail("reason"), Some("use_failed"));
        assert_eq!(failure.detail("failureReason"), None);
    }

    #[test]
    fn a_release_maps_to_its_receipt() {
        let response: api::DeviceUseReleaseResponse = serde_json::from_str(
            r#"{"deviceId":"TESTSERIAL01","released":true,
                "metadata":{"protocolVersion":{"major":0,"minor":5},"correlationId":"c"}}"#,
        )
        .unwrap();
        let receipt = DeviceUseReleaseReceipt::from(response);
        assert_eq!(receipt.device_id, "TESTSERIAL01");
        assert!(receipt.released);
    }
}

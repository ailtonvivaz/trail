use trail_api as api;
use trail_base::TrailErrorCode;
use trail_client_models::{TrailInstanceList, TrailInstanceResult};

use super::{mapped, protocol_mismatch, send};
use crate::{TrailClient, TrailClientError, TrailClientResult};

impl TrailClient {
    pub async fn instances(&self) -> TrailClientResult<TrailInstanceList> {
        mapped(send!(self, list_instances))
    }

    pub async fn instance(&self, device_id: &str) -> TrailClientResult<TrailInstanceResult> {
        let list = self.instances().await?;
        let instance = list.instances.into_iter().find(|i| i.device_id == device_id).ok_or_else(|| {
            TrailClientError::new(TrailErrorCode::DeviceNotFound, "No local app instance has this device ID.")
        })?;
        Ok(TrailInstanceResult { instance, metadata: list.metadata })
    }

    /// Opening a build executes local code. Never replay this operation on a refreshed endpoint.
    pub async fn open_instance(
        &self,
        build: &str,
        options: trail_client_models::TrailInstanceOptions,
    ) -> TrailClientResult<TrailInstanceResult> {
        let trail_client_models::TrailInstanceOptions { loopback_port, device_sound, metro, foldable, offline } =
            options;
        let state = self.ensure_daemon_state().await?;
        let current = api::ProtocolVersion::CURRENT;
        if state.registry.protocol_version != current || state.endpoint.protocol_version != current {
            return Err(protocol_mismatch("Update the daemon before opening an app instance."));
        }
        let wire = self.wire(state.endpoint.naming(self.client_name()));
        let response: TrailInstanceResult = mapped(
            wire.open_instance(&api::OpenInstanceRequest {
                build: build.into(),
                loopback_port,
                device_sound,
                metro: metro.then_some(true),
                foldable: foldable.then_some(true),
                offline: offline.then_some(true),
            })
            .await?,
        )?;
        if response.instance.operations.iter().any(|op| op == "get_react_native") != metro {
            return Err(protocol_mismatch("The app instance did not report the requested Metro policy."));
        }
        if response.instance.operations.iter().any(|op| op == "get_fold") != foldable {
            return Err(protocol_mismatch("The app instance did not report the requested display profile."));
        }
        if response.instance.device_sound != device_sound {
            return Err(protocol_mismatch("The app instance did not report the requested video sound preference."));
        }
        // Asking for a connected app may still get an offline one; the instance says which.
        if offline && !response.instance.offline {
            return Err(protocol_mismatch("The app instance did not report the requested offline mode."));
        }
        if response.instance.loopback_port.map(i64::from) != loopback_port {
            return Err(protocol_mismatch("The app instance did not report the requested localhost port."));
        }
        Ok(response)
    }

    pub async fn discard_instance(&self, device_id: &str) -> TrailClientResult<TrailInstanceList> {
        let response = send!(
            self,
            discard_instance,
            api::DiscardInstanceRequest {
                device_id: device_id.into(),
                client_kind: Some(self.client_kind),
                client_instance_id: Some(self.client_instance_id.clone()),
            }
        );
        discarded(response, device_id)
    }
}

fn discarded(response: api::AppInstancesResponse, device_id: &str) -> TrailClientResult<TrailInstanceList> {
    let listing: TrailInstanceList = mapped(response)?;
    if listing.instances.iter().any(|entry| entry.device_id == device_id) {
        return Err(protocol_mismatch("The daemon still lists the discarded app instance."));
    }
    Ok(listing)
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use serde_json::{Value, json};

    fn listing(entries: Vec<Value>) -> api::AppInstancesResponse {
        serde_json::from_value(json!({"instances":entries,
            "metadata":{"protocolVersion":{"major":0,"minor":7},"correlationId":"instances"}}))
        .unwrap()
    }

    #[test]
    fn discard_requires_the_requested_id_to_be_gone_even_when_a_new_app_is_ready() {
        let id = format!("android-instance:{}", "a".repeat(32));
        let other = format!("android-instance:{}", "b".repeat(32));
        let mut entry = json!({
            "deviceId":id,"engine":"apksim","version":"1","platform":"android",
            "applicationId":"com.example.app","state":"ready","offline":false,"operations":["tap"]
        });
        assert!(discarded(listing(vec![entry.clone()]), &id).is_err());
        let new = discarded(listing(vec![entry.clone()]), &other).unwrap();
        assert_eq!(new.instances[0].device_id, id);
        assert!(discarded(listing(vec![entry.clone(), entry.clone()]), &other).is_err());
        for invalid in ["android-emulator:Example".to_owned(), format!("ios-instance:{}", "a".repeat(32))] {
            entry["deviceId"] = json!(invalid);
            assert!(discarded(listing(vec![entry.clone()]), &other).is_err());
        }
        assert!(discarded(listing(Vec::new()), &id).unwrap().instances.is_empty());
    }
}

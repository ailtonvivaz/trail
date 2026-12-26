//! The Simulator profile: what is turned off in a simulator so it starts lighter.

use trail_api as api;
use trail_client_models::{
    TrailSimulatorMeasurement, TrailSimulatorProfile, TrailSimulatorProfileCatalog, TrailSimulatorProfileChange,
};

use super::{mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn simulator_profile_catalog(&self) -> TrailClientResult<TrailSimulatorProfileCatalog> {
        Ok(send!(self, get_simulator_profile_catalog).into())
    }

    pub async fn simulator_profile(
        &self,
        device_id: Option<&str>,
        bundle_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        if let Some(device_id) = device_id {
            self.validate_operation_identity(device_id)?;
        }
        let request = api::SimulatorProfileReadRequest {
            device_id: device_id.map(str::to_owned),
            bundle_id: bundle_id.map(str::to_owned),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        mapped(send!(self, get_simulator_profile, request))
    }

    pub async fn change_simulator_profile(
        &self,
        change: TrailSimulatorProfileChange,
        device_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        use TrailSimulatorProfileChange as Change;
        use api::SimulatorProfileChangeOperation as Operation;

        if let Some(device_id) = device_id {
            self.validate_operation_identity(device_id)?;
        }
        let (mut feature, mut slim_enabled, mut reason) = (None, None, None);
        let operation = match change {
            Change::SetSlim { enabled } => {
                slim_enabled = Some(enabled);
                Operation::SetSlim
            }
            Change::EnableFeature { feature: id, reason: why } => {
                (feature, reason) = (Some(id), Some(why));
                Operation::EnableFeature
            }
            Change::DisableFeature { feature: id, reason: why } => {
                (feature, reason) = (Some(id), Some(why));
                Operation::DisableFeature
            }
            Change::SlimNow => Operation::SlimNow,
            Change::RestoreStock => Operation::RestoreStock,
            Change::ResetDevice => Operation::ResetDevice,
            Change::ClearAppleWidgets => Operation::ClearAppleWidgets,
            Change::RestoreHomeLayout => Operation::RestoreHomeLayout,
            Change::CancelHomeLayoutChange => Operation::CancelHomeLayoutChange,
            Change::SetAll { enabled, reason: why } => {
                reason = Some(why);
                if enabled { Operation::EnableAll } else { Operation::DisableAll }
            }
        };
        let request = api::SimulatorProfileChangeRequest {
            device_id: device_id.map(str::to_owned),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            operation,
            feature,
            slim_enabled,
            reason,
        };
        mapped(send!(self, change_simulator_profile, request))
    }

    pub async fn measure_simulator_profile(
        &self,
        device_id: &str,
        top_count: i64,
    ) -> TrailClientResult<TrailSimulatorMeasurement> {
        self.validate_operation_identity(device_id)?;
        let request = api::SimulatorProfileMeasurementRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            top_count: Some(top_count),
        };
        Ok(send!(self, measure_simulator_profile, request).into())
    }
}

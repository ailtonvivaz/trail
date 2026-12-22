//! Language, region, time zone and clock of a device.

use trail_api as api;
use trail_client_models::{RegionalChangeResult, RegionalChanges, RegionalSettingsResult};

use super::{Refusal, mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn regional_settings(&self, device_id: &str) -> TrailClientResult<RegionalSettingsResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.tool_request(device_id);
        mapped(send!(self, read_regional_settings, request))
    }

    pub async fn apply_regional_changes(
        &self,
        device_id: &str,
        changes: &RegionalChanges,
        relaunch_arguments: &[String],
    ) -> TrailClientResult<RegionalChangeResult> {
        self.change_regional_settings(device_id, changes, relaunch_arguments, false).await
    }

    pub async fn preview_regional_changes(
        &self,
        device_id: &str,
        changes: &RegionalChanges,
    ) -> TrailClientResult<RegionalChangeResult> {
        self.change_regional_settings(device_id, changes, &[], true).await
    }

    async fn change_regional_settings(
        &self,
        device_id: &str,
        changes: &RegionalChanges,
        relaunch_arguments: &[String],
        dry_run: bool,
    ) -> TrailClientResult<RegionalChangeResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::RegionalChangeRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            changes: changes.into(),
            relaunch_arguments: (!relaunch_arguments.is_empty()).then(|| relaunch_arguments.to_vec()),
            dry_run: dry_run.then_some(true),
        };
        let answer = send!(self, change_regional_settings, request);
        RegionalChangeResult::from_wire(answer, dry_run).map_err(Refusal::into_client)
    }
}

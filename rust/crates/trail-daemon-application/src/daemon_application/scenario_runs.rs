//! Scenario Runs.

use std::path::PathBuf;

use trail_base::{DeviceId, TrailResult};
use trail_daemon_runtime::DaemonDeviceStateBoard;
use trail_runtime::SessionOwnerRequest;
use trail_wire::ActionPlanClient;
use trail_workspace::ScenarioRun;

use super::DaemonApplication;
use crate::features::scenario_runs::{ScenarioRunSelector, ScenarioRunStart};

impl DaemonApplication {
    /// Starts a Run of a parsed Scenario. On a physical device, erasing app data needs this call's
    /// confirmation, checked before the first step.
    pub async fn start_scenario_run(
        &self,
        start: ScenarioRunStart,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        client: ActionPlanClient<'_>,
    ) -> TrailResult<ScenarioRun> {
        let _work = self.admit_work()?;
        self.scenario_runs.start(start, device_id, owner, client).await
    }

    /// Never withdraw the target while a Run is admitting or performing steps.
    pub async fn discard_instance(&self, id: DeviceId) -> TrailResult<()> {
        use trail_base::{TrailError, TrailErrorCode};
        use trail_runtime::{ConfirmableEffect, ConfirmationRequest, ConfirmationScope, SessionCallConfirmation};
        self.require_admission()?;
        if !id.is_instance() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Name a local app instance to discard."));
        }
        if !SessionCallConfirmation::is_confirmed() {
            return Err(ConfirmationRequest {
                scope: ConfirmationScope::EveryCall,
                ..ConfirmationRequest::new(
                    ConfirmableEffect::new("instance.discard"),
                    "Stops this app instance and deletes its temporary data.",
                )
            }
            .required_error());
        }
        self.scenario_runs.discard_instance(id).await
    }

    pub fn read_scenario_run(&self, selector: &ScenarioRunSelector) -> TrailResult<ScenarioRun> {
        self.scenario_runs.read(selector)
    }

    pub async fn cancel_scenario_run(&self, selector: &ScenarioRunSelector) -> TrailResult<ScenarioRun> {
        self.scenario_runs.cancel(selector).await
    }

    /// Where the Run is written: `<data>/runs/<runId>/`.
    pub fn scenario_run_directory(&self, run_id: &str) -> PathBuf {
        self.scenario_runs.run_directory(run_id)
    }

    /// Every change of each device's latest Scenario Run: the source of the `scenarioRun` topic.
    pub fn scenario_run_states(&self) -> &DaemonDeviceStateBoard<ScenarioRun> {
        &self.scenario_runs.states
    }
}

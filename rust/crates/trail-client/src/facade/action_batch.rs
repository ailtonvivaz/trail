//! Action batches and element assertions: the daemon checks every step, runs it through that step's
//! own call and answers a line per step.

use std::collections::BTreeMap;

use serde_json::Value;
use trail_api as api;
use trail_base::{OnDrop, TrailErrorCode};
use trail_client_models::{
    ElementWaitCondition, SynchronizationResult, TrailActionBatchDetail, TrailActionBatchResult, TrailElementAssertion,
};
use trail_logging::{Area, LogValue, Logger};

use super::{mapped, require_projection, send};
use crate::{TrailActionBatchStep, TrailClient, TrailClientError, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "action-batch");

fn wire_step(step: &TrailActionBatchStep) -> TrailClientResult<api::ActionBatchStep> {
    let value = Value::Object(step.clone().into_iter().collect());
    serde_json::from_value(value).map_err(|error| {
        LOG.debug("A batch step has no wire form", &[("error", LogValue::private(error))]);
        TrailClientError::new(TrailErrorCode::DaemonUnavailable, "The Trail daemon could not be reached.")
            .retryable(true)
            .cause(TrailErrorCode::Internal)
    })
}

impl TrailClient {
    /// Runs `steps` on the device in one call and answers when the last one ends. Dropping the
    /// future cancels the batch on the daemon before its next step.
    ///
    /// `secrets` fill `${NAME}` in the steps; their values never come back in the answer.
    pub async fn run_action_batch(
        &self,
        device_id: &str,
        steps: &[TrailActionBatchStep],
        secrets: &BTreeMap<String, String>,
        batch_id: &str,
        agent_evidence: bool,
    ) -> TrailClientResult<TrailActionBatchResult> {
        self.validate_operation_identity(device_id)?;
        // A batch has effects: it is never replayed on a refreshed endpoint.
        let state = self.ensure_daemon_state().await?;
        let wire = self.wire(state.endpoint.naming(self.client_name()));
        let request = api::ActionBatchRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            batch_id: batch_id.to_owned(),
            steps: steps.iter().map(wire_step).collect::<TrailClientResult<_>>()?,
            secrets: (!secrets.is_empty()).then(|| secrets.clone()),
            perception_projection: agent_evidence.then_some(api::PerceptionProjection::Agent),
        };
        let abandoned = {
            let client = self.clone();
            let batch_id = batch_id.to_owned();
            OnDrop::new(move || client.cancel_abandoned_batch(batch_id))
        };
        let response = wire.run_action_batch(&request).await;
        abandoned.disarm();
        let result: TrailActionBatchResult = mapped(response?.result)?;
        require_projection(
            result.synchronization.as_ref().and_then(|synchronization| synchronization.terminal_snapshot.as_deref()),
            agent_evidence,
        )?;
        Ok(result)
    }

    /// A recent batch by id with the full answer of each step that ran.
    pub async fn read_action_batch(&self, batch_id: &str) -> TrailClientResult<TrailActionBatchDetail> {
        mapped(send!(self, read_action_batch, api::ActionBatchQueryRequest { batch_id: batch_id.to_owned() }).detail)
    }

    /// Cancels a running batch before its next step and answers its result.
    pub async fn cancel_action_batch(&self, batch_id: &str) -> TrailClientResult<TrailActionBatchResult> {
        mapped(send!(self, cancel_action_batch, api::ActionBatchQueryRequest { batch_id: batch_id.to_owned() }).result)
    }

    /// Whether `condition` holds on screen within the timeout. `passed: false` is the app's answer;
    /// a screen that could not be read is an error.
    #[allow(clippy::too_many_arguments, reason = "one argument per field of the request")]
    pub async fn assert_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: &ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: Option<u64>,
        agent_evidence: bool,
    ) -> TrailClientResult<TrailElementAssertion> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = application_id {
            self.validate_application_identity(application_id)?;
        }
        let wire_integer = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
        let response = send!(
            self,
            assert_element,
            api::ElementAssertionRequest {
                device_id: device_id.to_owned(),
                client_kind: self.client_kind,
                client_instance_id: self.client_instance_id.clone(),
                application_id: application_id.map(str::to_owned),
                element: condition.into(),
                timeout_milliseconds: wire_integer(timeout_milliseconds),
                poll_interval_milliseconds: poll_interval_milliseconds.map(wire_integer),
                perception_projection: agent_evidence.then_some(api::PerceptionProjection::Agent),
            }
        );
        let synchronization: SynchronizationResult = mapped(response.result)?;
        require_projection(synchronization.terminal_snapshot.as_deref(), agent_evidence)?;
        Ok(TrailElementAssertion { passed: response.passed, synchronization })
    }

    /// Best effort, from the drop of an abandoned batch.
    fn cancel_abandoned_batch(self, batch_id: String) {
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            LOG.debug("An abandoned batch had no runtime to cancel it", &[("batch", LogValue::id(&batch_id))]);
            return;
        };
        runtime.spawn(async move {
            if let Err(error) = self.cancel_action_batch(&batch_id).await {
                // The batch may not have reached the daemon yet, or already ended.
                LOG.debug(
                    "Cancelling an abandoned batch failed",
                    &[("batch", LogValue::id(&batch_id)), ("error", LogValue::private(error))],
                );
            }
        });
    }
}

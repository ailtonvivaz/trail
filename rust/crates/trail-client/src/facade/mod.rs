//! The typed operations of a client: validate, build the request, call the daemon, map the answer.
//! Generated wire types stop here, except for the few contract enums a caller passes straight through.

mod accessibility;
mod action_batch;
mod camera;
mod capture_settings;
mod client;
mod desktop_link;
mod desktop_parity;
mod device_drivers;
mod device_pairing;
mod device_use;
mod diagnostics;
mod host_operations;
mod host_tools;
mod instances;
mod location_places;
mod microphone;
mod microphone_presets;
mod network_body;
mod network_relaunch;
mod network_sharing;
mod notifications;
mod platform_setup;
mod progress;
mod quit_settings;
mod regional;
mod remote_access;
mod scenario;
mod screen_reader;
mod simulator_profile;
mod sound_output;
mod toolsets;
mod web_mirror;

pub use client::InputOptions;
pub use desktop_link::TrailDesktopLink;
pub use device_use::device_use_failure;
pub use diagnostics::modeled_error;
pub use host_operations::ShutdownProgress;
pub use notifications::{NotificationAction, NotificationReceipt};
pub use remote_access::TrailRemoteAccessAction;
pub use scenario::TrailScenarioEnvironment;

use std::convert::Infallible;

use trail_base::TrailErrorCode;
use trail_client_models::{PerceptionProjection, PerceptionSnapshot};

use crate::channel::{model_error, require_resolved_device_id};
use crate::{TrailClient, TrailClientError, TrailClientResult};

/// Sends one REST operation through `TrailClient::call`, so it gets the ready daemon, the single
/// credential refresh and the timing of every other call.
macro_rules! send {
    ($client:expr, $operation:ident, $body:expr) => {{
        let body = $body;
        $client
            .call(|wire| {
                let body = &body;
                async move { wire.$operation(body).await }
            })
            .await?
    }};
    ($client:expr, $operation:ident) => {
        $client.call(|wire| async move { wire.$operation().await }).await?
    };
}
pub(crate) use send;

/// Why a model refused an answer; a model that takes every answer never does.
pub trait Refusal {
    fn into_client(self) -> TrailClientError;
}

impl Refusal for trail_client_models::TrailClientError {
    fn into_client(self) -> TrailClientError {
        model_error(self)
    }
}

impl Refusal for Infallible {
    fn into_client(self) -> TrailClientError {
        match self {}
    }
}

/// The answer as the client's model; an answer the model refuses is the client's own failure.
pub fn mapped<M, W>(answer: W) -> TrailClientResult<M>
where
    M: TryFrom<W>,
    M::Error: Refusal,
{
    M::try_from(answer).map_err(Refusal::into_client)
}

pub(crate) fn invalid_argument(message: impl Into<String>) -> TrailClientError {
    TrailClientError::new(TrailErrorCode::InvalidArgument, message)
}

pub(crate) fn protocol_mismatch(message: impl Into<String>) -> TrailClientError {
    TrailClientError::new(TrailErrorCode::ProtocolMismatch, message)
}

impl TrailClient {
    /// The body of the tool operations that only name a device and who asks.
    pub(crate) fn tool_request(&self, device_id: &str) -> trail_api::ToolOperationRequest {
        trail_api::ToolOperationRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        }
    }

    pub(crate) fn validate_operation_identity(&self, device_id: &str) -> TrailClientResult<()> {
        if device_id.is_empty() {
            return Err(invalid_argument("The device ID must not be empty.").detail("field", "deviceId"));
        }
        if self.client_instance_id.is_empty() {
            return Err(
                invalid_argument("The client instance ID must not be empty.").detail("field", "clientInstanceId")
            );
        }
        Ok(())
    }

    pub(crate) fn validate_application_identity(&self, application_id: &str) -> TrailClientResult<()> {
        let blank_or_control = |c: char| c.is_whitespace() || c.is_control() || c == '\u{200B}';
        if application_id.is_empty() || application_id.len() > 255 || application_id.chars().any(blank_or_control) {
            return Err(invalid_argument("The application ID is invalid.").detail("field", "applicationId"));
        }
        Ok(())
    }
}

/// The daemon must answer with the element shape the request selected; a request that names no
/// projection selects the canonical tree.
pub(crate) fn require_projection(snapshot: Option<&PerceptionSnapshot>, agent_evidence: bool) -> TrailClientResult<()> {
    let Some(snapshot) = snapshot else { return Ok(()) };
    let expected = if agent_evidence { PerceptionProjection::Agent } else { PerceptionProjection::Canonical };
    if snapshot.projection != expected {
        return Err(protocol_mismatch("The daemon returned perception in a different projection.")
            .detail("requested", expected.as_str())
            .detail("received", snapshot.projection.as_str()));
    }
    Ok(())
}

pub(crate) fn validate_resolved_device_id(device_id: &str, context: &str) -> TrailClientResult<()> {
    require_resolved_device_id(device_id, context)
}

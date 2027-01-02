//! The operations, by area of the contract.

mod accessibility;
mod action_batch;
mod app_data;
mod applications;
mod camera;
mod captures;
mod crashes;
mod deep_links;
mod device_control;
mod device_frames;
mod devices;
mod input;
mod instances;
mod location;
mod microphone;
mod network;
mod network_sharing;
mod pairing;
mod perception;
mod platform_setup;
mod posture;
mod remote_access;
mod scenarios;
mod sessions;
mod settings;
mod simulation;
mod simulator_profile;
mod sound_output;
mod tools;
mod web_mirror;

use std::collections::HashMap;
use std::fmt;

use futures_util::future::BoxFuture;

use crate::call::Call;
use crate::{OperationRequest, OperationResult, OperationServices};

type Handler = fn(Call) -> BoxFuture<'static, OperationResult>;

/// The operations of one area: each contract `operationId` with the function that serves it.
macro_rules! operations {
    ($($id:literal => $serve:ident),* $(,)?) => {
        pub(super) const OPERATIONS: &[(&str, super::Handler)] =
            &[$(($id, |call| ::std::boxed::Box::pin($serve(call)))),*];
    };
}
use operations;

pub use accessibility::screen_reader_read_response;
pub use microphone::{microphone_driver_report, microphone_preset_collection};
pub use remote_access::access_status;

/// Finds the function that serves an operation of the contract.
pub struct OperationTable {
    services: OperationServices,
    handlers: HashMap<&'static str, Handler>,
}

impl fmt::Debug for OperationTable {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OperationTable").field("operations", &self.handlers.len()).finish_non_exhaustive()
    }
}

impl OperationTable {
    pub fn new(services: OperationServices) -> Self {
        let handlers = [
            accessibility::OPERATIONS,
            action_batch::OPERATIONS,
            app_data::OPERATIONS,
            applications::OPERATIONS,
            camera::OPERATIONS,
            captures::OPERATIONS,
            crashes::OPERATIONS,
            deep_links::OPERATIONS,
            device_control::OPERATIONS,
            device_frames::OPERATIONS,
            devices::OPERATIONS,
            input::OPERATIONS,
            network::OPERATIONS,
            network_sharing::OPERATIONS,
            pairing::OPERATIONS,
            perception::OPERATIONS,
            platform_setup::OPERATIONS,
            location::OPERATIONS,
            microphone::OPERATIONS,
            posture::OPERATIONS,
            remote_access::OPERATIONS,
            instances::OPERATIONS,
            scenarios::OPERATIONS,
            sessions::OPERATIONS,
            settings::OPERATIONS,
            simulation::OPERATIONS,
            simulator_profile::OPERATIONS,
            sound_output::OPERATIONS,
            tools::OPERATIONS,
            web_mirror::OPERATIONS,
        ]
        .into_iter()
        .flatten()
        .copied()
        .collect();
        Self { services, handlers }
    }

    /// The operations this daemon serves, by `operationId`.
    pub fn operation_ids(&self) -> impl Iterator<Item = &'static str> {
        self.handlers.keys().copied()
    }

    /// Serves `request` as the operation `operation_id`; `None` when this daemon does not serve it.
    /// Dropping the future abandons the work at its next wait.
    pub fn serve(&self, operation_id: &str, request: OperationRequest) -> Option<BoxFuture<'static, OperationResult>> {
        let handler = self.handlers.get(operation_id)?;
        Some(handler(Call::new(self.services.clone(), request)))
    }
}

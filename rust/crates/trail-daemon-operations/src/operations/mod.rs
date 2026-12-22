//! The operations, by area of the contract.

mod applications;
mod deep_links;
mod device_control;
mod device_frames;
mod devices;
mod input;
mod pairing;
mod perception;
mod sessions;
mod settings;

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
            applications::OPERATIONS,
            deep_links::OPERATIONS,
            device_control::OPERATIONS,
            device_frames::OPERATIONS,
            devices::OPERATIONS,
            input::OPERATIONS,
            pairing::OPERATIONS,
            perception::OPERATIONS,
            sessions::OPERATIONS,
            settings::OPERATIONS,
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

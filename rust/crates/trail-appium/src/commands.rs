//! Commands that differ between servers. The form that worked is kept for the session; an
//! operation no form of works is refused from then on.

use std::collections::{BTreeSet, HashMap};
use std::sync::Mutex;

use reqwest::Method;
use serde_json::{Value, json};
use trail_base::TrailResult;
use trail_logging::LogValue;

use crate::failure::{Effect, unavailable};
use crate::farm_session::FarmSession;
use crate::{LOG, locked};

/// One way to ask for something, relative to the session.
pub(crate) struct Call {
    pub(crate) method: Method,
    pub(crate) path: String,
    pub(crate) body: Option<Value>,
}

impl Call {
    pub(crate) fn get(path: impl Into<String>) -> Self {
        Self { method: Method::GET, path: path.into(), body: None }
    }

    pub(crate) fn post(path: impl Into<String>, body: Value) -> Self {
        Self { method: Method::POST, path: path.into(), body: Some(body) }
    }

    /// A driver's `mobile:` command.
    pub(crate) fn mobile(command: &str, arguments: Value) -> Self {
        Self::post("execute/sync", json!({ "script": format!("mobile: {command}"), "args": [arguments] }))
    }
}

#[derive(Default)]
pub(crate) struct CommandTable {
    working: Mutex<HashMap<&'static str, usize>>,
    refused: Mutex<BTreeSet<&'static str>>,
}

impl FarmSession {
    /// Runs the first form of `operation` the server has. Another form is tried only after the
    /// server said it has no such command, so nothing runs twice.
    pub(crate) async fn run(&self, operation: &'static str, effect: Effect, forms: Vec<Call>) -> TrailResult<Value> {
        if locked(&self.commands.refused).contains(operation) {
            return Err(unavailable(operation));
        }
        let known = locked(&self.commands.working).get(operation).copied().unwrap_or(0);
        let order = (0..forms.len()).map(|step| (known + step) % forms.len().max(1));
        for index in order {
            let call = &forms[index];
            match self.send(&call.method, &call.path, call.body.as_ref(), effect).await {
                Ok(value) => {
                    locked(&self.commands.working).insert(operation, index);
                    return Ok(value);
                }
                Err(failure) if failure.is_unsupported() => {
                    LOG.debug(
                        "The server has no such command",
                        &[("operation", LogValue::public(operation)), ("form", LogValue::public(index))],
                    );
                }
                Err(failure) => return Err(self.error(&failure, operation, effect)),
            }
        }
        locked(&self.commands.refused).insert(operation);
        Err(unavailable(operation))
    }
}

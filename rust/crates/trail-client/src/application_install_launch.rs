//! Install then launch, used by every surface (CLI and MCP) with its own install and launch calls,
//! so the rule lives here and not in each consumer.

use std::future::Future;

use serde::{Deserialize, Serialize};
use trail_client_models::ApplicationOperationReceipt;

use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

/// The install receipt and, because the app was launched right after, the launch receipt.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ApplicationInstallLaunchResult {
    pub install: ApplicationOperationReceipt,
    pub launch: ApplicationOperationReceipt,
}

pub struct ApplicationInstallLaunch;

impl ApplicationInstallLaunch {
    /// Installs, then launches the application the install reported. A launch that needs an
    /// identifier the install did not report fails loudly instead of launching "whatever is
    /// selected", which could be a different app.
    pub async fn perform<I, L, F>(install: I, launch: L) -> TrailClientResult<ApplicationInstallLaunchResult>
    where
        I: Future<Output = TrailClientResult<ApplicationOperationReceipt>>,
        L: FnOnce(String) -> F,
        F: Future<Output = TrailClientResult<ApplicationOperationReceipt>>,
    {
        let installed = install.await?;
        let Some(application_id) = installed.application_id.clone() else {
            return Err(TrailClientError::new(
                TrailClientErrorCode::Internal,
                "The install finished but did not report the application identifier, so it was not launched. \
                 Launch it by identifier with app launch.",
            )
            .correlation_id(installed.metadata.correlation_id));
        };
        Ok(ApplicationInstallLaunchResult { launch: launch(application_id).await?, install: installed })
    }
}

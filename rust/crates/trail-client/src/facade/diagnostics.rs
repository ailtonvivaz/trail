//! The diagnostics archive: one implementation for the CLI, the MCP tool and the apps.

use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use trail_client_models::{DaemonHealth, DeviceList, HostReadinessReport, TrailClientKind};
use trail_logging::{Area, LogValue, Logger};
use trail_support_export::{DiagnosticsDaemon, DiagnosticsEnvironment, DiagnosticsExport, DiagnosticsExporter};

use super::{Refusal, invalid_argument};
use crate::{TrailClient, TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "diagnostics");

impl TrailClient {
    /// Writes the archive at `destination` (a file or a folder), or in this data folder's diagnostics.
    pub async fn export_diagnostics(
        &self,
        destination: Option<&Path>,
        note: Option<&str>,
    ) -> TrailClientResult<DiagnosticsExport> {
        let configuration = &self.configuration;
        let daemon = crate::installation::resolve_daemon_executable(
            configuration.daemon_executable.as_deref(),
            crate::installation::current_executable().as_deref(),
        );
        let kind = TrailClientKind::from_raw(self.client_kind.as_str())
            .ok_or_else(|| invalid_argument("This value is not supported."))?;
        let environment = DiagnosticsEnvironment::live(
            configuration.data_directory.clone(),
            kind,
            daemon,
            Arc::new(Diagnosed(self.clone())),
        );
        DiagnosticsExporter::new(environment).export(destination, note).await.map_err(Refusal::into_client)
    }
}

/// The daemon as the diagnostics export asks it.
struct Diagnosed(TrailClient);

#[async_trait]
impl DiagnosticsDaemon for Diagnosed {
    async fn status(&self) -> trail_client_models::DaemonStatus {
        // Both types write the same JSON.
        let status = self.0.daemon_status().await;
        serde_json::to_value(&status).and_then(serde_json::from_value).unwrap_or_else(|error| {
            LOG.debug("The daemon status could not be read.", &[("error", LogValue::private(error.to_string()))]);
            trail_client_models::DaemonStatus::Indeterminate { reason: "The daemon status is unreadable.".to_owned() }
        })
    }

    async fn health(&self) -> Result<Option<DaemonHealth>, trail_client_models::TrailClientError> {
        self.0.daemon_health().await.and_then(|health| health.map(super::mapped).transpose()).map_err(modeled_error)
    }

    async fn host_readiness(&self) -> Result<Option<HostReadinessReport>, trail_client_models::TrailClientError> {
        self.0.existing_daemon_host_readiness().await.map_err(modeled_error)
    }

    async fn devices(&self) -> Result<Option<DeviceList>, trail_client_models::TrailClientError> {
        self.0.existing_daemon_devices().await.map_err(modeled_error)
    }
}

/// The error as the models carry it.
pub fn modeled_error(source: TrailClientError) -> trail_client_models::TrailClientError {
    let code = |code: TrailClientErrorCode| {
        trail_client_models::TrailClientErrorCode::from_raw(code.as_str())
            .unwrap_or(trail_client_models::TrailClientErrorCode::Internal)
    };
    let mut error = trail_client_models::TrailClientError::new(code(source.code), source.message);
    error.retryable = source.retryable;
    error.correlation_id = source.correlation_id;
    error.details = source
        .details
        .into_iter()
        .map(|detail| trail_client_models::TrailErrorDetail::new(detail.key, detail.value))
        .collect();
    error.causes = source.causes.into_iter().map(code).collect();
    error
}

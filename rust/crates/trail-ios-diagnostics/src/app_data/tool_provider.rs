//! The app data tool: the container `simctl` names, read on the host.

use std::sync::atomic::Ordering;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace, EventStream, OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{
    AppDataChangeObserving, AppDataContent, AppDataListSourcesRequest, AppDataReadContentRequest,
    AppDataReadTableRequest, AppDataSourceListPayload, AppDataTablePage, AppDataToolProvider, FileTreeDepth,
};
use trail_ios_toolchain::SimulatorCommand;
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{ToolCapabilityId, ToolSessionContext};

use super::IosSimulatorAppDataReader;
use super::app_data_reader::read_failure;
use crate::IosSimulatorDiagnosticsProvider;

static LOG: Logger = Logger::new(Area::Ios, "app-data.provider");

#[async_trait]
impl AppDataToolProvider<ToolSessionContext> for IosSimulatorDiagnosticsProvider {
    async fn list_app_data_sources(
        &self,
        request: &AppDataListSourcesRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<AppDataSourceListPayload> {
        let reader = self.app_data_reader(&request.application_id, context).await?;
        perform_file_read(reader, |reader| reader.list_sources()).await
    }

    async fn read_app_data_content(
        &self,
        request: &AppDataReadContentRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<AppDataContent> {
        let reader = self.app_data_reader(&request.application_id, context).await?;
        let source_id = request.source_id.clone();
        perform_file_read(reader, move |reader| reader.read_content(&source_id)).await
    }

    async fn read_app_data_table(
        &self,
        request: &AppDataReadTableRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<AppDataTablePage> {
        let reader = self.app_data_reader(&request.application_id, context).await?;
        let request = request.clone();
        perform_file_read(reader, move |reader| {
            reader.read_table(
                &request.source_id,
                &request.table,
                request.offset,
                request.limit,
                request.include_internal,
            )
        })
        .await
    }
}

#[async_trait]
impl AppDataChangeObserving<ToolSessionContext> for IosSimulatorDiagnosticsProvider {
    /// The host's folder events of the data container: a write the app makes there (preferences, a
    /// database, its write-ahead log) reaches the observation without a read.
    async fn app_data_changes(
        &self,
        application_id: &str,
        _source_id: Option<&str>,
        context: &ToolSessionContext,
    ) -> TrailResult<EventStream<()>> {
        let reader = self.app_data_reader(application_id, context).await?;
        // Apps write `tmp/` and `Library/Caches/` all the time and no source comes from them.
        let depth = FileTreeDepth::Files { ignoring: vec!["tmp/".to_owned(), "Library/Caches/".to_owned()] };
        let label = format!("app-data.{}.{application_id}", context.device_id().native_identifier());
        Ok(self.folder_watcher.changes(&reader.container, depth, &label).unwrap_or_else(|| {
            let (sender, changes) = trail_base::event_stream(trail_base::Buffering::Newest(1));
            sender.finish();
            changes
        }))
    }
}

impl IosSimulatorDiagnosticsProvider {
    async fn app_data_reader(
        &self,
        application_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<IosSimulatorAppDataReader> {
        let device_id = context.device_id();
        if device_id.namespace() != DeviceNamespace::IosSimulator {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS Simulator App Data provider cannot serve this device namespace.",
            )
            .detail("deviceId", device_id.as_str())
            .detail("capability", ToolCapabilityId::AppData.as_str()));
        }

        let command = SimulatorCommand::new(
            &self.configuration.xcrun_path,
            ["simctl", "get_app_container", device_id.native_identifier(), application_id, "data"],
        )
        .output_limit_bytes(1_024 * 1_024);
        let timeout = self.policy.app_data_container_timeout.max(Duration::from_nanos(1));
        let result =
            self.executor.run(command, timeout).await.map_err(|error| native_app_data_error(&error, device_id))?;

        if !result.termination.succeeded() {
            LOG.debug(
                "Could not resolve the App Data container",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                "The application data container is unavailable in the iOS Simulator.",
            )
            .detail("deviceId", device_id.as_str())
            .detail("applicationId", application_id));
        }
        let path = result.standard_output.trim();
        if path.is_empty() || path == "(null)" {
            return Err(TrailError::new(TrailErrorCode::TargetNotFound, "This app has no data to show.")
                .detail("reason", "app_data_container_missing")
                .detail("deviceId", device_id.as_str())
                .detail("applicationId", application_id));
        }
        if !path.starts_with('/') || path.contains('\n') {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "CoreSimulator returned an invalid application data container path.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        if !result.standard_error.is_empty() {
            LOG.debug(
                "CoreSimulator App Data container diagnostic",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
        }
        Ok(IosSimulatorAppDataReader::new(path, application_id))
    }
}

/// Reads on a blocking thread; a caller that stops waiting interrupts the read.
async fn perform_file_read<T: Send + 'static>(
    reader: IosSimulatorAppDataReader,
    operation: impl FnOnce(&IosSimulatorAppDataReader) -> TrailResult<T> + Send + 'static,
) -> TrailResult<T> {
    let cancelled = reader.cancellation();
    let guard = OnDrop::new(move || cancelled.store(true, Ordering::Relaxed));
    let result = tokio::task::spawn_blocking(move || operation(&reader)).await;
    guard.disarm();
    result.unwrap_or_else(|error| Err(read_failure(&error)))
}

fn native_app_data_error(error: &TrailError, device_id: &DeviceId) -> TrailError {
    LOG.debug(
        "Resolving the App Data container failed",
        &[("device", LogValue::public(device_id.clone())), ("cause", LogValue::error(error))],
    );
    match error.code {
        TrailErrorCode::Cancelled => {
            TrailError::new(TrailErrorCode::Cancelled, "Reading iOS Simulator App Data was cancelled.")
                .detail("deviceId", device_id.as_str())
        }
        TrailErrorCode::Timeout => TrailError::new(
            TrailErrorCode::Timeout,
            "Resolving the iOS Simulator App Data container exceeded its deadline.",
        )
        .retryable(true)
        .detail("deviceId", device_id.as_str()),
        _ => TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "Could not resolve the iOS Simulator App Data container.",
        )
        .retryable(true)
        .detail("deviceId", device_id.as_str()),
    }
}

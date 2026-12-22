use std::sync::Arc;

use async_trait::async_trait;
use trail_android::{AndroidRunningInstance, AndroidSubprocessScreenshotCommandExecutor};
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;
use trail_diagnostics::{
    AppDataChangeObserving, AppDataContent, AppDataListSourcesRequest, AppDataReadContentRequest,
    AppDataReadTableRequest, AppDataSourceListPayload, AppDataTablePage, AppDataToolProvider,
};
use trail_logging::LogValue;
use trail_tools::{
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};

use super::android_app_data_change_watcher::{merged_ending_with_first, mmkv_ticks};
use super::android_app_data_reader::LOG;
use super::{
    AndroidAppDataChangeHub, AndroidAppDataCommandClient, AndroidAppDataReader, AndroidAppDataSourceRegistry,
    AndroidAppDataSourceScope, AndroidAppDataWatchKey,
};
use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};

#[async_trait]
impl<P: AndroidToolsPlatform> AppDataToolProvider<ToolSessionContext> for AndroidToolsBacking<P> {
    async fn list_app_data_sources(
        &self,
        request: &AppDataListSourcesRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<AppDataSourceListPayload> {
        let (reader, instance) = self.app_data_reader(&request.application_id, context).await?;
        let payload = reader.list_sources().await?;
        self.confirm_instance(&instance, context).await?;
        AndroidAppDataSourceRegistry::shared().publish(payload, &scope(context, &request.application_id))
    }

    async fn read_app_data_content(
        &self,
        request: &AppDataReadContentRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<AppDataContent> {
        let (reader, instance) = self.app_data_reader(&request.application_id, context).await?;
        let source = AndroidAppDataSourceRegistry::shared()
            .resolve(&request.source_id, &scope(context, &request.application_id))?;
        let content = reader.read_content(&source.relative_path).await?;
        self.confirm_instance(&instance, context).await?;
        Ok(content)
    }

    async fn read_app_data_table(
        &self,
        request: &AppDataReadTableRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<AppDataTablePage> {
        let (reader, instance) = self.app_data_reader(&request.application_id, context).await?;
        let source = AndroidAppDataSourceRegistry::shared()
            .resolve(&request.source_id, &scope(context, &request.application_id))?;
        let page = reader
            .read_table(&source.relative_path, &request.table, request.offset, request.limit, request.include_internal)
            .await?;
        self.confirm_instance(&instance, context).await?;
        Ok(page)
    }
}

/// The application's data folders watched on the device by `inotifyd`: a write the app makes to its
/// preferences or databases, and MMKV files coming or going, reach the observation without a read.
/// The content of one MMKV source adds a timer (no event for its writes). An app `run-as` refuses
/// ends the stream; the observation then stays on its safety interval, as its reads fail the same
/// way.
#[async_trait]
impl<P: AndroidToolsPlatform> AppDataChangeObserving<ToolSessionContext> for AndroidToolsBacking<P> {
    async fn app_data_changes(
        &self,
        application_id: &str,
        source_id: Option<&str>,
        context: &ToolSessionContext,
    ) -> TrailResult<EventStream<()>> {
        self.validate(context)?;
        let instance = self.require_instance(context).await?;
        let adb_path = self.adb_executable_path.as_ref().ok_or_else(adb_unavailable)?;
        let key = AndroidAppDataWatchKey {
            serial: instance.serial,
            boot_identity: instance.boot_identity,
            application_id: application_id.to_owned(),
        };
        let files = AndroidAppDataChangeHub::shared().changes(&key, adb_path);
        let Some(source_id) = source_id else { return Ok(files) };
        match AndroidAppDataSourceRegistry::shared().resolve(source_id, &scope(context, application_id)) {
            Ok(source) if source.relative_path.starts_with("files/mmkv/") => {
                Ok(merged_ending_with_first(files, mmkv_ticks(application_id, self.clock.clone())))
            }
            Ok(_) => Ok(files),
            Err(error) => {
                // A token this Session did not issue: the content read refuses it the same way, so
                // the folder signal alone is enough.
                LOG.debug(
                    "App Data signal for an unknown source; folder events only",
                    &[("applicationId", LogValue::private(application_id)), ("error", LogValue::error(&error))],
                );
                Ok(files)
            }
        }
    }
}

fn scope(context: &ToolSessionContext, application_id: &str) -> AndroidAppDataSourceScope {
    AndroidAppDataSourceScope::new(context, application_id)
}

fn adb_unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "ADB is unavailable for Android App Data.")
        .detail("capability", ToolCapabilityId::AppData.as_str())
        .cause(TrailErrorCode::HostTransportUnavailable)
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    pub fn app_data_capability(&self) -> ToolCapabilityAvailability {
        let (status, diagnostic) = if self.adb_executable_path.is_none() {
            let diagnostic = self.host_tool_diagnostic.clone().unwrap_or_else(|| {
                SafeDiagnostic::new(
                    "android_app_data_adb_unavailable",
                    "ADB is unavailable for Android App Data.",
                    Vec::new(),
                )
            });
            (ToolCapabilityStatus::Unavailable, diagnostic)
        } else {
            let diagnostic = SafeDiagnostic::new(
                "android_app_data_run_as_conditional",
                "Android App Data is available only when the selected application permits run-as access.",
                Vec::new(),
            );
            (ToolCapabilityStatus::Degraded, diagnostic)
        };
        let operations = ["listSources", "readContent", "readTable"]
            .map(|id| ToolOperationAvailability::new(id, status, Some(diagnostic.clone())))
            .to_vec();
        ToolCapabilityAvailability::new(ToolCapabilityId::AppData, status, operations, Some(diagnostic))
    }

    /// The reader, and the instance its answers must still belong to.
    async fn app_data_reader(
        &self,
        application_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<(AndroidAppDataReader, AndroidRunningInstance)> {
        self.validate(context)?;
        let instance = self.require_instance(context).await?;
        let client = AndroidAppDataCommandClient {
            adb_path: self.adb_executable_path.clone().ok_or_else(adb_unavailable)?,
            serial: instance.serial.clone(),
            expected_boot_identity: instance.boot_identity.clone(),
            command_runner: self.command_runner.clone(),
            binary_executor: Arc::new(AndroidSubprocessScreenshotCommandExecutor),
            timeout: self.policy.command_timeout,
        };
        Ok((AndroidAppDataReader::new(client, application_id), instance))
    }
}

//! The logs of a device and of the React Native app on it.

use std::time::SystemTime;

use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::OpenedLogFollow;
use trail_diagnostics::{
    LogArchiveExportRequest, LogArchiveExportResult, LogBackfillRequest, LogBackfillResult, LogBackfillScope,
    LogFollowProviderSubscription, LogFollowRequest, LogSource, LogSourceMerge,
};
use trail_logging::LogValue;
use trail_react_native::{ReactNativeInspectorError, ReactNativeStatus};
use trail_runtime::SessionOwnerRequest;
use trail_session::DeviceSessionAccess;

use super::DaemonRuntimeService;
use crate::DaemonReactNativeInspector;
use crate::daemon_java_script_logs::LOG as JAVASCRIPT_LOG;

impl DaemonRuntimeService {
    pub async fn read_log_backfill(
        &self,
        device_id: &DeviceId,
        request: &LogBackfillRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LogBackfillResult> {
        self.change(device_id, owner, |access| async move {
            // JavaScript-only reads skip the platform log: nothing from it would be kept.
            let system = if request.source == Some(LogSource::Javascript) {
                empty_backfill(request, &access)
            } else {
                self.toolbox.read_log_backfill(request, &access).await?
            };
            self.javascript_logs
                .backfill(request, system, &self.react_native.locating(&access), SystemTime::now())
                .await
                .map_err(|error| public_error(error, "read log backfill"))
        })
        .await
    }

    pub async fn export_log_archive(
        &self,
        device_id: &DeviceId,
        request: &LogArchiveExportRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LogArchiveExportResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.export_log_archive(request, &access).await })
            .await
    }

    /// A Session held for a live follow of its device's logs.
    pub async fn open_log_follow(
        &self,
        device_id: &DeviceId,
        request: LogFollowRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<OpenedLogFollow> {
        // A Session dropped on the way out gives its lease back.
        let session = self.open_session(device_id, owner).await?;
        let subscription = self
            .follow_logs(&request, session.handle.access())
            .await
            .map_err(|error| public_error(error, "open log follow"))?;
        Ok(OpenedLogFollow { session, request, subscription })
    }

    /// The platform follow, the app's JavaScript follow, or both in arrival order. JavaScript is best
    /// effort beside the platform log and required when it is the only source asked for.
    async fn follow_logs(
        &self,
        request: &LogFollowRequest,
        access: &DeviceSessionAccess,
    ) -> Result<LogFollowProviderSubscription, ReactNativeInspectorError> {
        let application_id = match &request.application_id {
            Some(application_id)
                if request.scope == LogBackfillScope::Application && request.source != Some(LogSource::System) =>
            {
                application_id
            }
            _ => return Ok(self.toolbox.follow_logs(request, access).await?),
        };
        let locate = self.react_native.locating(access);
        if request.source == Some(LogSource::Javascript) {
            return self.javascript_logs.follow(application_id, locate).await;
        }
        let system = self.toolbox.follow_logs(request, access).await?;
        match self.javascript_logs.follow(application_id, locate).await {
            Ok(javascript) => Ok(LogSourceMerge::follow(system, vec![javascript])),
            Err(error) => {
                let cause = public_error(error, "open log follow");
                JAVASCRIPT_LOG.debug("JavaScript logs unavailable for follow", &[("error", LogValue::error(&cause))]);
                Ok(system)
            }
        }
    }

    /// Session-scoped React Native lookup for one request.
    pub async fn react_native_status(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ReactNativeStatus> {
        self.change(device_id, owner, |access| async move {
            Ok(self.react_native.locate(application_id, &access).await?.status)
        })
        .await
    }

    /// The React Native apps of the devices, for a reader that holds its own Session.
    pub fn react_native_inspector(&self) -> &DaemonReactNativeInspector {
        &self.react_native
    }

    /// Signals when an app is displaced by another debugger or taken back by a reconnect.
    pub fn react_native_displacement_changes(&self) -> EventStream<()> {
        self.react_native.sessions().displacement_changes()
    }

    /// The user asks Trail to read the app again after another debugger took it.
    pub async fn reconnect_react_native(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ReactNativeStatus> {
        self.change(
            device_id,
            owner,
            |access| async move { self.react_native.reconnect(application_id, &access).await },
        )
        .await
    }
}

fn empty_backfill(request: &LogBackfillRequest, access: &DeviceSessionAccess) -> LogBackfillResult {
    LogBackfillResult {
        device_id: access.device_id().clone(),
        session_id: access.session_id().to_owned(),
        generation: access.generation(),
        request: request.clone(),
        entries: Vec::new(),
        truncated: false,
        dropped_line_count: 0,
        diagnostics: Vec::new(),
        coverage_start: None,
    }
}

/// What a client reads of an inspector failure: the daemon's own errors as they are, a debugger
/// protocol failure without its text.
fn public_error(error: ReactNativeInspectorError, operation: &str) -> TrailError {
    match error {
        ReactNativeInspectorError::Trail(error) => error,
        ReactNativeInspectorError::Cdp(_) => {
            TrailError::new(TrailErrorCode::Internal, format!("The daemon could not {operation}."))
                .cause(TrailErrorCode::Internal)
        }
    }
}

//! Writing the device's own log archive (`.logarchive`) to a directory of the host.
//!
//! This is the explicit, slow path of device logs: the device builds the archive (tens of
//! seconds, hundreds of MB), so it is never part of a backfill. Only a physical iPhone has it;
//! every other device answers `physical_unsupported`.

use crate::context::DiagnosticsContext;
use async_trait::async_trait;
use std::path::Path;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::PhysicalDeviceDiagnostic;

/// A request to write the log archive.
#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct LogArchiveExportRequest {
    /// How far back the archive reaches; `None` exports everything the device keeps.
    pub lookback_seconds: Option<i64>,
    /// An absolute directory of the host. It is created when it does not exist.
    pub destination_directory: String,
}

impl LogArchiveExportRequest {
    pub const MAXIMUM_DESTINATION_BYTES: usize = 4_096;

    pub fn new(lookback_seconds: Option<i64>, destination_directory: impl Into<String>) -> TrailResult<Self> {
        let destination_directory = destination_directory.into();
        if lookback_seconds.is_some_and(|seconds| seconds < 1) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The log archive lookback must be at least one second.",
            )
            .detail("field", "lookbackSeconds")
            .detail("minimum", "1"));
        }
        if !Path::new(&destination_directory).is_absolute()
            || destination_directory.len() > Self::MAXIMUM_DESTINATION_BYTES
            || destination_directory.contains('\0')
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The log archive destination must be an absolute directory path.",
            )
            .detail("field", "destinationDirectory"));
        }
        Ok(Self { lookback_seconds, destination_directory })
    }
}

/// What a provider reports of the archive it wrote.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct LogArchiveExportPayload {
    /// The `.logarchive` directory it wrote.
    pub path: String,
    /// Bytes the device sent.
    pub bytes: i64,
    pub duration_milliseconds: i64,
}

/// The archive an export wrote, bound to the Session generation that produced it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct LogArchiveExportResult {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub path: String,
    pub bytes: i64,
    pub duration_milliseconds: i64,
}

impl LogArchiveExportResult {
    /// Checks what `provider_id` reported and binds it to the Session generation of `context`.
    pub fn validated(
        payload: LogArchiveExportPayload,
        provider_id: &str,
        context: &dyn DiagnosticsContext,
    ) -> TrailResult<Self> {
        if payload.path.is_empty() || payload.bytes < 0 || payload.duration_milliseconds < 0 {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Log provider returned an invalid archive export.",
            )
            .detail("providerId", provider_id));
        }
        Ok(Self {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            path: payload.path,
            bytes: payload.bytes,
            duration_milliseconds: payload.duration_milliseconds,
        })
    }
}

/// The answer for a device whose provider cannot write a log archive.
pub fn log_archive_export_unavailable(provider_id: &str, namespace: DeviceNamespace) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Exporting a log archive is not available on this device.")
        .detail("reason", PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str())
        .detail("providerId", provider_id)
        .detail("namespace", namespace.as_str())
        .detail("capability", "logArchiveExport")
}

/// A provider that can write its device's log archive. Separate from the logs provider on
/// purpose: it is not a read and only the physical iPhone has it.
#[async_trait]
pub trait LogArchiveExportToolProvider<C: DiagnosticsContext>: Send + Sync {
    async fn export_log_archive(
        &self,
        request: &LogArchiveExportRequest,
        context: &C,
    ) -> TrailResult<LogArchiveExportPayload>;
}
